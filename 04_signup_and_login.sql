-- Elite Pharmacy Cashier: migration v16 + v17 (run ONCE in a NEW query, after migration_v3_to_v15_final.sql).
-- Everyone logs in with a USERNAME + password. New people sign up with username + email + password and wait to be
-- activated by Dina / Dr. Eslam. Forgotten passwords are reset from the person's email.
-- In Supabase: Authentication -> Sign In / Providers -> turn ON "Allow new users to sign up", keep "Confirm email" OFF.

-- ===== v16: self-signup trigger (username from the form, real email kept as contact email) =====
create or replace function public.handle_new_user() returns trigger language plpgsql security definer set search_path=public as $$
declare v_first boolean; v_email text := lower(coalesce(new.email,'')); v_user text; v_name text; v_meta text;
begin
  v_first := not exists(select 1 from public.profiles);
  v_meta := lower(trim(coalesce(new.raw_user_meta_data->>'username','')));
  if v_meta <> '' then
    v_user := v_meta;
    if v_user !~ '^[a-z0-9._-]{3,30}$' then raise exception 'invalid username'; end if;
  else
    -- accounts created from the Supabase dashboard: username = the part of the email before @
    v_user := regexp_replace(split_part(v_email,'@',1), '[^a-z0-9._-]', '', 'g');
    if length(v_user) < 3 then v_user := 'user'||substr(new.id::text,1,6); end if;
    v_user := left(v_user,30);
  end if;
  v_name := coalesce(nullif(trim(new.raw_user_meta_data->>'name'),''), v_user);
  insert into public.profiles(id,name,username,role,active,contact_email)
  values(new.id, v_name, v_user, case when v_first then 'manager' else 'user' end, v_first, case when v_email='' or v_email like '%@elite.local' then null else v_email end);
  return new;
end $$;

-- ===== v17: log in by username =====
-- The login screen asks this function which email belongs to a username, then signs in with that email.
-- NOTE: this means anyone who guesses a username can learn that account's login email.
create or replace function public.login_email(p_username text) returns text language sql stable security definer set search_path=public as $$
  select u.email::text from public.profiles p join auth.users u on u.id=p.id
  where p.username = lower(trim(p_username)) limit 1 $$;

revoke execute on function public.login_email(text) from public;
grant execute on function public.login_email(text) to anon, authenticated;
