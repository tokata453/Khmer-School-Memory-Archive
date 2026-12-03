-- Archive dump made 2026-12-03 05:20 UTC
-- Your schemas, tables, functions, policies, triggers, grants and rows, plus storage bucket settings and policies.
-- No user accounts, no keys, no photo files. Email columns are replaced with placeholders.
begin;
set local check_function_bodies = off;
set local search_path = public, extensions;

create schema if not exists private;

create extension if not exists pgcrypto with schema extensions;
create extension if not exists "uuid-ossp" with schema extensions;

CREATE OR REPLACE FUNCTION public.is_reviewer()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select (select public.is_admin()) or exists (
    select 1 from public.user_roles
    where user_id = (select auth.uid()) and role = 'reviewer'
  );
$function$
;

CREATE OR REPLACE FUNCTION public.queue_non_reviewer_entry_edit()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if new.status is not distinct from old.status then
    new.status := 'pending';
  end if;
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.review_entry(entry_id bigint, decision text, return_feedback text)
 RETURNS boolean
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if not public.is_reviewer()
    or $2 not in ('published', 'returned')
    or not exists (
      select 1 from public.entries
      where entries.id = $1
        and entries.owner_id <> (select auth.uid())
    )
    or ($2 = 'returned' and char_length(trim(coalesce($3, ''))) not between 5 and 1000) then
    return false;
  end if;

  update public.entries as archive_entry
  set status = $2
  where archive_entry.id = $1
    and archive_entry.status = 'pending';
  if not found then return false; end if;

  insert into public.entry_review_history (entry_id, reviewer_id, decision, entry_slug, entry_title)
  select id, (select auth.uid()), $2, slug, title
  from public.entries where id = $1;

  if $2 = 'returned' then
    insert into public.entry_review_feedback (entry_id, reviewer_id, feedback)
    values ($1, (select auth.uid()), trim($3))
    on conflict on constraint entry_review_feedback_pkey do update
      set reviewer_id = excluded.reviewer_id,
          feedback = excluded.feedback,
          returned_at = now();
  else
    -- The alias prevents the column name from conflicting with the RPC argument.
    delete from public.entry_review_feedback as review_feedback
    where review_feedback.entry_id = $1;
  end if;
  return true;
end;
$function$
;

CREATE OR REPLACE FUNCTION private.create_entry_notifications()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
declare
  notification_type text;
begin
  if tg_op = 'INSERT' and new.status = 'pending' then
    notification_type := 'entry_submitted';
  elsif tg_op = 'UPDATE' and old.status <> 'pending' and new.status = 'pending' then
    notification_type := 'entry_resubmitted';
  elsif tg_op = 'UPDATE' and old.status = 'pending' and new.status = 'published' then
    insert into public.notifications (recipient_id, entry_id, event_type, entry_slug, entry_title)
    values (new.owner_id, new.id, 'entry_published', new.slug, new.title);
    return new;
  elsif tg_op = 'UPDATE' and old.status = 'pending' and new.status = 'returned' then
    insert into public.notifications (recipient_id, entry_id, event_type, entry_slug, entry_title)
    values (new.owner_id, new.id, 'entry_returned', new.slug, new.title);
    return new;
  else
    return new;
  end if;

  insert into public.notifications (recipient_id, entry_id, event_type, entry_slug, entry_title)
  select distinct user_id, new.id, notification_type, new.slug, new.title
  from public.user_roles
  where role in ('admin', 'reviewer') and user_id <> new.owner_id;
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.sync_profile_from_auth_user()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  insert into public.profiles (id, email, user_name, created_at)
  values (new.id, new.email, coalesce(new.raw_user_meta_data ->> 'user_name', ''), new.created_at)
  on conflict (id) do update set
    email = excluded.email,
    user_name = excluded.user_name;
  return new;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.is_admin()
 RETURNS boolean
 LANGUAGE sql
 STABLE SECURITY DEFINER
 SET search_path TO ''
AS $function$
  select exists (
    select 1 from public.user_roles
    where user_id = (select auth.uid()) and role = 'admin'
  );
$function$
;

CREATE OR REPLACE FUNCTION public.keep_at_least_one_admin()
 RETURNS trigger
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO ''
AS $function$
begin
  if old.role = 'admin' and not exists (
    select 1 from public.user_roles
    where role = 'admin' and user_id <> old.user_id
  ) then
    raise exception 'The archive must keep at least one admin';
  end if;
  return old;
end;
$function$
;

CREATE OR REPLACE FUNCTION public.keep_entry_owner()
 RETURNS trigger
 LANGUAGE plpgsql
 SET search_path TO ''
AS $function$
begin
  if new.owner_id is distinct from old.owner_id then
    raise exception 'Entry ownership cannot be changed';
  end if;
  return new;
end;
$function$
;

create table public.entries (
  id bigint generated by default as identity not null,
  owner_id uuid not null,
  slug text not null,
  title text not null,
  status text default 'pending'::text not null,
  created_at timestamp with time zone default now() not null,
  photo_url text,
  image_description text,
  story text,
  province text,
  school_level text,
  memory_year integer,
  place_time_details text,
  display_name text,
  constraint entries_pkey PRIMARY KEY (id),
  constraint entries_slug_key UNIQUE (slug)
);

create table public.reviewers (
  user_id uuid not null,
  constraint reviewers_pkey PRIMARY KEY (user_id)
);

create table public.entry_review_feedback (
  entry_id bigint not null,
  reviewer_id uuid not null,
  feedback text not null,
  returned_at timestamp with time zone default now() not null,
  constraint entry_review_feedback_pkey PRIMARY KEY (entry_id)
);

create table public.notifications (
  id bigint generated always as identity not null,
  recipient_id uuid not null,
  entry_id bigint not null,
  event_type text not null,
  entry_slug text not null,
  entry_title text not null,
  created_at timestamp with time zone default now() not null,
  read_at timestamp with time zone,
  constraint notifications_pkey PRIMARY KEY (id)
);

create table public.profiles (
  id uuid not null,
  email text not null,
  user_name text default ''::text not null,
  created_at timestamp with time zone default now() not null,
  constraint profiles_pkey PRIMARY KEY (id)
);

create table public.user_roles (
  user_id uuid not null,
  role text not null,
  created_at timestamp with time zone default now() not null,
  constraint user_roles_pkey PRIMARY KEY (user_id, role)
);

create table public.entry_review_history (
  id bigint generated always as identity not null,
  entry_id bigint not null,
  reviewer_id uuid not null,
  decision text not null,
  entry_slug text not null,
  entry_title text not null,
  created_at timestamp with time zone default now() not null,
  constraint entry_review_history_pkey PRIMARY KEY (id)
);

CREATE INDEX entries_owner_id_idx ON public.entries USING btree (owner_id);
CREATE INDEX entries_published_province_idx ON public.entries USING btree (province) WHERE (status = 'published'::text);
CREATE INDEX entries_published_school_level_idx ON public.entries USING btree (school_level) WHERE (status = 'published'::text);
CREATE INDEX entries_published_memory_year_idx ON public.entries USING btree (memory_year) WHERE (status = 'published'::text);
CREATE INDEX notifications_recipient_created_idx ON public.notifications USING btree (recipient_id, created_at DESC);
CREATE INDEX entry_review_history_reviewer_created_idx ON public.entry_review_history USING btree (reviewer_id, created_at DESC);
CREATE INDEX entry_review_history_created_idx ON public.entry_review_history USING btree (created_at DESC);

insert into public.entries (id, owner_id, slug, title, status, created_at, photo_url, image_description, story, province, school_level, memory_year, place_time_details, display_name) overriding system value select id, owner_id, slug, title, status, created_at, photo_url, image_description, story, province, school_level, memory_year, place_time_details, display_name from json_populate_recordset(null::public.entries, E'[{"id":5,"owner_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","slug":"borrowed-books-before-exams","title":"Borrowed Books Before Exams","status":"pending","created_at":"2026-09-27T12:40:36.34439+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/7870004e-7f84-4440-bb7c-b9daaaf066ca/16581ce5-bc12-4dcd-8d5a-e4245f211ff6.jpg","image_description":"Testsssssss","story":"When examination season came, students borrowed study books from friends, cousins, or older students. They copied useful examples into notebooks quickly because the books had to be returned for someone else to study.","province":"Banteay Meanchey","school_level":"primary_school","memory_year":2000,"place_time_details":null,"display_name":"Dara"}, 
 {"id":1,"owner_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","slug":"learning-from-one-shared-textbook","title":"Learning From One Shared Textbook","status":"pending","created_at":"2026-09-27T12:40:36.34439+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/7870004e-7f84-4440-bb7c-b9daaaf066ca/21719763-6cf8-431b-b053-dfef3306d7a9.jpg","image_description":"Blanditiis id odit in similique harum repudiandae aut quam elit esse vero iure minima sit sapiente","story":"During lessons, students followed the teacher''s writing on the chalkboard and copied everything carefully into their notebooks. When there were not enough books, classmates sat together and took turns reading from the same textbook. Missing a lesson was difficult because the notebook was often the only complete record a student could use at home.","province":"Phnom Penh","school_level":"university","memory_year":2023,"place_time_details":null,"display_name":"Sokha"}, 
 {"id":19,"owner_id":"c5edd955-4d01-4ca5-8637-ea29e0ec0320","slug":"test-tittle-58be3376","title":"Test Tittle","status":"returned","created_at":"2026-10-31T05:35:09.124755+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/c5edd955-4d01-4ca5-8637-ea29e0ec0320/57a189aa-b2ab-4312-a1f8-743606b86c2e.jpg","image_description":"Testsalkfdjlajflkajlkfj","story":"testasjfljalfjklajlkfjalkjfklalkjfklaj","province":"Banteay Meanchey","school_level":"primary_school","memory_year":2010,"place_time_details":"test","display_name":"test"}, 
 {"id":40,"owner_id":"c5edd955-4d01-4ca5-8637-ea29e0ec0320","slug":"testing-double-submit-593c1fdb","title":"Testing double submit","status":"pending","created_at":"2026-11-08T04:11:18.943058+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/c5edd955-4d01-4ca5-8637-ea29e0ec0320/80c18a76-adbd-4f1f-bd21-d287de75b406.png","image_description":"Test Double submit","story":"ajkfljanvknjkehgio3hicnakjsnckjanskcnqow","province":"Banteay Meanchey","school_level":"high_school","memory_year":2016,"place_time_details":null,"display_name":"Panhaseth SUY"}, 
 {"id":18,"owner_id":"55b004d0-9bc2-43b3-8c54-67b6a5328af6","slug":"my-first-solve-d5494848","title":"My first solve","status":"published","created_at":"2026-10-27T07:54:05.741811+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/55b004d0-9bc2-43b3-8c54-67b6a5328af6/7f1bcba5-06e2-466b-8630-21fd0b7f4f9b.jpg","image_description":"Rubix''s cube OLL algorithm","story":"When i was a kid, i thought solving the rubix''s cube was rocket scince, only a genius would be able to solve it. Until i later have access to the internet where i learnt how to solve it on my own. It''s still pretty hard and complicated sometimes, but at the end of the day, i solved it.","province":"Siem Reap","school_level":"high_school","memory_year":2019,"place_time_details":null,"display_name":null}, 
 {"id":10,"owner_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","slug":"my-first-exchange-program-at-china-c742752d","title":"My First Exchange Program At China","status":"pending","created_at":"2026-10-25T12:32:46.28067+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/7870004e-7f84-4440-bb7c-b9daaaf066ca/72efd694-ad6a-4471-91d9-86b959b1c122.jpg","image_description":"BUPT Conference Hall","story":"វាគឺជាអនុស្សាវរីតែមួយគត់ដែលខ្ញុំចាំមិនភ្លេចទេ ហើយវាក៏ជាបទពិសោធន៍ដំបូងដែលខ្ញុំទទួលបានដើម្បីអោយខ្លួនឯងស្គាល់អ្វីដែលថ្មី ជួបមនុស្សថ្មី និងបានដើរមើលពិភពលោកខាងក្រៅ។","province":"Phnom Penh","school_level":"university","memory_year":2025,"place_time_details":"BUPT, China","display_name":"Panhaseth SUY"}, 
 {"id":2,"owner_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","slug":"the-journey-to-secondary-school","title":"Sunt ea debitis ad reiciendis impedit cillum impedit exercitation dolorum doloribus optio autem sint quo iure omnis est sapiente ipsum","status":"pending","created_at":"2026-09-27T12:40:36.34439+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/7870004e-7f84-4440-bb7c-b9daaaf066ca/2d1bfc04-8503-4d93-8cad-37cd0e2da7de.jpg","image_description":"Est eaque aut tempor omnis quia voluptas nisi sequi eum duis ut","story":"Omnis quis recusandae Reiciendis et deleniti quia animi in aspernatur minus autem non dignissimos suscipit vel omnis nulla","province":"Kampong Chhnang","school_level":"high_school","memory_year":2019,"place_time_details":"Dolorem officia non amet veniam nihil","display_name":"Jada Berg"}, 
 {"id":3,"owner_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","slug":"lessons-under-the-house-after-school","title":"Lessons Under the House After School","status":"pending","created_at":"2026-09-27T12:40:36.34439+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/7870004e-7f84-4440-bb7c-b9daaaf066ca/4f7ade96-639c-452b-8a13-8c79f8bcc3ba.png","image_description":"Est eaque aut tempor omnis quia","story":"After the regular school day, several children gathered under a neighbor''s wooden house to repeat difficult lessons. An older student helped younger children read Khmer words aloud, copy multiplication tables, and correct spelling mistakes before the next class.","province":"Battambang","school_level":"secondary_school","memory_year":2008,"place_time_details":null,"display_name":"Chantha"}, 
 {"id":4,"owner_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","slug":"a-teachers-chalkboard-diagrams","title":"A Teacher''s Chalkboard Diagrams","status":"pending","created_at":"2026-09-27T12:40:36.34439+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/7870004e-7f84-4440-bb7c-b9daaaf066ca/675299b5-4fb6-4141-82f3-48335c269f73.jpg","image_description":"Blanditiis id odit in similique harum","story":"The teacher drew diagrams slowly on the chalkboard while students copied each line into their notebooks. Because printed pictures were not always available, the drawing itself became the main study guide for homework and examination review.","province":"Kampong Speu","school_level":"other","memory_year":2009,"place_time_details":null,"display_name":"Vichea"}, 
 {"id":9,"owner_id":"c5edd955-4d01-4ca5-8637-ea29e0ec0320","slug":"exchange-program-at-bupt-46b9a93a","title":"Exchange Program AT BUPT","status":"published","created_at":"2026-10-25T11:12:52.237911+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/c5edd955-4d01-4ca5-8637-ea29e0ec0320/d58de770-4cc0-423f-a491-629824d8c933.jpg","image_description":"សកម្មភាពនៅប្រទេសចិន សាកលវិទ្យាល័យ BUPT","story":"សកម្មភាពប្រកួតប្រជែង ដើម្បីដណ្ដើមជើងឯងលេខមួយនៅប្រទេសចិន","province":"Phnom Penh","school_level":"university","memory_year":2025,"place_time_details":"BUPT University, China","display_name":"Panhaseth SUY"}, 
 {"id":20,"owner_id":"c5edd955-4d01-4ca5-8637-ea29e0ec0320","slug":"dolores-rerum-ut-consequatur-magna-voluptate-aliquam-mollitia-8804cf4d","title":"Dolores rerum ut consequatur magna voluptate aliquam mollitia","status":"returned","created_at":"2026-10-31T05:56:22.061776+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/c5edd955-4d01-4ca5-8637-ea29e0ec0320/8507fb6d-8b18-4028-b325-f7141952f54a.jpg","image_description":"Blanditiis id odit in similique harum repudiandae aut quam elit esse vero iure minima sit sapiente","story":"Id blanditiis tempore id ullam nostrud qui ullamco exercitation distinctio Ipsa consequuntur ad minus ut eum in qui nemo","province":"Banteay Meanchey","school_level":"high_school","memory_year":1979,"place_time_details":"Id at quis iusto aut laudantium quo labore libero aspernatur sit error non non","display_name":"Shannon Mayo"}, 
 {"id":21,"owner_id":"176828ed-3132-4e09-bdf9-353ff4f6b008","slug":"api-class-dae60ac4","title":"API Class","status":"published","created_at":"2026-11-01T07:10:26.403728+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/176828ed-3132-4e09-bdf9-353ff4f6b008/97bbf65e-b405-46a0-9f2d-cf37a15a5e33.jpg","image_description":"AUB, CSE Y2S2.","story":"នេះគឺជារូបភាពជាមួយលោកគ្រូ ដែលពួកយើងបានថតនៅពេលបញ្ចប់ថ្នាក់ API ឆ្នាំទី២ ឆមាសទី២។ ខ្ញុំពិតជានឹកមិត្តភក្តិទាំងអស់គ្នាខ្លាំងណាស់។ ពួកយើងចំណាយពេលយ៉ាងច្រើនជាមួយគ្នា សើចសប្បាយរាល់ថ្ងៃ ដោយសារតែពួកយើងម្នាក់ៗ រៀនជាមួយគ្នា ២ឆ្នាំហើយ រាប់តាំងពីឆ្នាំទី១មក។","province":"Phnom Penh","school_level":"university","memory_year":2026,"place_time_details":"Acleda University of Business","display_name":"Nita"}, 
 {"id":22,"owner_id":"c10c98ef-d92e-4afc-ae39-ee3e17154298","slug":"last-ever-high-school-group-photo-before-bacii-4ff1ef16","title":"Last Ever High School Group Photo Before BacII","status":"published","created_at":"2026-11-01T07:13:48.905668+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/c10c98ef-d92e-4afc-ae39-ee3e17154298/1bcd0c0b-7d4a-438d-9577-53c2fb456edd.jpg","image_description":"High School Group Photo","story":"After completing all our high school lessons in preparation for the Bac II, we decided to take a group photo to cherish the memories of our final year together.\\nSoon, the upcoming national exam will mark the final chapter of our high school journey. After that, we will each go our separate ways, chasing our own dreams and following different paths in life.","province":"Kratie","school_level":"high_school","memory_year":2023,"place_time_details":null,"display_name":"Sros Pheaktra"}, 
 {"id":45,"owner_id":"c5edd955-4d01-4ca5-8637-ea29e0ec0320","slug":"testing-memory-pla-pla-7405b306","title":"Testing Memory pla pla resubmit","status":"pending","created_at":"2026-11-22T15:54:11.344676+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/c5edd955-4d01-4ca5-8637-ea29e0ec0320/816d5337-82e6-49d7-96cc-e0002cebcdb0.jpg","image_description":"ាលើសថ្ដើលា្ថលើក្ាលើថ្ាល","story":"a;lskjdf;lkajkl;fjkl;aj;lksfjklaknckl;ansldfjlkanklnklanskldjfklajklsfjkalnvo2ienkfna","province":"Banteay Meanchey","school_level":"secondary_school","memory_year":1998,"place_time_details":"asdfjajf;ajflaksjfa","display_name":null}, 
 {"id":24,"owner_id":"5a7a3590-581c-469f-9052-baeea1dce3a9","slug":"an-unforgettable-cambodian-island-9f113b0e","title":"An Unforgettable Cambodian Island","status":"published","created_at":"2026-11-02T07:30:44.758651+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/5a7a3590-581c-469f-9052-baeea1dce3a9/66c4131a-b007-4624-96ef-48001a501544.jpg","image_description":"Mad Monkey: A resort site in Koh Sdach","story":"It was an amazing day to have a nice vacation  on the isolated island. Koh Sdach is one of the most beautiful island with blue-color water. Sunlight filtered softly through the dense canopy, dappling the quiet pathway with warm patches of light and long, cool shadows. Stepping onto that concrete walkway at Koh Sdach, the frantic rush of daily life just dissolved into the quiet rustle of leaves overhead. The air felt crisp, rich with the earthy scent of tropical trees and the subtle, refreshing hint of the nearby coast. Nestled into the greenery, small rustic resort villas sat peacefully along the hill, offering a cozy front-row seat to nature''s slower rhythm. It was the kind of tranquil morning where time seemed to pause, inviting you to take a slow breath, clear your mind, and just wander without anywhere else to be.","province":"Koh Kong","school_level":"university","memory_year":2026,"place_time_details":"It was on the last day of May, 2026. \\nDarasakor town, Koh Kong Province.","display_name":null}, 
 {"id":23,"owner_id":"330ac4c0-b9a3-41a9-a7f8-d8b9f38247a0","slug":"siem-reap-trip-with-environment-class-0c75b0dc","title":"Siem Reap trip with Environment class","status":"published","created_at":"2026-11-02T07:19:56.283622+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/330ac4c0-b9a3-41a9-a7f8-d8b9f38247a0/cfb8acf2-fcf8-44bc-ae17-6de6914b335e.jpg","image_description":"A group of students watching the sunset on an ancient temple","story":"ការធ្វើដំណើរឆ្លងកាត់ព្រៃលិចទឹកនៃឃុំកំពង់ឃ្លាំង បានធ្វើឱ្យយើងមើលឃើញយ៉ាងច្បាស់ពីទំហំដ៏ធំធេងនៃរបបទឹកតាមរដូវកាលរបស់បឹងទន្លេសាប ខណៈពេលដែលទូករបស់យើងបានបើកកាត់ផ្ទះខ្ពស់ៗផុតពីដី ដែលមានកម្ពស់ជិតដប់ម៉ែត្រពីផ្ទៃទឹក។ នៅក្នុងថ្នាក់រៀនវិទ្យាសាស្ត្របរិស្ថាន យើងធ្លាប់តែបានអានអំពីរបៀបដែលបឹងដ៏ធំមួយនេះ «ដកដង្ហើម» តាមរយៈការប្តូរទិសដៅលំហូរទឹកក្នុងរដូវវស្សា ប៉ុន្តែការបានឃើញស្នាមទឹកដក់នៅលើសសរផ្ទះផ្ទាល់ភ្នែក បែបនេះ បានធ្វើឱ្យទិន្នន័យជលសាស្ត្រក្នុងសៀវភៅក្លាយជាការពិត។ លោកសាស្ត្រាចារ្យបានបង្ហាញយើងពីប្រព័ន្ធឫសឈើដែលបត់បែនតាមធម្មជាតិនៃព្រៃលិចទឹក ដែលជាជម្រកដ៏សំខាន់សម្រាប់ត្រីទឹកសាប និងជាប្រភពអាហារទ្រទ្រង់ជីវភាពប្រជាជនកម្ពុជារាប់លាននាក់។\\n\\nនៅពេលរសៀល ពួកយើងបានបង្វែរអារម្មណ៍ពីប្រព័ន្ធអេកូឡូស៊ីក្នុងទឹក ទៅកាន់ការអភិរក្សសត្វព្រៃនៅមជ្ឈមណ្ឌលអង្គរសម្រាប់ការអភិរក្សជីវៈចម្រុះ (ACCB) វិញ។ ពេលដើរកាត់ទីជម្រកសង្គ្រោះសត្វ អ្នកស្រាវជ្រាវម្នាក់បានពន្យល់ពីសម្ពាធដ៏ស្មុគស្មាញនៃការបាត់បង់ព្រៃឈើ និងការជួញដូរសត្វព្រៃខុសច្បាប់ ដែលជះឥទ្ធិពលដល់ប្រភេទសត្វក្នុងស្រុក ដូចជាទោចមកុដ និងប្រទាល (កំភូល) ជាដើម។ វាគឺជាការឆ្លុះបញ្ចាំងយ៉ាងច្បាស់ពីបញ្ហាប្រឈមនៃការបាត់បង់ជីវៈចម្រុះក្នុងតំបន់ ដែលកំពុងអភិវឌ្ឍយ៉ាងលឿន ដែលវាខុសប្លែកទាំងស្រុងពីដំណើរទស្សនកិច្ចរបស់យើងនៅព្រៃដំរីគូលែន ជាកន្លែងដែលយើងបានឃើញសត្វដំរីដែលត្រូវបានសង្គ្រោះ កំពុងដើររកចំណីដោយសេរីនៅក្នុងព្រៃសហគមន៍ការពារ។ នេះជាគំរូជាក់ស្តែងនៃវិស័យអេកូទេសចរណ៍ប្រកបដោយក្រមសីលធម៌ និងការគិតគូរពីការអភិរក្ស។\\n\\nយើងបានចំណាយពេលប៉ុន្មានថ្ងៃចុងក្រោយ ដើម្បីវិភាគលើប្រព័ន្ធជលសាស្ត្របុរាណនៅក្នុងឧទ្យានជាតិអង្គរ។ ពេលឈរនៅលើទំនប់ទឹកដ៏ធំនៃបារាយណ៍ខាងលិច យើងមានការកោតសរសើរយ៉ាងខ្លាំងចំពោះរបៀបដែលអាណាចក្រខ្មែរបានរចនាប្រព័ន្ធគ្រប់គ្រងទឹកដ៏ស្មុគស្មាញតាំងពីច្រើនសតវត្សមុន ដើម្បីគ្រប់គ្រងទឹកភ្លៀងតាមរដូវ។ ទោះជាយ៉ាងណាក៏ដោយ ការបានឃើញកាកសំណល់ប្លាស្ទិក និងឡានទេសចរណ៍យ៉ាងច្រើនកុះករនៅច្រកចូលប្រាសាទតាព្រហ្ម បានរំលេចឱ្យឃើញពីបញ្ហាប្រឈមសម័យទំនើបនៃទេសចរណ៍ប្រកបដោយចីរភាព។ ការបានឃើញការផ្សារភ្ជាប់គ្នារវាងភាពវៃឆ្លាតរបស់មនុស្សបុរាណ សម្ពាធអាកាសធាតុសម័យទំនើប និងកិច្ចខិតខំប្រឹងប្រែងអភិរក្សដែលដឹកនាំដោយសហគមន៍ បានផ្លាស់ប្តូរមេរៀនក្នុងសៀវភៅឱ្យទៅជាបទពិសោធន៍ដ៏រស់រវើកអំពីភាពធន់នៃប្រព័ន្ធអេកូឡូស៊ី។","province":"Siem Reap","school_level":"university","memory_year":2025,"place_time_details":null,"display_name":null}, 
 {"id":46,"owner_id":"c5edd955-4d01-4ca5-8637-ea29e0ec0320","slug":"tesing-testing-testing-76262b49","title":"Tesing Testing Testing","status":"published","created_at":"2026-11-22T16:06:28.477079+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/c5edd955-4d01-4ca5-8637-ea29e0ec0320/4232c1cd-1768-49c3-8d85-ec257d4b6f89.jpg","image_description":"ាសថាសថាសថាសថាស","story":"asjfd;lja;ljflk;ajflja;jfk;lajks;jdfkl;ajk;sjfkl;jakvn aoiwndknjknakjndjkkja","province":"Battambang","school_level":"university","memory_year":1999,"place_time_details":"asfdasfa","display_name":null}, 
 {"id":26,"owner_id":"55b004d0-9bc2-43b3-8c54-67b6a5328af6","slug":"another-day-to-make-my-parents-proud-fd73ecff","title":"Another day to make my parents proud","status":"published","created_at":"2026-11-03T07:11:55.525379+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/55b004d0-9bc2-43b3-8c54-67b6a5328af6/68654784-68d1-465f-b385-c8e379a903fa.jpg","image_description":"Receiving my Scholarship Certificate","story":"After finishing high school, my parent told me that they wont be able to send me to university since it''s out of their budget range. But a few weeks after taking the scholarship exam, I received a call telling me that I''ve passed and it made my family proud. It was really an honor to be the one that my family have always dreamt of, continuing bachelor degree. After knowing that I''ll be attending university with scholarship, my parents made sure to fully support me with their best ability to help me graduate, and make everyone in my family proud.","province":"Siem Reap","school_level":"university","memory_year":2023,"place_time_details":null,"display_name":null}, 
 {"id":27,"owner_id":"55b004d0-9bc2-43b3-8c54-67b6a5328af6","slug":"memories-of-studying-together-360e4a6e","title":"Memories of Studying Together","status":"published","created_at":"2026-11-03T07:18:35.856613+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/55b004d0-9bc2-43b3-8c54-67b6a5328af6/1f0b2266-6243-4891-9681-d62216b08e24.jpg","image_description":"Students studying together in a classroom","story":"I remember spending time with my classmates, sharing textbooks, helping each other with lessons, and laughing during breaks. Those simple moments made school life special and gave us memories that stayed with us long after the school day ended.","province":"Siem Reap","school_level":"high_school","memory_year":2018,"place_time_details":"A school day in Cambodia, during the morning class.","display_name":"Archive Contributor"}, 
 {"id":28,"owner_id":"25869cd6-4938-4803-b2ec-d31d4cdf5b64","slug":"kim-heng-memory-9ee8062c","title":"Kim heng memory","status":"published","created_at":"2026-11-04T06:55:26.234234+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/25869cd6-4938-4803-b2ec-d31d4cdf5b64/6b38a625-cb5a-46c0-ad2b-b9c42c33f65f.png","image_description":"About something I remember","story":"I remember that I skipped classes and went to net.","province":"Phnom Penh","school_level":"high_school","memory_year":2019,"place_time_details":"Santhormok Highschool","display_name":"Kim Heng"}, 
 {"id":29,"owner_id":"74842fb5-d10f-4f39-b130-f9996994b2a8","slug":"the-exercise-that-got-me-fall-in-love-with-my-middle-school-crush-45d9f7e5","title":"The exercise that got me fall in love with my middle school crush","status":"published","created_at":"2026-11-04T07:02:19.347804+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/74842fb5-d10f-4f39-b130-f9996994b2a8/cc288d03-48a4-4ee8-bc1e-c7e38631a815.jpg","image_description":"Middle School Math Paper","story":"That was my math class, during 9th grade, I came to like my classmate who solve math problem handsomely. They were glowing as the light only shine upon only them. Whenever they help me with the math exercise, they are always try to explain and making sure that I understand the problem. Not only that, they were also gentle and kind towards everyone in the class. That''s how I come to like them.","province":"Prey Veng","school_level":"secondary_school","memory_year":2019,"place_time_details":"Kanchriech District, Thmor Pun Commune, Prey Veng. \\n\\nGrade 9A","display_name":"Master Oori"}, 
 {"id":37,"owner_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","slug":"tempor-dolore-aut-autem-iusto-ea-43a14d2f","title":"តេស្ត បង្កើតថ្មី","status":"pending","created_at":"2026-11-06T07:40:32.191834+00:00","photo_url":"https://vgguluqulaofmjyvcarv.supabase.co/storage/v1/object/public/photos/7870004e-7f84-4440-bb7c-b9daaaf066ca/cf060045-ab32-4134-839d-96bc6563efca.jpg","image_description":"Dolore et qui est voluptas cumque proident error ut rem","story":"Nesciunt dolores est ab deleniti fugit obcaecati reprehenderit itaque","province":"Kampong Cham","school_level":"secondary_school","memory_year":2003,"place_time_details":"Molestiae ea eveniet est cupiditate sint soluta mollit et culpa eius consequatur sed","display_name":"Maxwell William"}]');

insert into public.reviewers (user_id) overriding system value select user_id from json_populate_recordset(null::public.reviewers, '[{"user_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca"}]');

insert into public.entry_review_feedback (entry_id, reviewer_id, feedback, returned_at) overriding system value select entry_id, reviewer_id, feedback, returned_at from json_populate_recordset(null::public.entry_review_feedback, '[{"entry_id":20,"reviewer_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","feedback":"សូមកែសម្រួលឡើងវិញ","returned_at":"2026-11-06T07:42:13.998953+00:00"}, 
 {"entry_id":19,"reviewer_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","feedback":"សូមកែសម្រួលឡើងវិញ","returned_at":"2026-11-06T07:42:42.259766+00:00"}, 
 {"entry_id":45,"reviewer_id":"5a1b4032-38da-41d8-8f8f-2ee88dbf7f4f","feedback":"resubmit it","returned_at":"2026-11-22T15:55:28.934834+00:00"}]');

insert into public.notifications (id, recipient_id, entry_id, event_type, entry_slug, entry_title, created_at, read_at) overriding system value select id, recipient_id, entry_id, event_type, entry_slug, entry_title, created_at, read_at from json_populate_recordset(null::public.notifications, '[{"id":1,"recipient_id":"c5edd955-4d01-4ca5-8637-ea29e0ec0320","entry_id":20,"event_type":"entry_returned","entry_slug":"dolores-rerum-ut-consequatur-magna-voluptate-aliquam-mollitia-8804cf4d","entry_title":"Dolores rerum ut consequatur magna voluptate aliquam mollitia","created_at":"2026-11-06T07:42:13.998953+00:00","read_at":null}, 
 {"id":2,"recipient_id":"c5edd955-4d01-4ca5-8637-ea29e0ec0320","entry_id":19,"event_type":"entry_returned","entry_slug":"test-tittle-58be3376","entry_title":"Test Tittle","created_at":"2026-11-06T07:42:42.259766+00:00","read_at":null}, 
 {"id":19,"recipient_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","entry_id":40,"event_type":"entry_submitted","entry_slug":"testing-double-submit-593c1fdb","entry_title":"Testing double submit","created_at":"2026-11-08T04:11:18.943058+00:00","read_at":"2026-11-08T04:15:25.184+00:00"}, 
 {"id":45,"recipient_id":"5a1b4032-38da-41d8-8f8f-2ee88dbf7f4f","entry_id":45,"event_type":"entry_submitted","entry_slug":"testing-memory-pla-pla-7405b306","entry_title":"Testing Memory pla pla","created_at":"2026-11-22T15:54:11.344676+00:00","read_at":null}, 
 {"id":46,"recipient_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","entry_id":45,"event_type":"entry_submitted","entry_slug":"testing-memory-pla-pla-7405b306","entry_title":"Testing Memory pla pla","created_at":"2026-11-22T15:54:11.344676+00:00","read_at":null}, 
 {"id":47,"recipient_id":"c5edd955-4d01-4ca5-8637-ea29e0ec0320","entry_id":45,"event_type":"entry_returned","entry_slug":"testing-memory-pla-pla-7405b306","entry_title":"Testing Memory pla pla","created_at":"2026-11-22T15:55:28.934834+00:00","read_at":null}, 
 {"id":48,"recipient_id":"5a1b4032-38da-41d8-8f8f-2ee88dbf7f4f","entry_id":45,"event_type":"entry_resubmitted","entry_slug":"testing-memory-pla-pla-7405b306","entry_title":"Testing Memory pla pla resubmit","created_at":"2026-11-22T15:56:18.535166+00:00","read_at":null}, 
 {"id":49,"recipient_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","entry_id":45,"event_type":"entry_resubmitted","entry_slug":"testing-memory-pla-pla-7405b306","entry_title":"Testing Memory pla pla resubmit","created_at":"2026-11-22T15:56:18.535166+00:00","read_at":null}, 
 {"id":50,"recipient_id":"5a1b4032-38da-41d8-8f8f-2ee88dbf7f4f","entry_id":46,"event_type":"entry_submitted","entry_slug":"tesing-testing-testing-76262b49","entry_title":"Tesing Testing Testing","created_at":"2026-11-22T16:06:28.477079+00:00","read_at":null}, 
 {"id":51,"recipient_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","entry_id":46,"event_type":"entry_submitted","entry_slug":"tesing-testing-testing-76262b49","entry_title":"Tesing Testing Testing","created_at":"2026-11-22T16:06:28.477079+00:00","read_at":null}, 
 {"id":52,"recipient_id":"c5edd955-4d01-4ca5-8637-ea29e0ec0320","entry_id":46,"event_type":"entry_published","entry_slug":"tesing-testing-testing-76262b49","entry_title":"Tesing Testing Testing","created_at":"2026-11-22T16:07:47.649051+00:00","read_at":null}]');

insert into public.profiles (id, email, user_name, created_at) overriding system value select id, email, user_name, created_at from json_populate_recordset(null::public.profiles, '[{"id":"8f2e7425-f1ba-4759-85be-7dfc95fb11a6","email":"hidden-65f986588e@example.invalid","user_name":"HENG KIMCHOU","created_at":"2026-11-05T02:10:41.53634+00:00"}, 
 {"id":"c10c98ef-d92e-4afc-ae39-ee3e17154298","email":"hidden-37302927c3@example.invalid","user_name":"Sros Pheaktra","created_at":"2026-11-01T06:58:25.416156+00:00"}, 
 {"id":"330ac4c0-b9a3-41a9-a7f8-d8b9f38247a0","email":"hidden-70fa26430a@example.invalid","user_name":"","created_at":"2026-10-27T07:43:18.256757+00:00"}, 
 {"id":"5a7a3590-581c-469f-9052-baeea1dce3a9","email":"hidden-6068395c0f@example.invalid","user_name":"bro hak","created_at":"2026-11-02T07:17:55.178507+00:00"}, 
 {"id":"55b004d0-9bc2-43b3-8c54-67b6a5328af6","email":"hidden-228cceb16d@example.invalid","user_name":"","created_at":"2026-10-27T07:50:53.13355+00:00"}, 
 {"id":"2f0656e8-3a43-4753-96e7-70d0bf08dbb3","email":"hidden-3e615a012e@example.invalid","user_name":"lucyKIA","created_at":"2026-11-02T07:28:45.946882+00:00"}, 
 {"id":"176828ed-3132-4e09-bdf9-353ff4f6b008","email":"hidden-f403831279@example.invalid","user_name":"Nita","created_at":"2026-11-01T06:57:25.715108+00:00"}, 
 {"id":"d616ba24-ac4f-431c-8388-a29bdbf9f503","email":"hidden-b2e3db1f61@example.invalid","user_name":"","created_at":"2026-10-06T07:26:05.489065+00:00"}, 
 {"id":"25869cd6-4938-4803-b2ec-d31d4cdf5b64","email":"hidden-53247c2f99@example.invalid","user_name":"Kim Heng","created_at":"2026-11-04T06:51:05.665216+00:00"}, 
 {"id":"74842fb5-d10f-4f39-b130-f9996994b2a8","email":"hidden-3f009d7255@example.invalid","user_name":"kiokoko","created_at":"2026-11-04T06:51:02.909071+00:00"}, 
 {"id":"800c4240-3c4d-4760-8be3-129708b068a5","email":"hidden-1b973f8afa@example.invalid","user_name":"Thol Chanthav","created_at":"2026-11-05T02:12:23.044932+00:00"}, 
 {"id":"f428770f-b156-4914-b399-f5b35d8b7495","email":"hidden-440a171985@example.invalid","user_name":"","created_at":"2026-11-19T04:47:36.205846+00:00"}, 
 {"id":"34dd7409-c9d8-41f1-aba5-6978071c3b12","email":"hidden-a609e77ba6@example.invalid","user_name":"Bro Seth","created_at":"2026-11-22T13:27:55.760848+00:00"}, 
 {"id":"5a1b4032-38da-41d8-8f8f-2ee88dbf7f4f","email":"hidden-c92394bcd3@example.invalid","user_name":"Reviewer","created_at":"2026-11-08T13:21:41.640419+00:00"}, 
 {"id":"c5edd955-4d01-4ca5-8637-ea29e0ec0320","email":"hidden-718d8cb95f@example.invalid","user_name":"Contributor","created_at":"2026-09-20T09:20:51.256037+00:00"}, 
 {"id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","email":"hidden-0f0bc8c754@example.invalid","user_name":"Admin","created_at":"2026-09-20T10:15:32.494177+00:00"}, 
 {"id":"089efcaa-0e1b-46e0-8f42-75463793be55","email":"hidden-3ca6ab3781@example.invalid","user_name":"","created_at":"2026-11-24T02:49:52.261616+00:00"}, 
 {"id":"0495c13c-a719-407c-abca-a8eab5c7eadb","email":"hidden-7cf0d627de@example.invalid","user_name":"","created_at":"2026-12-03T04:29:09.109686+00:00"}]');

insert into public.user_roles (user_id, role, created_at) overriding system value select user_id, role, created_at from json_populate_recordset(null::public.user_roles, '[{"user_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","role":"reviewer","created_at":"2026-11-06T07:59:50.840496+00:00"}, 
 {"user_id":"7870004e-7f84-4440-bb7c-b9daaaf066ca","role":"admin","created_at":"2026-11-06T07:59:50.840496+00:00"}, 
 {"user_id":"5a1b4032-38da-41d8-8f8f-2ee88dbf7f4f","role":"reviewer","created_at":"2026-11-08T13:30:58.391882+00:00"}]');

insert into public.entry_review_history (id, entry_id, reviewer_id, decision, entry_slug, entry_title, created_at) overriding system value select id, entry_id, reviewer_id, decision, entry_slug, entry_title, created_at from json_populate_recordset(null::public.entry_review_history, '[{"id":16,"entry_id":45,"reviewer_id":"5a1b4032-38da-41d8-8f8f-2ee88dbf7f4f","decision":"returned","entry_slug":"testing-memory-pla-pla-7405b306","entry_title":"Testing Memory pla pla","created_at":"2026-11-22T15:55:28.934834+00:00"}, 
 {"id":17,"entry_id":46,"reviewer_id":"5a1b4032-38da-41d8-8f8f-2ee88dbf7f4f","decision":"published","entry_slug":"tesing-testing-testing-76262b49","entry_title":"Tesing Testing Testing","created_at":"2026-11-22T16:07:47.649051+00:00"}]');

select setval('public.entries_id_seq', 50, true);
select setval('public.notifications_id_seq', 56, true);
select setval('public.entry_review_history_id_seq', 17, true);

alter table public.entries add constraint entries_title_length CHECK (((char_length(TRIM(BOTH FROM title)) >= 1) AND (char_length(TRIM(BOTH FROM title)) <= 200))) NOT VALID;
alter table public.entries add constraint entries_slug_length CHECK (((char_length(TRIM(BOTH FROM slug)) >= 1) AND (char_length(TRIM(BOTH FROM slug)) <= 80))) NOT VALID;
alter table public.entries add constraint entries_photo_url_format CHECK (((photo_url IS NULL) OR ((char_length(photo_url) <= 2048) AND (photo_url ~ '^https://[^/]+/storage/v1/object/public/photos/'::text)))) NOT VALID;
alter table public.entries add constraint entries_story_length CHECK (((story IS NULL) OR ((char_length(TRIM(BOTH FROM story)) >= 20) AND (char_length(TRIM(BOTH FROM story)) <= 5000)))) NOT VALID;
alter table public.entries add constraint entries_school_level_allowed CHECK (((school_level IS NULL) OR (school_level = ANY (ARRAY['primary_school'::text, 'secondary_school'::text, 'high_school'::text, 'university'::text, 'other'::text])))) NOT VALID;
alter table public.entries add constraint entries_memory_year_range CHECK (((memory_year IS NULL) OR ((memory_year >= 1900) AND ((memory_year)::numeric <= EXTRACT(year FROM CURRENT_DATE))))) NOT VALID;
alter table public.entries add constraint entries_place_time_details_length CHECK (((place_time_details IS NULL) OR (char_length(TRIM(BOTH FROM place_time_details)) <= 200))) NOT VALID;
alter table public.entries add constraint entries_display_name_length CHECK (((display_name IS NULL) OR ((char_length(TRIM(BOTH FROM display_name)) >= 1) AND (char_length(TRIM(BOTH FROM display_name)) <= 120)))) NOT VALID;
alter table public.entries add constraint entries_status_check CHECK ((status = ANY (ARRAY['pending'::text, 'published'::text, 'returned'::text]))) NOT VALID;
alter table public.entries add constraint entries_image_description_length CHECK (((image_description IS NULL) OR ((char_length(TRIM(BOTH FROM image_description)) >= 10) AND (char_length(TRIM(BOTH FROM image_description)) <= 200)))) NOT VALID;
alter table public.entry_review_feedback add constraint entry_review_feedback_feedback_check CHECK (((char_length(TRIM(BOTH FROM feedback)) >= 5) AND (char_length(TRIM(BOTH FROM feedback)) <= 1000))) NOT VALID;
alter table public.notifications add constraint notifications_event_type_check CHECK ((event_type = ANY (ARRAY['entry_submitted'::text, 'entry_resubmitted'::text, 'entry_published'::text, 'entry_returned'::text]))) NOT VALID;
alter table public.user_roles add constraint user_roles_role_check CHECK ((role = ANY (ARRAY['admin'::text, 'reviewer'::text]))) NOT VALID;
alter table public.entry_review_history add constraint entry_review_history_decision_check CHECK ((decision = ANY (ARRAY['published'::text, 'returned'::text]))) NOT VALID;
alter table public.entries add constraint entries_province_allowed CHECK (((province IS NULL) OR (province = ANY (ARRAY['Banteay Meanchey'::text, 'Battambang'::text, 'Kampong Cham'::text, 'Kampong Chhnang'::text, 'Kampong Speu'::text, 'Kampong Thom'::text, 'Kampot'::text, 'Kandal'::text, 'Kep'::text, 'Koh Kong'::text, 'Kratie'::text, 'Mondulkiri'::text, 'Oddar Meanchey'::text, 'Pailin'::text, 'Phnom Penh'::text, 'Preah Vihear'::text, 'Preah Sihanouk'::text, 'Prey Veng'::text, 'Pursat'::text, 'Ratanakiri'::text, 'Siem Reap'::text, 'Stung Treng'::text, 'Svay Rieng'::text, 'Takeo'::text, 'Tboung Khmum'::text, 'Other'::text])))) NOT VALID;
alter table public.entries add constraint entries_owner_id_fkey FOREIGN KEY (owner_id) REFERENCES auth.users(id) ON DELETE CASCADE NOT VALID;
alter table public.reviewers add constraint reviewers_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) NOT VALID;
alter table public.entry_review_feedback add constraint entry_review_feedback_entry_id_fkey FOREIGN KEY (entry_id) REFERENCES entries(id) ON DELETE CASCADE NOT VALID;
alter table public.entry_review_feedback add constraint entry_review_feedback_reviewer_id_fkey FOREIGN KEY (reviewer_id) REFERENCES auth.users(id) NOT VALID;
alter table public.notifications add constraint notifications_recipient_id_fkey FOREIGN KEY (recipient_id) REFERENCES auth.users(id) ON DELETE CASCADE NOT VALID;
alter table public.notifications add constraint notifications_entry_id_fkey FOREIGN KEY (entry_id) REFERENCES entries(id) ON DELETE CASCADE NOT VALID;
alter table public.profiles add constraint profiles_id_fkey FOREIGN KEY (id) REFERENCES auth.users(id) ON DELETE CASCADE NOT VALID;
alter table public.user_roles add constraint user_roles_user_id_fkey FOREIGN KEY (user_id) REFERENCES auth.users(id) ON DELETE CASCADE NOT VALID;
alter table public.entry_review_history add constraint entry_review_history_entry_id_fkey FOREIGN KEY (entry_id) REFERENCES entries(id) ON DELETE CASCADE NOT VALID;
alter table public.entry_review_history add constraint entry_review_history_reviewer_id_fkey FOREIGN KEY (reviewer_id) REFERENCES auth.users(id) ON DELETE CASCADE NOT VALID;

alter table public.entries enable row level security;
alter table public.reviewers enable row level security;
alter table public.entry_review_feedback enable row level security;
alter table public.notifications enable row level security;
alter table public.profiles enable row level security;
alter table public.user_roles enable row level security;
alter table public.entry_review_history enable row level security;

drop policy if exists "Anyone can read published entries" on public.entries;
create policy "Anyone can read published entries" on public.entries as PERMISSIVE for SELECT to anon
  using ((status = 'published'::text));

drop policy if exists "Authenticated owners and reviewers can read entries" on public.entries;
create policy "Authenticated owners and reviewers can read entries" on public.entries as PERMISSIVE for SELECT to authenticated
  using (((status = 'published'::text) OR (( SELECT auth.uid() AS uid) = owner_id) OR ( SELECT is_reviewer() AS is_reviewer)));

drop policy if exists "Authenticated users can create their entries" on public.entries;
create policy "Authenticated users can create their entries" on public.entries as PERMISSIVE for INSERT to authenticated
  with check (((( SELECT auth.uid() AS uid) = owner_id) AND (status = 'pending'::text)));

drop policy if exists "Owners and admins can delete entries" on public.entries;
create policy "Owners and admins can delete entries" on public.entries as PERMISSIVE for DELETE to authenticated
  using (((( SELECT auth.uid() AS uid) = owner_id) OR ( SELECT is_admin() AS is_admin)));

drop policy if exists "Owners and admins can update entries" on public.entries;
create policy "Owners and admins can update entries" on public.entries as PERMISSIVE for UPDATE to authenticated
  using (((( SELECT auth.uid() AS uid) = owner_id) OR ( SELECT is_admin() AS is_admin)))
  with check (((status = 'pending'::text) AND ((( SELECT auth.uid() AS uid) = owner_id) OR ( SELECT is_admin() AS is_admin))));

drop policy if exists "Reviewers and owners can read review feedback" on public.entry_review_feedback;
create policy "Reviewers and owners can read review feedback" on public.entry_review_feedback as PERMISSIVE for SELECT to authenticated
  using ((( SELECT is_reviewer() AS is_reviewer) OR (EXISTS ( SELECT 1
   FROM entries
  WHERE ((entries.id = entry_review_feedback.entry_id) AND (entries.owner_id = ( SELECT auth.uid() AS uid)))))));

drop policy if exists "Reviewers can read review history" on public.entry_review_history;
create policy "Reviewers can read review history" on public.entry_review_history as PERMISSIVE for SELECT to authenticated
  using (( SELECT is_reviewer() AS is_reviewer));

drop policy if exists "Recipients can mark their notifications read" on public.notifications;
create policy "Recipients can mark their notifications read" on public.notifications as PERMISSIVE for UPDATE to authenticated
  using ((( SELECT auth.uid() AS uid) = recipient_id))
  with check ((( SELECT auth.uid() AS uid) = recipient_id));

drop policy if exists "Recipients can read their notifications" on public.notifications;
create policy "Recipients can read their notifications" on public.notifications as PERMISSIVE for SELECT to authenticated
  using ((( SELECT auth.uid() AS uid) = recipient_id));

drop policy if exists "Admins can read the account directory" on public.profiles;
create policy "Admins can read the account directory" on public.profiles as PERMISSIVE for SELECT to authenticated
  using (( SELECT is_admin() AS is_admin));

drop policy if exists "Admins can add archive roles" on public.user_roles;
create policy "Admins can add archive roles" on public.user_roles as PERMISSIVE for INSERT to authenticated
  with check (( SELECT is_admin() AS is_admin));

drop policy if exists "Admins can read archive roles" on public.user_roles;
create policy "Admins can read archive roles" on public.user_roles as PERMISSIVE for SELECT to authenticated
  using (( SELECT is_admin() AS is_admin));

drop policy if exists "Admins can remove archive roles" on public.user_roles;
create policy "Admins can remove archive roles" on public.user_roles as PERMISSIVE for DELETE to authenticated
  using (( SELECT is_admin() AS is_admin));

drop policy if exists "contributors delete their own photos" on storage.objects;
create policy "contributors delete their own photos" on storage.objects as PERMISSIVE for DELETE to authenticated
  using (((bucket_id = 'photos'::text) AND ((storage.foldername(name))[1] = ( SELECT (auth.uid())::text AS uid))));

drop policy if exists "contributors upload into their own folder" on storage.objects;
create policy "contributors upload into their own folder" on storage.objects as PERMISSIVE for INSERT to authenticated
  with check (((bucket_id = 'photos'::text) AND ((storage.foldername(name))[1] = ( SELECT (auth.uid())::text AS uid))));

CREATE TRIGGER queue_non_reviewer_entry_edit BEFORE UPDATE ON public.entries FOR EACH ROW EXECUTE FUNCTION queue_non_reviewer_entry_edit();
CREATE TRIGGER notify_on_entry_insert AFTER INSERT ON public.entries FOR EACH ROW EXECUTE FUNCTION private.create_entry_notifications();
CREATE TRIGGER notify_on_entry_status_change AFTER UPDATE OF status ON public.entries FOR EACH ROW EXECUTE FUNCTION private.create_entry_notifications();
drop trigger if exists sync_profile_on_auth_user_change on auth.users;
CREATE TRIGGER sync_profile_on_auth_user_change AFTER INSERT OR UPDATE OF email, raw_user_meta_data ON auth.users FOR EACH ROW EXECUTE FUNCTION sync_profile_from_auth_user();
CREATE TRIGGER keep_at_least_one_admin BEFORE DELETE OR UPDATE OF role ON public.user_roles FOR EACH ROW EXECUTE FUNCTION keep_at_least_one_admin();
CREATE TRIGGER keep_entry_owner BEFORE UPDATE ON public.entries FOR EACH ROW EXECUTE FUNCTION keep_entry_owner();

revoke all on table public.entries from anon, authenticated;
grant select on table public.entries to anon;
grant delete, insert, select, update on table public.entries to authenticated;
revoke all on table public.reviewers from anon, authenticated;
grant insert on table public.reviewers to authenticated;
revoke all on table public.entry_review_feedback from anon, authenticated;
grant select on table public.entry_review_feedback to authenticated;
revoke all on table public.notifications from anon, authenticated;
grant select on table public.notifications to authenticated;
revoke all on table public.profiles from anon, authenticated;
grant select on table public.profiles to authenticated;
revoke all on table public.user_roles from anon, authenticated;
grant delete, insert, select on table public.user_roles to authenticated;
revoke all on table public.entry_review_history from anon, authenticated;
grant select on table public.entry_review_history to authenticated;

revoke all on function is_reviewer() from public, anon, authenticated;
grant execute on function is_reviewer() to authenticated;
revoke all on function queue_non_reviewer_entry_edit() from public, anon, authenticated;
grant execute on function queue_non_reviewer_entry_edit() to public;
grant execute on function queue_non_reviewer_entry_edit() to anon;
grant execute on function queue_non_reviewer_entry_edit() to authenticated;
revoke all on function review_entry(bigint,text,text) from public, anon, authenticated;
grant execute on function review_entry(bigint,text,text) to authenticated;
revoke all on function private.create_entry_notifications() from public, anon, authenticated;
revoke all on function sync_profile_from_auth_user() from public, anon, authenticated;
revoke all on function is_admin() from public, anon, authenticated;
grant execute on function is_admin() to authenticated;
revoke all on function keep_at_least_one_admin() from public, anon, authenticated;
revoke all on function keep_entry_owner() from public, anon, authenticated;

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types) values ('photos', 'photos', 't', '5242880', '{image/jpeg,image/png,image/webp}') on conflict (id) do nothing;

commit;