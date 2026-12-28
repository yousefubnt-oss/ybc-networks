-- YBC Networks — سرعات الاشتراك وطلبات رفع السرعة (2026-12-28)
-- يُنفَّذ في Supabase SQL Editor لمشروع ybc-networks (qcvvjbmhilvaklanyrlc).
-- آمن لإعادة التشغيل بالكامل. لا يحذف أي بيانات.
--
-- الباقات الثابتة (مطابقة لـ AppConfig.SPEED_TIERS في التطبيقين —
-- عدّل هنا وفي التطبيقين معاً عند تغيير الأسعار):
--   7 ميجا = 70 ريالاً شهرياً | 10 ميجا = 100 | 15 ميجا = 150
--
-- ماذا يفعل:
-- 1) عمود clients.speed_mbps (قيمة فارغة = غير مضبوطة؛ لا تُخترع قيم
--    للعملاء الحاليين — يضبطها يوسف يدوياً من تطبيق الإدارة).
-- 2) client_login وadmin_list_clients يرجعان speed_mbps.
-- 3) admin_upsert_client يقبل p_speed_mbps (اختياري، افتراضي null =
--    دون تغيير عند التعديل / غير مضبوطة عند الإضافة).
-- 4) جدول upgrade_requests + دوال: العميل يطلب رفعاً لباقة أعلى،
--    والإدارة تقبل/ترفض مع سبب إلزامي؛ القبول يحدّث سرعة العميل
--    ومبلغه الشهري تلقائياً لأسعار الباقة.

-- ============ 1) عمود السرعة ============
alter table public.clients
  add column if not exists speed_mbps numeric;

-- ============ 2) client_login مع speed_mbps ============
drop function if exists public.client_login(text, text);

create function public.client_login(p_mobile text, p_password text)
returns table (
  id uuid,
  name text,
  mobile text,
  area text,
  amount numeric,
  due_date date,
  status text,
  created_at timestamptz,
  speed_mbps numeric
)
language sql
stable
security definer
set search_path = public, extensions
as $$
  select c.id, c.name, c.mobile, c.area, c.amount, c.due_date, c.status,
         c.created_at, c.speed_mbps
  from public.client_check(p_mobile, p_password) c;
$$;

revoke all on function public.client_login(text, text) from public;
grant execute on function public.client_login(text, text) to anon, authenticated;

-- ============ 3) admin_list_clients مع speed_mbps ============
drop function if exists public.admin_list_clients(text, text);

create function public.admin_list_clients(p_user text, p_password text)
returns table (
  id uuid, name text, mobile text, area text, amount numeric,
  due_date date, status text, created_at timestamptz, speed_mbps numeric
)
language sql stable security definer set search_path = public, extensions
as $$
  select c.id, c.name, c.mobile, c.area, c.amount, c.due_date, c.status,
         c.created_at, c.speed_mbps
  from public.clients c
  where public.admin_has(p_user, p_password, 'view_clients')
  order by c.created_at asc;
$$;

revoke all on function public.admin_list_clients(text, text) from public;
grant execute on function public.admin_list_clients(text, text) to anon, authenticated;

-- ============ 4) admin_upsert_client مع p_speed_mbps ============
-- حذف التوقيع القديم أولاً حتى لا تتعدد النسخ وتلتبس على PostgREST.
drop function if exists public.admin_upsert_client(
  text, text, uuid, text, text, text, numeric, date, text, text
);

create or replace function public.admin_upsert_client(
  p_user text, p_password text, p_id uuid, p_name text, p_mobile text,
  p_area text, p_amount numeric, p_due_date date, p_client_password text,
  p_status text, p_speed_mbps numeric default null
)
returns uuid
language plpgsql security definer set search_path = public, extensions
as $$
declare v_id uuid;
begin
  if not public.admin_has(p_user, p_password, 'manage_clients') then return null; end if;
  if p_id is null then
    if p_client_password is null or length(p_client_password) < 4 then return null; end if;
    insert into public.clients (name, mobile, password_hash, area, amount, due_date, status, speed_mbps)
    values (p_name, trim(p_mobile), crypt(p_client_password, gen_salt('bf')),
            nullif(trim(coalesce(p_area,'')), ''), p_amount, p_due_date,
            coalesce(nullif(trim(coalesce(p_status,'')), ''), 'نشط'),
            case when p_speed_mbps is not null and p_speed_mbps > 0 then p_speed_mbps end)
    returning id into v_id;
  else
    update public.clients set
      name = p_name,
      mobile = trim(p_mobile),
      area = nullif(trim(coalesce(p_area,'')), ''),
      amount = p_amount,
      due_date = p_due_date,
      status = coalesce(nullif(trim(coalesce(p_status,'')), ''), status),
      -- p_speed_mbps: قيمة موجبة = ضبط السرعة، 0 = مسحها (غير مضبوطة)،
      -- null = إبقاء الحالية دون تغيير.
      speed_mbps = case
                     when p_speed_mbps is null then speed_mbps
                     when p_speed_mbps > 0 then p_speed_mbps
                     else null
                   end,
      password_hash = case when p_client_password is not null and length(p_client_password) >= 4
                           then crypt(p_client_password, gen_salt('bf')) else password_hash end
    where id = p_id
    returning id into v_id;
  end if;
  return v_id;
end;
$$;

revoke all on function public.admin_upsert_client(
  text, text, uuid, text, text, text, numeric, date, text, text, numeric
) from public;
grant execute on function public.admin_upsert_client(
  text, text, uuid, text, text, text, numeric, date, text, text, numeric
) to anon, authenticated;

-- ============ 5) جدول طلبات رفع السرعة ============
create table if not exists public.upgrade_requests (
  id uuid primary key default gen_random_uuid(),
  client_id uuid references public.clients(id) on delete set null,
  from_speed numeric,
  to_speed numeric not null,
  from_amount numeric,
  to_amount numeric not null,
  price_diff numeric not null default 0,
  status text not null default 'جديد'
    check (status in ('جديد', 'مقبول', 'مرفوض')),
  decision_reason text,
  decided_by text,
  created_at timestamptz not null default now(),
  decided_at timestamptz
);

alter table public.upgrade_requests enable row level security;
revoke all on table public.upgrade_requests from anon, authenticated;

create index if not exists upgrade_requests_client_idx
  on public.upgrade_requests (client_id, created_at desc);
create index if not exists upgrade_requests_status_idx
  on public.upgrade_requests (status, created_at desc);

-- ============ 6) دوال العميل ============
-- طلب رفع لباقة أعلى (٧/١٠/١٥ فقط). يمنع طلباً جديداً أثناء وجود
-- طلب «جديد» معلّق. يرجع معرّف الطلب أو null عند الرفض.
create or replace function public.client_request_upgrade(
  p_mobile text, p_password text, p_to_speed numeric
)
returns uuid
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_client public.clients;
  v_to_amount numeric;
  v_id uuid;
begin
  select c.* into v_client from public.client_check(p_mobile, p_password) c limit 1;
  if v_client.id is null then return null; end if;

  v_to_amount := case p_to_speed
                   when 7 then 70
                   when 10 then 100
                   when 15 then 150
                 end;
  if v_to_amount is null then return null; end if;

  -- الرفع فقط: الهدف أعلى من السرعة الحالية إن كانت مضبوطة.
  if v_client.speed_mbps is not null and p_to_speed <= v_client.speed_mbps then
    return null;
  end if;

  if exists (
    select 1 from public.upgrade_requests
    where client_id = v_client.id and status = 'جديد'
  ) then
    return null;
  end if;

  insert into public.upgrade_requests
    (client_id, from_speed, to_speed, from_amount, to_amount, price_diff)
  values (
    v_client.id, v_client.speed_mbps, p_to_speed,
    v_client.amount, v_to_amount,
    v_to_amount - coalesce(v_client.amount, 0)
  )
  returning id into v_id;
  return v_id;
end;
$$;

revoke all on function public.client_request_upgrade(text, text, numeric) from public;
grant execute on function public.client_request_upgrade(text, text, numeric) to anon, authenticated;

-- سجل طلبات العميل نفسه مع الحالة وسبب القرار.
create or replace function public.client_my_upgrades(p_mobile text, p_password text)
returns table (
  id uuid, from_speed numeric, to_speed numeric, from_amount numeric,
  to_amount numeric, price_diff numeric, status text,
  decision_reason text, created_at timestamptz, decided_at timestamptz
)
language sql stable security definer set search_path = public, extensions
as $$
  select u.id, u.from_speed, u.to_speed, u.from_amount, u.to_amount,
         u.price_diff, u.status, u.decision_reason, u.created_at, u.decided_at
  from public.upgrade_requests u
  join public.client_check(p_mobile, p_password) c on c.id = u.client_id
  order by u.created_at desc;
$$;

revoke all on function public.client_my_upgrades(text, text) from public;
grant execute on function public.client_my_upgrades(text, text) to anon, authenticated;

-- ============ 7) دوال الإدارة (صلاحية requests) ============
create or replace function public.admin_list_upgrades(p_user text, p_password text)
returns table (
  id uuid, client_id uuid, client_name text, mobile text, area text,
  from_speed numeric, to_speed numeric, from_amount numeric,
  to_amount numeric, price_diff numeric, status text,
  decision_reason text, decided_by text,
  created_at timestamptz, decided_at timestamptz
)
language sql stable security definer set search_path = public, extensions
as $$
  select u.id, u.client_id, c.name, c.mobile, c.area,
         u.from_speed, u.to_speed, u.from_amount, u.to_amount,
         u.price_diff, u.status, u.decision_reason, u.decided_by,
         u.created_at, u.decided_at
  from public.upgrade_requests u
  left join public.clients c on c.id = u.client_id
  where public.admin_has(p_user, p_password, 'requests')
  order by (u.status = 'جديد') desc, u.created_at desc;
$$;

revoke all on function public.admin_list_upgrades(text, text) from public;
grant execute on function public.admin_list_upgrades(text, text) to anon, authenticated;

-- قرار الإدارة: السبب إلزامي قبولاً ورفضاً. القبول يحدّث سرعة العميل
-- ومبلغه الشهري فوراً لأسعار الباقة المطلوبة.
create or replace function public.admin_decide_upgrade(
  p_user text, p_password text, p_request_id uuid,
  p_accept boolean, p_reason text
)
returns boolean
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_req public.upgrade_requests;
  v_admin text;
begin
  if not public.admin_has(p_user, p_password, 'requests') then return false; end if;
  if p_reason is null or length(trim(p_reason)) = 0 then return false; end if;

  select * into v_req from public.upgrade_requests where id = p_request_id;
  if v_req.id is null or v_req.status <> 'جديد' then return false; end if;

  select a.username into v_admin from public.admin_auth(p_user, p_password) a limit 1;

  if p_accept then
    if v_req.client_id is not null then
      update public.clients
         set speed_mbps = v_req.to_speed,
             amount = v_req.to_amount
       where id = v_req.client_id;
    end if;
    update public.upgrade_requests
       set status = 'مقبول',
           decision_reason = trim(p_reason),
           decided_by = v_admin,
           decided_at = now()
     where id = p_request_id;
  else
    update public.upgrade_requests
       set status = 'مرفوض',
           decision_reason = trim(p_reason),
           decided_by = v_admin,
           decided_at = now()
     where id = p_request_id;
  end if;
  return true;
end;
$$;

revoke all on function public.admin_decide_upgrade(text, text, uuid, boolean, text) from public;
grant execute on function public.admin_decide_upgrade(text, text, uuid, boolean, text) to anon, authenticated;
