-- Elite Pharmacy Cashier: COMBINED migration v3 -> v15 (invite-code signup v6 and the unused v9 are NOT included).
-- Run ONCE in a NEW query in Supabase SQL Editor, after schema.sql and migration_v2.sql.
-- It can be re-run safely if it stops partway.
--
-- Includes: delete/restore/permanently erase shifts, edit/delete/add sales on closed shifts, admin = manager powers
-- (incl. staff), pharmacists never see deleted sales or the audit log, live updates, presence list (no limit on
-- number of people), shift types, manual closing only, "awaiting count", and the drawer-holder model.
-- Accounts are added in Supabase: Authentication -> Users -> Add user (username@elite.local + password,
-- Auto Confirm ticked). Keep "Allow new users to sign up" OFF.

-- ============ part v3 ============
-- Elite Pharmacy Cashier: migration v3 (run AFTER schema.sql and migration_v2.sql, once, in a NEW query).
-- Adds: delete/restore shift (manager), delete sale (soft, with reason), edit total after close (manager),
--       add a sale to an already-closed shift (manager/admin). Everything is written to the audit log.
-- Nothing is ever physically erased: deleted shifts/sales stay in the tables, flagged, so the history stays complete.

alter table public.shifts
  add column if not exists deleted boolean not null default false,
  add column if not exists deleted_by uuid references public.profiles(id),
  add column if not exists deleted_at timestamptz,
  add column if not exists delete_reason text;

-- A deleted open shift must not block opening a new one.
drop index if exists public.one_open_shift;
create unique index one_open_shift on public.shifts(status) where status='open' and not deleted;

create or replace function public.add_sale(p_cash numeric, p_visa numeric, p_key uuid) returns uuid language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; v uuid;
begin
  u := cur_user();
  select * into s from shifts where status='open' and not deleted for share;
  if s.id is null then raise exception 'لا يوجد شيفت مفتوح'; end if;
  insert into sales(shift_id,staff_id,cash,visa,idem_key) values(s.id,u.id,p_cash,p_visa,p_key)
    on conflict(idem_key) do nothing returning id into v;
  if v is null then return (select id from sales where idem_key=p_key); end if;
  perform write_audit('تسجيل بيع', (p_cash+p_visa)||' EGP (كاش '||p_cash||' / فيزا '||p_visa||') · عملية #'||left(v::text,6));
  return v;
end $$;

create or replace function public.close_shift(p_cash numeric, p_visa numeric, p_note text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; ec numeric; ev numeric;
begin
  u := cur_user();
  select * into s from shifts where status='open' and not deleted for update;
  if s.id is null then raise exception 'لا يوجد شيفت مفتوح'; end if;
  select coalesce(sum(cash),0), coalesce(sum(visa),0) into ec, ev from sales where shift_id=s.id and not voided;
  update shifts set status='closed', closed_by=u.id, closed_at=now(), exp_cash=ec, exp_visa=ev,
    counted_cash=p_cash, counted_visa=p_visa, note=p_note where id=s.id;
  perform write_audit('إغلاق شيفت','#'||left(s.id::text,6)||' · مسجل: '||(ec+ev)||' · فرق الكاش '||(p_cash-ec)||' · فرق الفيزا '||(p_visa-ev)
    ||case when coalesce(p_note,'')<>'' then ' · '||p_note else '' end);
end $$;

-- Edit a sale.
--  user:    own sale, open shift only
--  admin:   any sale; after close only the cash/visa split (total unchanged)
--  manager: any sale; after close the total may change too
create or replace function public.edit_sale(p_id uuid, p_cash numeric, p_visa numeric, p_reason text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; x sales; s shifts;
begin
  u := cur_user();
  if coalesce(trim(p_reason),'')='' then raise exception 'سبب التعديل إلزامي'; end if;
  select * into x from sales where id=p_id for update;
  if x.id is null then raise exception 'العملية غير موجودة'; end if;
  if x.voided then raise exception 'العملية محذوفة'; end if;
  select * into s from shifts where id=x.shift_id;
  if s.deleted then raise exception 'الشيفت محذوف'; end if;
  if u.role='user' and (x.staff_id<>u.id or s.status<>'open') then raise exception 'ليست لديك صلاحية تعديل هذه العملية'; end if;
  if s.status='closed' and u.role='admin' and p_cash+p_visa<>x.total then raise exception 'تغيير إجمالي البيع بعد الإغلاق للمدير فقط'; end if;
  update sales set cash=p_cash, visa=p_visa, last_edit_reason=p_reason, edited_by=u.id, edited_at=now() where id=p_id;
  perform write_audit('تعديل بيع','#'||left(p_id::text,6)||' · قبل: كاش '||x.cash||' / فيزا '||x.visa||' · بعد: كاش '||p_cash||' / فيزا '||p_visa
    ||' · الموظف الأصلي: '||(select name from profiles where id=x.staff_id)||' · السبب: '||p_reason);
end $$;

-- Delete a sale (soft delete: it disappears from totals but stays visible, flagged, with its reason).
--  user: own sale, open shift only. admin: any sale in an open shift. manager: any sale, also after close.
create or replace function public.void_sale(p_id uuid, p_reason text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; x sales; s shifts;
begin
  u := cur_user();
  if coalesce(trim(p_reason),'')='' then raise exception 'سبب الحذف إلزامي'; end if;
  select * into x from sales where id=p_id for update;
  if x.id is null or x.voided then raise exception 'العملية غير متاحة'; end if;
  select * into s from shifts where id=x.shift_id;
  if s.deleted then raise exception 'الشيفت محذوف'; end if;
  if s.status='closed' and u.role<>'manager' then raise exception 'الحذف بعد الإغلاق للمدير فقط'; end if;
  if u.role='user' and x.staff_id<>u.id then raise exception 'يمكنك حذف عملياتك فقط'; end if;
  update sales set voided=true, last_edit_reason=p_reason, edited_by=u.id, edited_at=now() where id=p_id;
  perform write_audit('حذف بيع','#'||left(p_id::text,6)||' · '||x.total||' EGP · الموظف الأصلي: '||(select name from profiles where id=x.staff_id)||' · السبب: '||p_reason);
end $$;

-- Delete a whole shift (manager only). Soft delete, reversible with restore_shift.
create or replace function public.delete_shift(p_id uuid, p_reason text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; n int; t numeric;
begin
  u := cur_user();
  if u.role<>'manager' then raise exception 'للمدير فقط'; end if;
  if coalesce(trim(p_reason),'')='' then raise exception 'سبب حذف الشيفت إلزامي'; end if;
  select * into s from shifts where id=p_id for update;
  if s.id is null or s.deleted then raise exception 'الشيفت غير متاح'; end if;
  select count(*), coalesce(sum(total),0) into n, t from sales where shift_id=p_id and not voided;
  update shifts set deleted=true, deleted_by=u.id, deleted_at=now(), delete_reason=p_reason where id=p_id;
  perform write_audit('حذف شيفت','#'||left(p_id::text,6)||' · '||n||' عملية · إجمالي '||t||' EGP · السبب: '||p_reason);
end $$;

create or replace function public.restore_shift(p_id uuid, p_reason text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts;
begin
  u := cur_user();
  if u.role<>'manager' then raise exception 'للمدير فقط'; end if;
  if coalesce(trim(p_reason),'')='' then raise exception 'السبب إلزامي'; end if;
  select * into s from shifts where id=p_id for update;
  if s.id is null or not s.deleted then raise exception 'الشيفت غير محذوف'; end if;
  if s.status='open' and exists(select 1 from shifts where status='open' and not deleted and id<>p_id) then
    raise exception 'يوجد شيفت مفتوح آخر، أغلقه أولاً';
  end if;
  update shifts set deleted=false, deleted_by=null, deleted_at=null, delete_reason=null where id=p_id;
  perform write_audit('استعادة شيفت','#'||left(p_id::text,6)||' · السبب: '||p_reason);
end $$;

-- Add a sale to an already-closed shift (manager or admin). The sale can be credited to the pharmacist who made it.
create or replace function public.add_sale_closed(p_shift uuid, p_staff uuid, p_cash numeric, p_visa numeric, p_reason text, p_key uuid) returns uuid language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; v uuid; w uuid;
begin
  u := cur_user();
  if u.role='user' then raise exception 'غير مصرح'; end if;
  if coalesce(trim(p_reason),'')='' then raise exception 'سبب الإضافة إلزامي'; end if;
  select * into s from shifts where id=p_shift for update;
  if s.id is null or s.deleted or s.status<>'closed' then raise exception 'الشيفت غير مغلق أو غير متاح'; end if;
  w := coalesce(p_staff,u.id);
  if not exists(select 1 from profiles where id=w) then raise exception 'الموظف غير موجود'; end if;
  insert into sales(shift_id,staff_id,cash,visa,idem_key,last_edit_reason,edited_by,edited_at)
    values(p_shift,w,p_cash,p_visa,p_key,'أضيفت بعد الإغلاق: '||p_reason,u.id,now())
    on conflict(idem_key) do nothing returning id into v;
  if v is null then return (select id from sales where idem_key=p_key); end if;
  perform write_audit('إضافة بيع لشيفت مغلق','#'||left(v::text,6)||' · '||(p_cash+p_visa)||' EGP (كاش '||p_cash||' / فيزا '||p_visa
    ||') · الشيفت #'||left(p_shift::text,6)||' · الموظف صاحب العملية: '||(select name from profiles where id=w)||' · السبب: '||p_reason);
  return v;
end $$;

-- Re-apply lockdown for the new/changed functions.
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.is_active(), public.my_role(), public.verify_audit(), public.open_shift(),
  public.add_sale(numeric,numeric,uuid), public.edit_sale(uuid,numeric,numeric,text),
  public.void_sale(uuid,text), public.close_shift(numeric,numeric,text),
  public.manager_set_profile(uuid,text,text,text,boolean),
  public.delete_shift(uuid,text), public.restore_shift(uuid,text),
  public.add_sale_closed(uuid,uuid,numeric,numeric,text,uuid) to authenticated;

-- ============ part v4 ============
-- Elite Pharmacy Cashier: migration v4 (run AFTER migration_v3.sql, once, in a NEW query).
-- Makes Admin equal to Manager for all shift and sales actions.
-- Staff management (names, roles, activate/deactivate) stays Manager-only.
-- To make them differ again later, change role checks in these four functions.

create or replace function public.edit_sale(p_id uuid, p_cash numeric, p_visa numeric, p_reason text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; x sales; s shifts;
begin
  u := cur_user();
  if coalesce(trim(p_reason),'')='' then raise exception 'سبب التعديل إلزامي'; end if;
  select * into x from sales where id=p_id for update;
  if x.id is null then raise exception 'العملية غير موجودة'; end if;
  if x.voided then raise exception 'العملية محذوفة'; end if;
  select * into s from shifts where id=x.shift_id;
  if s.deleted then raise exception 'الشيفت محذوف'; end if;
  if u.role='user' and (x.staff_id<>u.id or s.status<>'open') then raise exception 'ليست لديك صلاحية تعديل هذه العملية'; end if;
  update sales set cash=p_cash, visa=p_visa, last_edit_reason=p_reason, edited_by=u.id, edited_at=now() where id=p_id;
  perform write_audit('تعديل بيع','#'||left(p_id::text,6)||' · قبل: كاش '||x.cash||' / فيزا '||x.visa||' · بعد: كاش '||p_cash||' / فيزا '||p_visa
    ||' · الموظف الأصلي: '||(select name from profiles where id=x.staff_id)||' · السبب: '||p_reason);
end $$;

create or replace function public.void_sale(p_id uuid, p_reason text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; x sales; s shifts;
begin
  u := cur_user();
  if coalesce(trim(p_reason),'')='' then raise exception 'سبب الحذف إلزامي'; end if;
  select * into x from sales where id=p_id for update;
  if x.id is null or x.voided then raise exception 'العملية غير متاحة'; end if;
  select * into s from shifts where id=x.shift_id;
  if s.deleted then raise exception 'الشيفت محذوف'; end if;
  if u.role='user' and (x.staff_id<>u.id or s.status<>'open') then raise exception 'ليست لديك صلاحية حذف هذه العملية'; end if;
  update sales set voided=true, last_edit_reason=p_reason, edited_by=u.id, edited_at=now() where id=p_id;
  perform write_audit('حذف بيع','#'||left(p_id::text,6)||' · '||x.total||' EGP · الموظف الأصلي: '||(select name from profiles where id=x.staff_id)||' · السبب: '||p_reason);
end $$;

create or replace function public.delete_shift(p_id uuid, p_reason text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; n int; t numeric;
begin
  u := cur_user();
  if u.role='user' then raise exception 'غير مصرح'; end if;
  if coalesce(trim(p_reason),'')='' then raise exception 'سبب حذف الشيفت إلزامي'; end if;
  select * into s from shifts where id=p_id for update;
  if s.id is null or s.deleted then raise exception 'الشيفت غير متاح'; end if;
  select count(*), coalesce(sum(total),0) into n, t from sales where shift_id=p_id and not voided;
  update shifts set deleted=true, deleted_by=u.id, deleted_at=now(), delete_reason=p_reason where id=p_id;
  perform write_audit('حذف شيفت','#'||left(p_id::text,6)||' · '||n||' عملية · إجمالي '||t||' EGP · السبب: '||p_reason);
end $$;

create or replace function public.restore_shift(p_id uuid, p_reason text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts;
begin
  u := cur_user();
  if u.role='user' then raise exception 'غير مصرح'; end if;
  if coalesce(trim(p_reason),'')='' then raise exception 'السبب إلزامي'; end if;
  select * into s from shifts where id=p_id for update;
  if s.id is null or not s.deleted then raise exception 'الشيفت غير محذوف'; end if;
  if s.status='open' and exists(select 1 from shifts where status='open' and not deleted and id<>p_id) then
    raise exception 'يوجد شيفت مفتوح آخر، أغلقه أولاً';
  end if;
  update shifts set deleted=false, deleted_by=null, deleted_at=null, delete_reason=null where id=p_id;
  perform write_audit('استعادة شيفت','#'||left(p_id::text,6)||' · السبب: '||p_reason);
end $$;

-- ============ part v5 ============
-- Elite Pharmacy Cashier: migration v5 (run AFTER migration_v4.sql, once, in a NEW query).
-- Lets Admin manage staff (name, contact email, role, active/inactive) like the Manager.
-- The database still refuses to remove or deactivate the last active manager.

create or replace function public.manager_set_profile(p_id uuid, p_name text, p_contact text, p_role text, p_active boolean) returns void language plpgsql security definer set search_path=public as $$
declare u profiles;
begin
  u := cur_user();
  if u.role not in ('manager','admin') then raise exception 'غير مصرح'; end if;
  if p_role not in ('manager','admin','user') or coalesce(trim(p_name),'')='' then raise exception 'بيانات غير صحيحة'; end if;
  if (p_role<>'manager' or not p_active) and not exists(select 1 from profiles where role='manager' and active and id<>p_id) then
    raise exception 'لا يمكن إزالة آخر مدير';
  end if;
  update profiles set name=trim(p_name), contact_email=nullif(trim(p_contact),''), role=p_role, active=p_active where id=p_id;
  perform write_audit('تعديل موظف', trim(p_name)||' · الصلاحية '||p_role||' · '||case when p_active then 'مفعّل' else 'موقوف' end);
end $$;

-- ============ part v7 ============
-- Elite Pharmacy Cashier: migration v7 (run AFTER migration_v6.sql, once, in a NEW query).
-- Pharmacists (role "user") no longer see deleted sales at all.
-- Admin and Manager still see everything, including deleted sales and the audit log.

drop policy if exists r on public.sales;
create policy r on public.sales for select to authenticated using (
  public.my_role() in ('manager','admin')
  or (public.my_role()='user' and not voided
      and (staff_id=auth.uid()
           or exists(select 1 from public.shifts s where s.id=shift_id and s.status='open'))));

-- ============ part v8 ============
-- Elite Pharmacy Cashier: migration v8 (run AFTER migration_v3_to_v7_final.sql, once, in a NEW query).
-- 1) Live updates: other phones see new sales within about a second instead of waiting for the 8-second refresh.
-- 2) Limit: at most 3 different pharmacists (role "user") can record sales in the same shift.
--    Admin and Manager are not counted and are never blocked. To change the limit, edit "n>=3" below and re-run.

do $$
declare t text;
begin
  if exists(select 1 from pg_publication where pubname='supabase_realtime') then
    foreach t in array array['sales','shifts','audit_log','profiles'] loop
      begin
        execute format('alter publication supabase_realtime add table public.%I', t);
      exception when duplicate_object then null;
      end;
    end loop;
  end if;
end $$;

create or replace function public.add_sale(p_cash numeric, p_visa numeric, p_key uuid) returns uuid language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; v uuid; n int;
begin
  u := cur_user();
  select * into s from shifts where status='open' and not deleted for update;
  if s.id is null then raise exception 'لا يوجد شيفت مفتوح'; end if;
  select id into v from sales where idem_key=p_key;
  if v is not null then return v; end if;
  if u.role='user' and not exists(select 1 from sales where shift_id=s.id and staff_id=u.id) then
    select count(distinct sa.staff_id) into n from sales sa join profiles pr on pr.id=sa.staff_id
      where sa.shift_id=s.id and pr.role='user';
    if n>=3 then raise exception 'الحد الأقصى 3 موظفين في الشيفت الواحد'; end if;
  end if;
  insert into sales(shift_id,staff_id,cash,visa,idem_key) values(s.id,u.id,p_cash,p_visa,p_key) returning id into v;
  perform write_audit('تسجيل بيع', (p_cash+p_visa)||' EGP (كاش '||p_cash||' / فيزا '||p_visa||') · عملية #'||left(v::text,6));
  return v;
end $$;

-- ============ part v10 ============
-- Elite Pharmacy Cashier: migration v10 (run AFTER migration_v8.sql, once, in a NEW query).
-- Replaces migration_v9: run THIS one whether or not you already ran v9.
--
-- "Max 3" now means max 3 pharmacists PRESENT at the same time in a shift.
--  * A pharmacist joins a shift when she records her first sale in it.
--  * She can tap "مغادرة" when she leaves, which frees her place (her sales stay under her name).
--  * Admin/Manager can mark someone as left if they forgot.
--  * Only a pharmacist who is present (or the opener who never joined) can close the shift; Admin/Manager can always close.
--  * The last pharmacist present can't just leave: she must close the shift.

create table if not exists public.shift_members(
  shift_id uuid not null references public.shifts(id),
  staff_id uuid not null references public.profiles(id),
  joined_at timestamptz not null default now(),
  left_at timestamptz,
  primary key (shift_id, staff_id));

alter table public.shift_members enable row level security;
revoke all on public.shift_members from anon, authenticated;
grant select on public.shift_members to authenticated;
drop policy if exists r on public.shift_members;
create policy r on public.shift_members for select to authenticated using (public.is_active());

-- Anyone who already recorded a sale in the currently open shift counts as present.
insert into public.shift_members(shift_id, staff_id)
  select distinct sa.shift_id, sa.staff_id
  from public.sales sa
  join public.shifts sh on sh.id=sa.shift_id and sh.status='open' and not sh.deleted
  join public.profiles pr on pr.id=sa.staff_id and pr.role='user'
on conflict do nothing;

do $$
begin
  if exists(select 1 from pg_publication where pubname='supabase_realtime') then
    begin alter publication supabase_realtime add table public.shift_members;
    exception when duplicate_object then null;
    end;
  end if;
end $$;

create or replace function public.add_sale(p_cash numeric, p_visa numeric, p_key uuid) returns uuid language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; v uuid; m shift_members; n int;
begin
  u := cur_user();
  select * into s from shifts where status='open' and not deleted for update;
  if s.id is null then raise exception 'لا يوجد شيفت مفتوح'; end if;
  select id into v from sales where idem_key=p_key;
  if v is not null then return v; end if;
  if u.role='user' then
    select * into m from shift_members where shift_id=s.id and staff_id=u.id;
    if m.staff_id is null or m.left_at is not null then
      select count(*) into n from shift_members where shift_id=s.id and left_at is null;
      if n>=3 then raise exception 'الحد الأقصى 3 موظفين حاضرين في الشيفت. يجب أن يغادر أحدهم أولاً'; end if;
      insert into shift_members(shift_id,staff_id) values(s.id,u.id)
        on conflict(shift_id,staff_id) do update set left_at=null, joined_at=now();
    end if;
  end if;
  insert into sales(shift_id,staff_id,cash,visa,idem_key) values(s.id,u.id,p_cash,p_visa,p_key) returning id into v;
  perform write_audit('تسجيل بيع', (p_cash+p_visa)||' EGP (كاش '||p_cash||' / فيزا '||p_visa||') · عملية #'||left(v::text,6));
  return v;
end $$;

create or replace function public.close_shift(p_cash numeric, p_visa numeric, p_note text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; ec numeric; ev numeric;
begin
  u := cur_user();
  select * into s from shifts where status='open' and not deleted for update;
  if s.id is null then raise exception 'لا يوجد شيفت مفتوح'; end if;
  if u.role='user'
     and not exists(select 1 from shift_members where shift_id=s.id and staff_id=u.id and left_at is null)
     and not (s.opened_by=u.id and not exists(select 1 from shift_members where shift_id=s.id and staff_id=u.id)) then
    raise exception 'يغلق الشيفت من هو حاضر فيه فقط';
  end if;
  select coalesce(sum(cash),0), coalesce(sum(visa),0) into ec, ev from sales where shift_id=s.id and not voided;
  update shifts set status='closed', closed_by=u.id, closed_at=now(), exp_cash=ec, exp_visa=ev,
    counted_cash=p_cash, counted_visa=p_visa, note=p_note where id=s.id;
  update shift_members set left_at=coalesce(left_at,now()) where shift_id=s.id;
  perform write_audit('إغلاق شيفت','#'||left(s.id::text,6)||' · مسجل: '||(ec+ev)||' · فرق الكاش '||(p_cash-ec)||' · فرق الفيزا '||(p_visa-ev)
    ||case when coalesce(p_note,'')<>'' then ' · '||p_note else '' end);
end $$;

create or replace function public.leave_shift() returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts;
begin
  u := cur_user();
  select * into s from shifts where status='open' and not deleted;
  if s.id is null then raise exception 'لا يوجد شيفت مفتوح'; end if;
  if not exists(select 1 from shift_members where shift_id=s.id and staff_id=u.id and left_at is null) then
    raise exception 'لست ضمن الحاضرين في الشيفت';
  end if;
  if (select count(*) from shift_members where shift_id=s.id and left_at is null)<=1 then
    raise exception 'أنت آخر حاضر: أغلق الشيفت بدلاً من المغادرة';
  end if;
  update shift_members set left_at=now() where shift_id=s.id and staff_id=u.id;
  perform write_audit('مغادرة شيفت','#'||left(s.id::text,6)||' · '||u.name);
end $$;

create or replace function public.set_member_left(p_staff uuid) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts;
begin
  u := cur_user();
  if u.role='user' then raise exception 'غير مصرح'; end if;
  select * into s from shifts where status='open' and not deleted;
  if s.id is null then raise exception 'لا يوجد شيفت مفتوح'; end if;
  update shift_members set left_at=now() where shift_id=s.id and staff_id=p_staff and left_at is null;
  if not found then raise exception 'الموظف ليس حاضراً في الشيفت'; end if;
  perform write_audit('تسجيل مغادرة شيفت','#'||left(s.id::text,6)||' · '||(select name from profiles where id=p_staff));
end $$;

revoke execute on function public.leave_shift(), public.set_member_left(uuid) from public, anon;
grant execute on function public.leave_shift(), public.set_member_left(uuid) to authenticated;

-- ============ part v11 ============
-- Elite Pharmacy Cashier: migration v11 (run AFTER migration_v10.sql, once, in a NEW query).
-- Order of everything not yet run: migration_v8.sql, migration_v10.sql, then this file. Skip migration_v9.sql.
--
-- * Shifts have a type: morning (8-16), evening (16-24), night (0-8). Chosen when opening ("auto" = by the clock).
-- * Shifts are ALWAYS closed manually. Nothing closes by itself.
-- * If someone forgets, Admin/Manager can close it WITHOUT counts. The shift is then marked "awaiting count"
--   and a pharmacist who worked in it (or Admin/Manager) enters the real cash and visa later.

alter table public.shifts
  add column if not exists shift_type text check (shift_type in ('morning','evening','night')),
  add column if not exists count_pending boolean not null default false,
  add column if not exists counted_at timestamptz,
  add column if not exists counted_by uuid references public.profiles(id);

-- Internal helpers (not callable from the app)
create or replace function public.window_type(p_at timestamptz) returns text language sql stable as $$
  select case when extract(hour from (p_at at time zone 'Africa/Cairo'))>=16 then 'evening'
              when extract(hour from (p_at at time zone 'Africa/Cairo'))>=8 then 'morning'
              else 'night' end $$;

create or replace function public.window_start(p_at timestamptz) returns timestamptz language sql stable as $$
  select (date_trunc('day', p_at at time zone 'Africa/Cairo')
          + case public.window_type(p_at) when 'evening' then interval '16 hours'
                                          when 'morning' then interval '8 hours'
                                          else interval '0 hours' end) at time zone 'Africa/Cairo' $$;

create or replace function public.next_type(p text) returns text language sql immutable as $$
  select case p when 'morning' then 'evening' when 'evening' then 'night' else 'morning' end $$;

drop function if exists public.open_shift();
create or replace function public.open_shift(p_type text default 'auto') returns uuid language plpgsql security definer set search_path=public as $$
declare u profiles; v uuid; t text := coalesce(p_type,'auto'); w_t text; w_s timestamptz; ls shifts;
begin
  u := cur_user();
  if t not in ('auto','morning','evening','night') then raise exception 'نوع الشيفت غير صحيح'; end if;
  if t='auto' then
    w_t := window_type(now()); w_s := window_start(now()); t := w_t;
    -- if the latest shift of this same type was closed early inside this window, the next one is the following type
    select * into ls from shifts where not deleted and status='closed' order by closed_at desc nulls last limit 1;
    if ls.id is not null and ls.shift_type=w_t and ls.closed_at>=w_s then t := next_type(w_t); end if;
  end if;
  begin
    insert into shifts(opened_by, shift_type) values(u.id, t) returning id into v;
  exception when unique_violation then
    raise exception 'يوجد شيفت مفتوح بالفعل: يجب إغلاقه أولاً (إن نسي زميلك، فالأدمن أو المدير يغلقه)';
  end;
  perform write_audit('فتح شيفت','شيفت #'||left(v::text,6)||' · '||t);
  return v;
end $$;

drop function if exists public.close_shift(numeric,numeric,text);
create or replace function public.close_shift(p_cash numeric, p_visa numeric, p_note text, p_shift uuid default null) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; ec numeric; ev numeric; pend boolean;
begin
  u := cur_user();
  if p_shift is not null then
    select * into s from shifts where id=p_shift for update;
    if s.id is null or s.deleted or s.status<>'open' then raise exception 'الشيفت المعروض لم يعد مفتوحاً، حدّث الصفحة'; end if;
  else
    select * into s from shifts where status='open' and not deleted for update;
    if s.id is null then raise exception 'لا يوجد شيفت مفتوح'; end if;
  end if;
  pend := (p_cash is null or p_visa is null);
  if pend and u.role='user' then raise exception 'أدخل الكاش والفيزا الفعليين'; end if;
  if u.role='user'
     and not exists(select 1 from shift_members where shift_id=s.id and staff_id=u.id and left_at is null)
     and not (s.opened_by=u.id and not exists(select 1 from shift_members where shift_id=s.id and staff_id=u.id)) then
    raise exception 'يغلق الشيفت من هو حاضر فيه فقط. إن نسي زميلك، اطلب من الأدمن أو المدير إغلاقه';
  end if;
  select coalesce(sum(cash),0), coalesce(sum(visa),0) into ec, ev from sales where shift_id=s.id and not voided;
  update shifts set status='closed', closed_by=u.id, closed_at=now(), exp_cash=ec, exp_visa=ev,
    counted_cash=case when pend then null else p_cash end, counted_visa=case when pend then null else p_visa end,
    count_pending=pend, note=p_note where id=s.id;
  update shift_members set left_at=coalesce(left_at,now()) where shift_id=s.id;
  perform write_audit('إغلاق شيفت','#'||left(s.id::text,6)||' · مسجل: '||(ec+ev)
    ||case when pend then ' · بانتظار الجرد' else ' · فرق الكاش '||(p_cash-ec)||' · فرق الفيزا '||(p_visa-ev) end
    ||case when coalesce(p_note,'')<>'' then ' · '||p_note else '' end);
end $$;

create or replace function public.submit_count(p_shift uuid, p_cash numeric, p_visa numeric, p_note text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; ec numeric; ev numeric;
begin
  u := cur_user();
  if p_cash is null or p_visa is null then raise exception 'أدخل الكاش والفيزا الفعليين'; end if;
  select * into s from shifts where id=p_shift for update;
  if s.id is null or s.deleted or s.status<>'closed' or not s.count_pending then raise exception 'لا يوجد جرد معلّق لهذا الشيفت'; end if;
  if u.role='user' and not exists(select 1 from shift_members where shift_id=s.id and staff_id=u.id) then
    raise exception 'الجرد لمن شارك في الشيفت فقط';
  end if;
  select coalesce(sum(cash),0), coalesce(sum(visa),0) into ec, ev from sales where shift_id=s.id and not voided;
  update shifts set counted_cash=p_cash, counted_visa=p_visa, count_pending=false, counted_at=now(), counted_by=u.id,
    note=coalesce(nullif(trim(p_note),''), note) where id=s.id;
  perform write_audit('جرد شيفت','#'||left(s.id::text,6)||' · مسجل: '||(ec+ev)||' · فرق الكاش '||(p_cash-ec)||' · فرق الفيزا '||(p_visa-ev)
    ||' · أُدخل الجرد بعد الإغلاق');
end $$;

revoke execute on function public.window_type(timestamptz), public.window_start(timestamptz), public.next_type(text) from public, anon, authenticated;
revoke execute on function public.open_shift(text), public.close_shift(numeric,numeric,text,uuid), public.submit_count(uuid,numeric,numeric,text) from public, anon;
grant execute on function public.open_shift(text), public.close_shift(numeric,numeric,text,uuid), public.submit_count(uuid,numeric,numeric,text) to authenticated;

-- ============ part v12 ============
-- Elite Pharmacy Cashier: migration v12 (drawer-holder model).
-- The person who opens the shift in the app = the person who opened the physical drawer ("المسؤول عن الخزنة").
--  * Everyone records their own sales; they all go into that one drawer's total.
--  * Only the drawer holder closes the shift (any time) and enters the real counted cash and visa.
--  * Admin/Manager can close any shift (without counts if someone forgot) and enter a pending count.
--  * The drawer holder can see ALL sales of the shifts they hold (to compare with the real drawer).

-- Leaving a shift only frees a place. It no longer matters who is "last present".
create or replace function public.leave_shift() returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts;
begin
  u := cur_user();
  select * into s from shifts where status='open' and not deleted;
  if s.id is null then raise exception 'لا يوجد شيفت مفتوح'; end if;
  update shift_members set left_at=now() where shift_id=s.id and staff_id=u.id and left_at is null;
  if not found then raise exception 'لست ضمن الحاضرين في الشيفت'; end if;
  perform write_audit('مغادرة شيفت','#'||left(s.id::text,6)||' · '||u.name);
end $$;

create or replace function public.close_shift(p_cash numeric, p_visa numeric, p_note text, p_shift uuid default null) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; ec numeric; ev numeric; pend boolean;
begin
  u := cur_user();
  if p_shift is not null then
    select * into s from shifts where id=p_shift for update;
    if s.id is null or s.deleted or s.status<>'open' then raise exception 'الشيفت المعروض لم يعد مفتوحاً، حدّث الصفحة'; end if;
  else
    select * into s from shifts where status='open' and not deleted for update;
    if s.id is null then raise exception 'لا يوجد شيفت مفتوح'; end if;
  end if;
  pend := (p_cash is null or p_visa is null);
  if u.role='user' then
    if s.opened_by is distinct from u.id then
      raise exception 'يغلق الشيفت المسؤول عن الخزنة فقط. إن لم يكن موجوداً، اطلب من الأدمن أو المدير إغلاقه';
    end if;
    if pend then raise exception 'أدخل الكاش والفيزا الفعليين'; end if;
  end if;
  select coalesce(sum(cash),0), coalesce(sum(visa),0) into ec, ev from sales where shift_id=s.id and not voided;
  update shifts set status='closed', closed_by=u.id, closed_at=now(), exp_cash=ec, exp_visa=ev,
    counted_cash=case when pend then null else p_cash end, counted_visa=case when pend then null else p_visa end,
    count_pending=pend, note=p_note where id=s.id;
  update shift_members set left_at=coalesce(left_at,now()) where shift_id=s.id;
  perform write_audit('إغلاق شيفت','#'||left(s.id::text,6)||' · المسؤول عن الخزنة: '||coalesce((select name from profiles where id=s.opened_by),'؟')
    ||' · مسجل: '||(ec+ev)
    ||case when pend then ' · بانتظار الجرد' else ' · فرق الكاش '||(p_cash-ec)||' · فرق الفيزا '||(p_visa-ev) end
    ||case when coalesce(p_note,'')<>'' then ' · '||p_note else '' end);
end $$;

create or replace function public.submit_count(p_shift uuid, p_cash numeric, p_visa numeric, p_note text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; ec numeric; ev numeric;
begin
  u := cur_user();
  if p_cash is null or p_visa is null then raise exception 'أدخل الكاش والفيزا الفعليين'; end if;
  select * into s from shifts where id=p_shift for update;
  if s.id is null or s.deleted or s.status<>'closed' or not s.count_pending then raise exception 'لا يوجد جرد معلّق لهذا الشيفت'; end if;
  if u.role='user' and s.opened_by is distinct from u.id then raise exception 'الجرد للمسؤول عن الخزنة فقط'; end if;
  select coalesce(sum(cash),0), coalesce(sum(visa),0) into ec, ev from sales where shift_id=s.id and not voided;
  update shifts set counted_cash=p_cash, counted_visa=p_visa, count_pending=false, counted_at=now(), counted_by=u.id,
    note=coalesce(nullif(trim(p_note),''), note) where id=s.id;
  perform write_audit('جرد شيفت','#'||left(s.id::text,6)||' · مسجل: '||(ec+ev)||' · فرق الكاش '||(p_cash-ec)||' · فرق الفيزا '||(p_visa-ev)
    ||' · أُدخل الجرد بعد الإغلاق');
end $$;

-- A pharmacist sees: her own sales, every sale of the open shift, and every sale of any shift whose drawer she holds.
drop policy if exists r on public.sales;
create policy r on public.sales for select to authenticated using (
  public.my_role() in ('manager','admin')
  or (public.my_role()='user' and not voided
      and (staff_id=auth.uid()
           or exists(select 1 from public.shifts s where s.id=shift_id and (s.status='open' or s.opened_by=auth.uid())))));

-- ============ part v13 ============
-- Elite Pharmacy Cashier: migration v13 (run AFTER migration_v8_to_v12_final.sql, once, in a NEW query).
-- The audit log is readable only by Admin and Manager. Pharmacists no longer see any audit rows at all.

drop policy if exists r on public.audit_log;
create policy r on public.audit_log for select to authenticated using (
  public.my_role() in ('manager','admin'));

-- ============ part v14 ============
-- Elite Pharmacy Cashier: migration v14 (run AFTER migration_v8_to_v12_final.sql, once, in a NEW query).
-- Removes the limit on how many pharmacists can work in a shift. The presence list ("الحاضرون") stays.

create or replace function public.add_sale(p_cash numeric, p_visa numeric, p_key uuid) returns uuid language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; v uuid;
begin
  u := cur_user();
  select * into s from shifts where status='open' and not deleted for update;
  if s.id is null then raise exception 'لا يوجد شيفت مفتوح'; end if;
  select id into v from sales where idem_key=p_key;
  if v is not null then return v; end if;
  if u.role='user' then
    insert into shift_members(shift_id,staff_id) values(s.id,u.id)
      on conflict(shift_id,staff_id) do update set left_at=null, joined_at=now() where shift_members.left_at is not null;
  end if;
  insert into sales(shift_id,staff_id,cash,visa,idem_key) values(s.id,u.id,p_cash,p_visa,p_key) returning id into v;
  perform write_audit('تسجيل بيع', (p_cash+p_visa)||' EGP (كاش '||p_cash||' / فيزا '||p_visa||') · عملية #'||left(v::text,6));
  return v;
end $$;

-- ============ part v15 ============
-- Elite Pharmacy Cashier: migration v15 (run AFTER migration_v3_to_v14_final.sql, once, in a NEW query).
-- Permanent removal of a shift (Admin / Manager only), e.g. for test data or a shift entered by mistake.
-- Safety: the shift must first be deleted (hidden) with "حذف الشيفت". Then, from the deleted list, "حذف نهائي"
-- erases the shift and all its sales for good. Before erasing, the shift's details and EVERY sale (amount, person,
-- deleted or not) are written into the audit log, which can never be edited or erased.

create or replace function public.purge_shift(p_id uuid, p_reason text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; n int; t numeric; snap text;
begin
  u := cur_user();
  if u.role='user' then raise exception 'غير مصرح'; end if;
  if coalesce(trim(p_reason),'')='' then raise exception 'السبب إلزامي'; end if;
  select * into s from shifts where id=p_id for update;
  if s.id is null then raise exception 'الشيفت غير موجود'; end if;
  if not s.deleted then raise exception 'احذف الشيفت أولاً، ثم احذفه نهائياً من قائمة المحذوفة'; end if;
  select count(*), coalesce(sum(sa.total) filter (where not sa.voided),0),
         coalesce(string_agg('#'||left(sa.id::text,6)||' '||coalesce((select p.name from profiles p where p.id=sa.staff_id),'؟')
                 ||' كاش '||sa.cash||' فيزا '||sa.visa||case when sa.voided then ' (محذوفة)' else '' end, ' ; ' order by sa.created_at),'')
    into n, t, snap from sales sa where sa.shift_id=p_id;
  perform write_audit('حذف نهائي لشيفت','#'||left(p_id::text,6)||' · '||coalesce(s.shift_type,'-')
    ||' · المسؤول عن الخزنة: '||coalesce((select name from profiles where id=s.opened_by),'؟')
    ||' · '||n||' عملية · إجمالي '||t||' EGP · السبب: '||p_reason||' · العمليات: '||snap);
  delete from sales where shift_id=p_id;
  delete from shift_members where shift_id=p_id;
  delete from shifts where id=p_id;
end $$;

revoke execute on function public.purge_shift(uuid,text) from public, anon;
grant execute on function public.purge_shift(uuid,text) to authenticated;
