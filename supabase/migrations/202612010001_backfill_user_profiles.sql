-- Users who signed in before the signup trigger was installed need a profile too.
insert into public.user_profiles (user_id)
select id from auth.users
on conflict (user_id) do nothing;
