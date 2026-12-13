-- Elite Pharmacy Cashier: Supabase schema. Paste into SQL Editor and run once.

create table public.profiles(
  id uuid primary key references auth.users(id) on delete cascade,
  name text not null,
  role text not null default 'cashier' check (role in ('admin','cashier')),
  active boolean not null default false,
  created_at timestamptz not null default now());

create table public.shifts(
  id uuid primary key default gen_random_uuid(),
  status text not null default 'open' check (status in ('open','closed')),
  opened_by uuid not null references profiles(id),
  opened_at timestamptz not null default now(),
  closed_by uuid references profiles(id),
  closed_at timestamptz,
  exp_cash numeric(12,2), exp_visa numeric(12,2),
  counted_cash numeric(12,2), counted_visa numeric(12,2),
  note text);
create unique index one_open_shift on public.shifts(status) where status='open';

create table public.sales(
  id uuid primary key default gen_random_uuid(),
  shift_id uuid not null references shifts(id),
  staff_id uuid not null references profiles(id),
  created_at timestamptz not null default now(),
  cash numeric(12,2) not null check (cash>=0),
  visa numeric(12,2) not null check (visa>=0),
  total numeric(12,2) generated always as (cash+visa) stored,
  voided boolean not null default false,
  last_edit_reason text,
  edited_by uuid references profiles(id),
  edited_at timestamptz,
  idem_key uuid unique,
  check (cash+visa>0));

create table public.audit_log(
  id bigint generated always as identity primary key,
  at timestamptz not null default now(),
  actor_id uuid,
  actor_name text not null,
  action text not null,
  detail text not null,
  prev_hash text,
  hash text not null);

-- Audit log is append-only: any UPDATE/DELETE/TRUNCATE raises an error.
create function public.audit_immutable() returns trigger language plpgsql as $$
begin raise exception 'audit_log is append-only'; end $$;
create trigger audit_no_change before update or delete on public.audit_log
  for each row execute function public.audit_immutable();
create trigger audit_no_truncate before truncate on public.audit_log
  for each statement execute function public.audit_immutable();

-- First user to sign up becomes admin. Everyone else starts inactive until an admin approves.
create function public.handle_new_user() returns trigger language plpgsql security definer set search_path=public as $$
declare first boolean;
begin
  first := not exists(select 1 from public.profiles);
  insert into public.profiles(id,name,role,active)
  values(new.id, coalesce(new.raw_user_meta_data->>'name', split_part(new.email,'@',1)),
         case when first then 'admin' else 'cashier' end, first);
  return new;
end $$;
create trigger on_auth_user_created after insert on auth.users
  for each row execute function public.handle_new_user();

create function public.is_active() returns boolean language sql stable security definer set search_path=public as $$
  select exists(select 1 from profiles where id=auth.uid() and active) $$;

create function public.cur_user() returns public.profiles language plpgsql stable security definer set search_path=public as $$
declare p profiles;
begin
  select * into p from profiles where id=auth.uid() and active;
  if p.id is null then raise exception 'غير مصرح'; end if;
  return p;
end $$;

-- Hash-chained audit writer
create function public.write_audit(p_action text, p_detail text) returns void language plpgsql security definer set search_path=public as $$
declare v_prev text; v_name text; v_at timestamptz := now(); v_hash text;
begin
  perform pg_advisory_xact_lock(7001);
  select hash into v_prev from audit_log order by id desc limit 1;
  select name into v_name from profiles where id=auth.uid();
  v_hash := encode(sha256(convert_to(coalesce(v_prev,'')||'|'||extract(epoch from v_at)::text||'|'||coalesce(auth.uid()::text,'')||'|'||p_action||'|'||p_detail,'UTF8')),'hex');
  insert into audit_log(at,actor_id,actor_name,action,detail,prev_hash,hash)
  values(v_at,auth.uid(),coalesce(v_name,'?'),p_action,p_detail,v_prev,v_hash);
end $$;

create function public.verify_audit() returns table(ok boolean, bad_id bigint) language plpgsql security definer set search_path=public as $$
declare r record; p text := null; h text;
begin
  perform cur_user();
  for r in select * from audit_log order by id loop
    h := encode(sha256(convert_to(coalesce(p,'')||'|'||extract(epoch from r.at)::text||'|'||coalesce(r.actor_id::text,'')||'|'||r.action||'|'||r.detail,'UTF8')),'hex');
    if r.hash <> h or r.prev_hash is distinct from p then return query select false, r.id; return; end if;
    p := r.hash;
  end loop;
  return query select true, null::bigint;
end $$;

create function public.open_shift() returns uuid language plpgsql security definer set search_path=public as $$
declare u profiles; v uuid;
begin
  u := cur_user();
  begin
    insert into shifts(opened_by) values(u.id) returning id into v;
  exception when unique_violation then
    raise exception 'يوجد شيفت مفتوح بالفعل';
  end;
  perform write_audit('فتح شيفت','شيفت #'||left(v::text,6));
  return v;
end $$;

create function public.add_sale(p_cash numeric, p_visa numeric, p_key uuid) returns uuid language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; v uuid;
begin
  u := cur_user();
  select * into s from shifts where status='open' for share;
  if s.id is null then raise exception 'لا يوجد شيفت مفتوح'; end if;
  insert into sales(shift_id,staff_id,cash,visa,idem_key) values(s.id,u.id,p_cash,p_visa,p_key)
    on conflict(idem_key) do nothing returning id into v;
  if v is null then return (select id from sales where idem_key=p_key); end if;
  perform write_audit('تسجيل بيع', (p_cash+p_visa)||' EGP (كاش '||p_cash||' / فيزا '||p_visa||') · عملية #'||left(v::text,6));
  return v;
end $$;

create function public.edit_sale(p_id uuid, p_cash numeric, p_visa numeric, p_reason text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; x sales; s shifts;
begin
  u := cur_user();
  if coalesce(trim(p_reason),'')='' then raise exception 'سبب التعديل إلزامي'; end if;
  select * into x from sales where id=p_id for update;
  if x.id is null then raise exception 'العملية غير موجودة'; end if;
  if x.voided then raise exception 'العملية ملغاة'; end if;
  select * into s from shifts where id=x.shift_id;
  if s.status='closed' then
    if u.role<>'admin' then raise exception 'الشيفت مغلق: التعديل للمدير فقط'; end if;
    if p_cash+p_visa<>x.total then raise exception 'بعد الإغلاق لا يتغير إجمالي البيع'; end if;
  end if;
  update sales set cash=p_cash, visa=p_visa, last_edit_reason=p_reason, edited_by=u.id, edited_at=now() where id=p_id;
  perform write_audit('تعديل بيع','#'||left(p_id::text,6)||' · قبل: كاش '||x.cash||' / فيزا '||x.visa||' · بعد: كاش '||p_cash||' / فيزا '||p_visa
    ||' · الموظف الأصلي: '||(select name from profiles where id=x.staff_id)||' · السبب: '||p_reason);
end $$;

create function public.void_sale(p_id uuid, p_reason text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; x sales; s shifts;
begin
  u := cur_user();
  if coalesce(trim(p_reason),'')='' then raise exception 'السبب إلزامي'; end if;
  select * into x from sales where id=p_id for update;
  if x.id is null or x.voided then raise exception 'العملية غير متاحة'; end if;
  select * into s from shifts where id=x.shift_id;
  if s.status='closed' and u.role<>'admin' then raise exception 'الشيفت مغلق: الإلغاء للمدير فقط'; end if;
  update sales set voided=true, last_edit_reason=p_reason, edited_by=u.id, edited_at=now() where id=p_id;
  perform write_audit('إلغاء بيع','#'||left(p_id::text,6)||' · '||x.total||' EGP · الموظف الأصلي: '||(select name from profiles where id=x.staff_id)||' · السبب: '||p_reason);
end $$;

create function public.close_shift(p_cash numeric, p_visa numeric, p_note text) returns void language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; ec numeric; ev numeric;
begin
  u := cur_user();
  select * into s from shifts where status='open' for update;
  if s.id is null then raise exception 'لا يوجد شيفت مفتوح'; end if;
  select coalesce(sum(cash),0), coalesce(sum(visa),0) into ec, ev from sales where shift_id=s.id and not voided;
  update shifts set status='closed', closed_by=u.id, closed_at=now(), exp_cash=ec, exp_visa=ev,
    counted_cash=p_cash, counted_visa=p_visa, note=p_note where id=s.id;
  perform write_audit('إغلاق شيفت','#'||left(s.id::text,6)||' · مسجل: '||(ec+ev)||' · فرق الكاش '||(p_cash-ec)||' · فرق الفيزا '||(p_visa-ev)
    ||case when coalesce(p_note,'')<>'' then ' · '||p_note else '' end);
end $$;

create function public.admin_set_profile(p_id uuid, p_name text, p_role text, p_active boolean) returns void language plpgsql security definer set search_path=public as $$
declare u profiles;
begin
  u := cur_user();
  if u.role<>'admin' then raise exception 'للمدير فقط'; end if;
  if p_role not in ('admin','cashier') or coalesce(trim(p_name),'')='' then raise exception 'بيانات غير صحيحة'; end if;
  if (p_role<>'admin' or not p_active) and not exists(select 1 from profiles where role='admin' and active and id<>p_id) then
    raise exception 'لا يمكن إزالة آخر مدير';
  end if;
  update profiles set name=trim(p_name), role=p_role, active=p_active where id=p_id;
  perform write_audit('تعديل موظف', trim(p_name)||' · الصلاحية '||p_role||' · '||case when p_active then 'مفعّل' else 'موقوف' end);
end $$;

-- Lock down: clients can only READ tables; every write goes through the functions above.
alter table public.profiles  enable row level security;
alter table public.shifts    enable row level security;
alter table public.sales     enable row level security;
alter table public.audit_log enable row level security;
create policy r on public.profiles  for select to authenticated using (public.is_active());
create policy r on public.shifts    for select to authenticated using (public.is_active());
create policy r on public.sales     for select to authenticated using (public.is_active());
create policy r on public.audit_log for select to authenticated using (public.is_active());

revoke all on all tables in schema public from anon, authenticated;
grant select on public.profiles, public.shifts, public.sales, public.audit_log to authenticated;
revoke execute on all functions in schema public from public, anon, authenticated;
grant execute on function public.is_active(), public.verify_audit(), public.open_shift(),
  public.add_sale(numeric,numeric,uuid), public.edit_sale(uuid,numeric,numeric,text),
  public.void_sale(uuid,text), public.close_shift(numeric,numeric,text),
  public.admin_set_profile(uuid,text,text,boolean) to authenticated;
