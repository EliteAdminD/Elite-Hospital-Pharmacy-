-- Elite Pharmacy Cashier: RESET TEST DATA + SET UP MANAGER AND ADMIN
-- Run in Supabase SQL Editor, ONCE, only BEFORE you go live.
--
-- WARNING: this permanently erases ALL shifts, sales, presence records and the ENTIRE audit log. It cannot be undone.
-- Accounts (profiles) are kept, except the two below which are set to the role and password you asked for.
--
-- BEFORE RUNNING: both accounts must already exist (sign up in the app with the usernames below, lowercase).
--  1) Run this to see the usernames:   select username, name, role, active from public.profiles order by created_at;
--  2) Both accounts must already exist (yours do: Dina and Dr. Eslam with real emails). Upper/lower case of the username does not matter.
--  3) Edit the two usernames below if yours are different.

do $$
declare
  v_eslam text := 'dr.eslam';   -- Dr. Eslam's username (the part before @elite.local)
  v_dina  text := 'dina';       -- Dina's username
  p_eslam uuid;
  p_dina  uuid;
begin
  select id into p_eslam from public.profiles where lower(username) = lower(v_eslam);
  select id into p_dina  from public.profiles where lower(username) = lower(v_dina);
  if p_eslam is null then raise exception 'Account for Dr. Eslam not found: change v_eslam to the right username (or create the account first)'; end if;
  if p_dina  is null then raise exception 'Account for Dina not found: change v_dina to the right username (or create the account first)'; end if;
  if p_eslam = p_dina then raise exception 'The two usernames must be different accounts'; end if;

  -- 1) wipe test data
  delete from public.sales;
  delete from public.shift_members;
  delete from public.shifts;
  alter table public.audit_log disable trigger audit_no_truncate;
  truncate public.audit_log restart identity;
  alter table public.audit_log enable trigger audit_no_truncate;

  -- 2) roles, names, active
  update public.profiles set role='manager', name='Dr. Eslam',   active=true, username=lower(v_eslam) where id = p_eslam;
  update public.profiles set role='admin',   name='Dina M Gad',  active=true, username=lower(v_dina) where id = p_dina;

  update public.profiles set contact_email=null where id in (p_eslam,p_dina) and contact_email like '%@elite.local';

  -- 3) passwords
  update auth.users set encrypted_password = extensions.crypt('000111', extensions.gen_salt('bf')), updated_at = now() where id = p_eslam;
  update auth.users set encrypted_password = extensions.crypt('000888', extensions.gen_salt('bf')), updated_at = now() where id = p_dina;
end $$;

select username, name, role, active from public.profiles order by created_at;
