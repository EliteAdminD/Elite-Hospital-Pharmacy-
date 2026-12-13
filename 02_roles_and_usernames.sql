-- Elite Pharmacy Cashier: migration v2 (run AFTER schema.sql, once, in SQL Editor).
-- Adds: 3 roles (manager / admin / user), usernames, contact email, per-person visibility.

alter table public.profiles drop constraint if exists profiles_role_check;
update public.profiles set role='manager' where role='admin';
update public.profiles set role='user' where role='cashier';
alter table public.profiles alter column role set default 'user';
alter table public.profiles add constraint profiles_role_check check (role in ('manager','admin','user'));
alter table public.profiles add column if not exists username text, add column if not exists contact_email text;
update public.profiles p set username=lower(split_part(u.email,'@',1)) from auth.users u where u.id=p.id and p.username is null;
create unique index if not exists profiles_username_key on public.profiles(username);

-- New accounts: username = part before @ of the login email. First account = manager. Others start inactive.
create or replace function public.handle_new_user() returns trigger language plpgsql security definer set search_path=public as $$
declare first boolean;
begin
  first := not exists(select 1 from public.profiles);
  insert into public.profiles(id,name,username,role,active)
  values(new.id, coalesce(new.raw_user_meta_data->>'name', split_part(new.email,'@',1)),
         lower(split_part(new.email,'@',1)), case when first then 'manager' else 'user' end, first);
  return new;
end $$;

create or replace function public.my_role() returns text language sql stable security definer set search_path=public as $$
  select role from profiles where id=auth.uid() and active $$;

-- Visibility: manager/admin see everything. A normal user sees only their own sales/history
-- (plus the sales of the currently open shift, so the till total makes sense).
drop policy if exists r on public.sales;
create policy r on public.sales for select to authenticated using (
  public.my_role() in ('manager','admin')
  or (public.my_role()='user' and (staff_id=auth.uid()
      or exists(select 1 from public.shifts s where s.id=shift_id and s.status='open'))));
drop policy if exists r on public.audit_log;
create policy r on public.audit_log for select to authenticated using (
  public.my_role() in ('manager','admin')
  or (public.my_role()='user' and actor_id=auth.uid()));

create or replace function public.verify_audit() returns table(ok boolean, bad_id bigint) language plpgsql security definer set search_path=public as $$
declare r record; p text := null; h text; u profiles;
begin
  u := cur_user();
  if u.role='user' then raise exception 'غير مصرح'; end if;
  for r in select * from audit_log order by id loop
    h := encode(sha256(convert_to(coalesce(p,'')||'|'||extract(epoch from r.at)::text||'|'||coalesce(r.actor_id::text,'')||'|'||r.action||'|'||r.detail,'UTF8')),'hex');
    if r.hash <> h or r.prev_hash is distinct from p then return query select false, r.id; return; end if;
    p := r.hash;
  end loop;
  return query select true, null::bigint;
end $$;

-- Permissions:
--  user:    open/close shift, add sales, edit/void ONLY own sales while the shift is open
--  admin:   + edit/void any sale in an open shift, edit payment split on closed shift (total unchanged)
--  manager: + void after close, manage staff (names, roles, activate/deactivate)
create or replace function public.edit_sale(p_id uuid, p_cash numeric, p_visa numeric, p_reason text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; x sales; s shifts;
begin
  u := cur_user();
  if coalesce(trim(p_reason),'')='' then raise exception 'سبب التعديل إلزامي'; end if;
  select * into x from sales where id=p_id for update;
  if x.id is null then raise exception 'العملية غير موجودة'; end if;
  if x.voided then raise exception 'العملية ملغاة'; end if;
  select * into s from shifts where id=x.shift_id;
  if u.role='user' and (x.staff_id<>u.id or s.status<>'open') then raise exception 'ليست لديك صلاحية تعديل هذه العملية'; end if;
  if s.status='closed' and p_cash+p_visa<>x.total then raise exception 'بعد الإغلاق لا يتغير إجمالي البيع'; end if;
  update sales set cash=p_cash, visa=p_visa, last_edit_reason=p_reason, edited_by=u.id, edited_at=now() where id=p_id;
  perform write_audit('تعديل بيع','#'||left(p_id::text,6)||' · قبل: كاش '||x.cash||' / فيزا '||x.visa||' · بعد: كاش '||p_cash||' / فيزا '||p_visa
    ||' · الموظف الأصلي: '||(select name from profiles where id=x.staff_id)||' · السبب: '||p_reason);
end $$;

create or replace function public.void_sale(p_id uuid, p_reason text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; x sales; s shifts;
begin
  u := cur_user();
  if coalesce(trim(p_reason),'')='' then raise exception 'السبب إلزامي'; end if;
  select * into x from sales where id=p_id for update;
  if x.id is null or x.voided then raise exception 'العملية غير متاحة'; end if;
  select * into s from shifts where id=x.shift_id;
  if s.status='closed' and u.role<>'manager' then raise exception 'الإلغاء بعد الإغلاق للمدير فقط'; end if;
  if u.role='user' and x.staff_id<>u.id then raise exception 'يمكنك إلغاء عملياتك فقط'; end if;
  update sales set voided=true, last_edit_reason=p_reason, edited_by=u.id, edited_at=now() where id=p_id;
  perform write_audit('إلغاء بيع','#'||left(p_id::text,6)||' · '||x.total||' EGP · الموظف الأصلي: '||(select name from profiles where id=x.staff_id)||' · السبب: '||p_reason);
end $$;

drop function if exists public.admin_set_profile(uuid,text,text,boolean);
create function public.manager_set_profile(p_id uuid, p_name text, p_contact text, p_role text, p_active boolean) returns void language plpgsql security definer set search_path=public as $$
declare u profiles;
begin
  u := cur_user();
  if u.role<>'manager' then raise exception 'للمدير فقط'; end if;
  if p_role not in ('manager','admin','user') or coalesce(trim(p_name),'')='' then raise exception 'بيانات غير صحيحة'; end if;
  if (p_role<>'manager' or not p_active) and not exists(select 1 from profiles where role='manager' and active and id<>p_id) then
    raise exception 'لا يمكن إزالة آخر مدير';
  end if;
  update profiles set name=trim(p_name), contact_email=nullif(trim(p_contact),''), role=p_role, active=p_active where id=p_id;
  perform write_audit('تعديل موظف', trim(p_name)||' · الصلاحية '||p_role||' · '||case when p_active then 'مفعّل' else 'موقوف' end);
end $$;

-- Re-apply lockdown for the new/changed functions.
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.is_active(), public.my_role(), public.verify_audit(), public.open_shift(),
  public.add_sale(numeric,numeric,uuid), public.edit_sale(uuid,numeric,numeric,text),
  public.void_sale(uuid,text), public.close_shift(numeric,numeric,text),
  public.manager_set_profile(uuid,text,text,text,boolean) to authenticated;
