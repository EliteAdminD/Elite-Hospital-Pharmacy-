-- Elite Pharmacy Cashier: migration v18 (run AFTER migration_v16_and_v17.sql, once, in a NEW query).
-- 1) Returns (المرتجعات): any active user can record a return in the open shift. It is stored as a NEGATIVE sale,
--    so every total (shift total, expected cash/visa at close, daily totals) is automatically net of returns.
-- 2) daily_totals(): total money per day (Cairo time), for Admin and Manager only.

alter table public.sales add column if not exists is_return boolean not null default false;
alter table public.sales add column if not exists return_reason text;

-- replace the old "amounts must be positive" checks with checks that allow negative amounts for returns only
do $$
declare c record;
begin
  for c in select conname from pg_constraint where conrelid='public.sales'::regclass and contype='c' loop
    execute format('alter table public.sales drop constraint %I', c.conname);
  end loop;
end $$;

alter table public.sales add constraint sales_amounts check (
  (not is_return and cash>=0 and visa>=0 and cash+visa>0)
  or (is_return and cash<=0 and visa<=0 and cash+visa<0));

alter table public.sales add column if not exists return_of uuid references public.sales(id);

-- remove the older version (without a linked sale) so it can't be used
drop function if exists public.add_return(numeric,numeric,text,uuid);

-- A return must be linked to one original sale. It cannot refund more than that sale took (cash against cash, visa against visa),
-- counting earlier returns of the same sale. It is recorded in the CURRENT open shift (that is where the money leaves the drawer).
create or replace function public.add_return(p_sale uuid, p_cash numeric, p_visa numeric, p_reason text, p_key uuid) returns uuid language plpgsql security definer set search_path=public as $$
declare u profiles; s shifts; o sales; os shifts; v uuid; c numeric := coalesce(p_cash,0); z numeric := coalesce(p_visa,0); rc numeric; rv numeric;
begin
  u := cur_user();
  if c<0 or z<0 or c+z<=0 then raise exception 'مبلغ المرتجع غير صحيح'; end if;
  if coalesce(trim(p_reason),'')='' then raise exception 'سبب المرتجع إلزامي'; end if;
  select * into o from sales where id=p_sale for update;
  if o.id is null or o.voided or o.is_return then raise exception 'العملية الأصلية غير متاحة للإرجاع'; end if;
  select * into os from shifts where id=o.shift_id;
  if os.deleted then raise exception 'شيفت العملية الأصلية محذوف'; end if;
  if u.role='user' and (o.created_at at time zone 'Africa/Cairo')::date <> (now() at time zone 'Africa/Cairo')::date then
    raise exception 'مرتجعات الأيام السابقة للأدمن أو المدير فقط';
  end if;
  select * into s from shifts where status='open' and not deleted for update;
  if s.id is null then raise exception 'لا يوجد شيفت مفتوح'; end if;
  select id into v from sales where idem_key=p_key;
  if v is not null then return v; end if;
  select coalesce(-sum(cash),0), coalesce(-sum(visa),0) into rc, rv from sales where return_of=o.id and not voided;
  if c > o.cash - rc then raise exception 'مرتجع الكاش أكبر من المتبقي في العملية الأصلية (%)', o.cash - rc; end if;
  if z > o.visa - rv then raise exception 'مرتجع الفيزا أكبر من المتبقي في العملية الأصلية (%)', o.visa - rv; end if;
  if u.role='user' then
    insert into shift_members(shift_id,staff_id) values(s.id,u.id)
      on conflict(shift_id,staff_id) do update set left_at=null, joined_at=now() where shift_members.left_at is not null;
  end if;
  insert into sales(shift_id,staff_id,cash,visa,is_return,return_of,return_reason,idem_key)
    values(s.id,u.id,-c,-z,true,o.id,trim(p_reason),p_key) returning id into v;
  perform write_audit('تسجيل مرتجع', (c+z)||' EGP (كاش '||c||' / فيزا '||z||') · على العملية #'||left(o.id::text,6)||' ('||o.total||' EGP، '||coalesce((select name from profiles where id=o.staff_id),'؟')||') · السبب: '||trim(p_reason)||' · عملية #'||left(v::text,6));
  return v;
end $$;

revoke execute on function public.add_return(uuid,numeric,numeric,text,uuid) from public, anon;
grant execute on function public.add_return(uuid,numeric,numeric,text,uuid) to authenticated;

create or replace function public.daily_totals(p_days int default 60)
returns table(day date, sales_cash numeric, sales_visa numeric, ret_cash numeric, ret_visa numeric,
              net_cash numeric, net_visa numeric, net_total numeric, n_sales int, n_returns int)
language plpgsql stable security definer set search_path=public as $$
begin
  if public.my_role() not in ('manager','admin') then raise exception 'غير مصرح'; end if;
  return query
  select (sa.created_at at time zone 'Africa/Cairo')::date,
    coalesce(sum(sa.cash) filter (where not sa.is_return),0),
    coalesce(sum(sa.visa) filter (where not sa.is_return),0),
    coalesce(-sum(sa.cash) filter (where sa.is_return),0),
    coalesce(-sum(sa.visa) filter (where sa.is_return),0),
    coalesce(sum(sa.cash),0), coalesce(sum(sa.visa),0), coalesce(sum(sa.cash+sa.visa),0),
    (count(*) filter (where not sa.is_return))::int, (count(*) filter (where sa.is_return))::int
  from sales sa join shifts sh on sh.id=sa.shift_id
  where not sa.voided and not sh.deleted
    and (sa.created_at at time zone 'Africa/Cairo')::date >= (now() at time zone 'Africa/Cairo')::date - greatest(p_days,1)
  group by 1 order by 1 desc;
end $$;

revoke execute on function public.daily_totals(int) from public, anon;
grant execute on function public.daily_totals(int) to authenticated;

-- List of sales that can be returned. The seller's name is shown to everyone. Any active user gets TODAY's sales (all pharmacists, any shift, even if the seller has left);
-- Admin / Manager also get the previous days. Shows how much of each sale is still returnable. Does not widen access to the sales table.
create or replace function public.returnable_sales(p_days int default 60)
returns table(id uuid, shift_id uuid, staff_id uuid, created_at timestamptz, cash numeric, visa numeric, rem_cash numeric, rem_visa numeric)
language plpgsql stable security definer set search_path=public as $$
declare u profiles; d0 date;
begin
  u := cur_user();
  d0 := case when u.role='user' then (now() at time zone 'Africa/Cairo')::date
             else (now() at time zone 'Africa/Cairo')::date - greatest(p_days,1) end;
  return query
  select sa.id, sa.shift_id, sa.staff_id, sa.created_at, sa.cash, sa.visa,
         sa.cash + coalesce((select sum(r.cash) from sales r where r.return_of=sa.id and not r.voided),0),
         sa.visa + coalesce((select sum(r.visa) from sales r where r.return_of=sa.id and not r.voided),0)
  from sales sa join shifts sh on sh.id=sa.shift_id
  where not sa.voided and not sa.is_return and not sh.deleted
    and (sa.created_at at time zone 'Africa/Cairo')::date >= d0
  order by sa.created_at desc limit 300;
end $$;

revoke execute on function public.returnable_sales(int) from public, anon;
grant execute on function public.returnable_sales(int) to authenticated;
