-- ============================================================
-- МИНИ ДРАМ — S2.5 схем (Supabase): кино бүр нэг үнэтэй загвар
-- khiye-ийн project дээр зэрэгцэн ажиллана: бүх хүснэгт md_ угтвартай.
-- Coin систем хасагдсан: кино бүр өөрийн үнэтэй, эхний минутууд үнэгүй,
-- худалдан авалт = нэг удаагийн шилжүүлэг + админы баталгаажуулалт.
-- Суулгах: Management API-ийн database/query эсвэл Dashboard SQL Editor.
-- Дахин ажиллуулахад аюулгүй (idempotent).
-- ============================================================

-- 1) Хэрэглэгчийн профайл (утас = данс)
create table if not exists public.md_profiles (
  id uuid primary key references auth.users (id) on delete cascade,
  phone text unique not null,
  is_admin boolean not null default false,
  created_at timestamptz not null default now()
);

-- Эзний утасны дугаараар бүртгүүлсэн хэрэглэгч автоматаар админ болно
create or replace function public.md_owner_is_admin()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  if new.phone = '91300737' then
    new.is_admin := true;
  end if;
  return new;
end;
$$;

drop trigger if exists md_owner_admin on public.md_profiles;
create trigger md_owner_admin
  before insert on public.md_profiles
  for each row execute function public.md_owner_is_admin();

-- 2) Кинонуудын үнэ (сервер талын үнэн — client үнэ илгээдэггүй)
--    price = 0 бол бүх анги үнэгүй; free_minutes = эхний хэдэн минут үнэгүй
-- Киноны бүх засварлах мэдээлэл ЭНД байна (админ хуудаснаас удирдана).
-- catalog.json нь зөвхөн ангиудын файлын жагсаалтыг агуулна.
create table if not exists public.md_series (
  id text primary key,
  price integer not null default 3500,
  free_minutes numeric not null default 20
);

alter table public.md_series add column if not exists price integer not null default 3500;
alter table public.md_series add column if not exists free_minutes numeric not null default 20;
alter table public.md_series add column if not exists title text not null default '';
alter table public.md_series add column if not exists tagline text not null default '';
alter table public.md_series add column if not exists genre text not null default '';
alter table public.md_series add column if not exists sort_order integer not null default 0;
alter table public.md_series add column if not exists hidden boolean not null default false;
-- Ангиудын урт (секунд) ба түүнээс тооцсон үнэгүй ангийн тоо.
-- Бичлэг дамжуулагч (Cloudflare Function) энэ тоог хараад эрхийг шийддэг тул
-- үнэгүй хязгаарыг клиент талаас хуурах боломжгүй.
alter table public.md_series add column if not exists ep_durations numeric[] not null default '{}';
alter table public.md_series add column if not exists free_eps integer not null default 0;

-- Эхний free_minutes минутад ЭХЭЛДЭГ ангиудыг үнэгүй гэж тооцно
create or replace function public.md_free_eps_from(p_durations numeric[], p_free_min numeric)
returns integer
language plpgsql
immutable
as $$
declare
  v_limit numeric := coalesce(p_free_min, 0) * 60;
  v_acc numeric := 0;
  v_cnt integer := 0;
  d numeric;
begin
  if p_durations is null then return 0; end if;
  foreach d in array p_durations loop
    exit when v_acc >= v_limit;
    v_cnt := v_cnt + 1;
    v_acc := v_acc + coalesce(d, 0);
  end loop;
  return v_cnt;
end;
$$;

create or replace function public.md_series_sync_free_eps()
returns trigger
language plpgsql
as $$
begin
  new.free_eps := public.md_free_eps_from(new.ep_durations, new.free_minutes);
  return new;
end;
$$;

drop trigger if exists md_series_free_eps on public.md_series;
create trigger md_series_free_eps
  before insert or update on public.md_series
  for each row execute function public.md_series_sync_free_eps();
alter table public.md_series drop column if exists free_count;
alter table public.md_series drop column if exists unlock_cost;
alter table public.md_series drop column if exists bundle_cost;

-- Кинонуудыг ЭНД БҮРТГЭХГҮЙ. Тэднийг «Сайт шинэчлэх» товчлуул catalog.json-оос
-- уншиж бүртгэдэг. Энд жагсаавал устгасан кино схем ажиллах бүрд амилдаг.

-- 3) Сайтын тохиргоо (данс г.м) — админ хуудаснаас удирдана, ганц мөр
create table if not exists public.md_settings (
  id integer primary key default 1 check (id = 1),
  bank_name text not null default '',
  account_number text not null default '',
  iban text not null default '',
  account_name text not null default '',
  contact text not null default ''
);

alter table public.md_settings add column if not exists iban text not null default '';

insert into public.md_settings (id, bank_name, account_number, account_name, contact)
values (1, 'Хаан банк', '', '', '')
on conflict (id) do nothing;

-- 4) Худалдан авалтууд (хүсэлт → админ баталгаажуулбал кино бүрмөсөн нээгдэнэ)
create table if not exists public.md_purchases (
  id bigint generated always as identity primary key,
  user_id uuid not null references public.md_profiles (id) on delete cascade,
  series_id text not null,
  price integer not null,
  status text not null default 'pending'
    check (status in ('pending', 'confirmed', 'rejected')),
  created_at timestamptz not null default now(),
  decided_at timestamptz
);

-- ============================================================
-- САРЫН ЭРХ (VIP) — нэг удаагийн худалдаатай ижил механизмаар ажиллана:
-- захиалга -> өвөрмөц дүн -> банкны мэдэгдэл -> автоматаар идэвхжинэ.
-- ============================================================
alter table public.md_profiles add column if not exists vip_until timestamptz;

create table if not exists public.md_plans (
  code text primary key,
  label text not null,
  days integer not null,
  price integer not null,
  sort_order integer not null default 0,
  active boolean not null default true
);

insert into public.md_plans (code, label, days, price, sort_order) values
  ('m1', '1 сарын эрх', 30, 8800, 1),
  ('m3', '3 сарын эрх', 90, 15500, 2)
on conflict (code) do update
  set label = excluded.label, days = excluded.days, price = excluded.price;

alter table public.md_plans enable row level security;
drop policy if exists md_plans_select on public.md_plans;
create policy md_plans_select on public.md_plans for select using (true);

-- Захиалга нь кино эсвэл сарын эрх аль нь ч байж болно
alter table public.md_purchases add column if not exists kind text not null default 'movie';
alter table public.md_purchases add column if not exists plan_code text;
alter table public.md_purchases add column if not exists plan_days integer;
alter table public.md_purchases alter column series_id drop not null;

-- Захиалга бүр ӨВӨРМӨЦ дүнтэй: банкнаас ирсэн мэдэгдлийг гүйлгээний утгагүйгээр
-- таних боломж олгоно (хэрэглэгчид утгаа буруу бичдэг/мартдаг).
alter table public.md_purchases add column if not exists amount integer;
update public.md_purchases set amount = price where amount is null;
create index if not exists md_purchases_amount_pending
  on public.md_purchases (amount) where status = 'pending';

-- Банкнаас ирсэн мэдэгдлийн бүртгэл (танигдсан ч, танигдаагүй ч бүгд энд)
create table if not exists public.md_bank_msgs (
  id bigint generated always as identity primary key,
  raw text not null,
  amount numeric,
  purchase_id bigint references public.md_purchases (id) on delete set null,
  matched boolean not null default false,
  created_at timestamptz not null default now()
);
alter table public.md_bank_msgs enable row level security;
drop policy if exists md_bank_msgs_select on public.md_bank_msgs;
create policy md_bank_msgs_select on public.md_bank_msgs
  for select using (public.md_is_admin());

-- Нууц тохиргоо. RLS асаалттай ба ямар ч policy байхгүй тул API-гаар ХЭН Ч уншиж
-- чадахгүй; зөвхөн security definer функцууд дотроос хандана.
create table if not exists public.md_config (
  id integer primary key default 1 check (id = 1),
  bank_secret text not null default ''
);
alter table public.md_config enable row level security;
insert into public.md_config (id) values (1) on conflict (id) do nothing;

-- ============================================================
-- Борлуулалтын юүлүүрийн хэмжилт
-- «Хэдэн хүн орсон» биш, «хаана унтарч байна» гэдгийг мэдэхийн тулд.
-- Хувийн мэдээлэл хадгалдаггүй — зөвхөн санамсаргүй session дугаар.
-- ============================================================
create table if not exists public.md_events (
  id bigint generated always as identity primary key,
  sid text not null,
  event text not null,
  series_id text,
  ep integer,
  created_at timestamptz not null default now()
);
create index if not exists md_events_time on public.md_events (created_at desc);
alter table public.md_events enable row level security;

drop policy if exists md_events_insert on public.md_events;
create policy md_events_insert on public.md_events
  for insert to anon, authenticated
  with check (
    event in ('open_series', 'watch_start', 'paywall_hit', 'buy_click', 'order_created', 'share', 'install')
    and length(sid) between 8 and 40
    and (series_id is null or length(series_id) <= 40)
  );

drop policy if exists md_events_select on public.md_events;
create policy md_events_select on public.md_events
  for select using (public.md_is_admin());

-- АДМИН: юүлүүрийн хураангуй (сүүлийн N хоног)
create or replace function public.md_funnel(p_days integer default 7)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v jsonb;
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  select jsonb_object_agg(event, c) into v
  from (
    select event, count(distinct sid) as c
      from md_events
     where created_at > now() - (p_days || ' days')::interval
     group by event
  ) t;
  return coalesce(v, '{}'::jsonb);
end;
$$;

grant execute on function public.md_funnel(integer) to authenticated;

-- ============================================================
-- НЭВТРЭХ ЛИНК — бүртгүүлж чаддаггүй хэрэглэгчдэд зориулав.
-- Эзэн линк үүсгэж чатаар илгээнэ; хэрэглэгч дарахад бүртгэлгүйгээр
-- кино нээгдэнэ. Линк нь тодорхой тооны төхөөрөмжид л ажиллана тул
-- олноор тарааж болохгүй.
-- ============================================================
alter table public.md_profiles alter column phone drop not null;

create table if not exists public.md_access_links (
  token text primary key,
  series_id text,               -- нэг кино (эсвэл null бол сарын эрх)
  plan_days integer,            -- сарын эрх олгох бол хоногийн тоо
  max_claims integer not null default 1,
  claims integer not null default 0,
  note text not null default '',
  revoked boolean not null default false,
  expires_at timestamptz,
  created_at timestamptz not null default now()
);
alter table public.md_access_links enable row level security;
drop policy if exists md_links_select on public.md_access_links;
create policy md_links_select on public.md_access_links
  for select using (public.md_is_admin());

-- Линкийг ашиглах: нэвтэрсэн (нэргүй ч болно) хэрэглэгчид эрх олгоно
create or replace function public.md_claim_access(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_link md_access_links%rowtype;
begin
  if auth.uid() is null then
    raise exception 'not_signed_in';
  end if;

  select * into v_link from md_access_links where token = p_token for update;
  if v_link.token is null then raise exception 'bad_link'; end if;
  if v_link.revoked then raise exception 'revoked'; end if;
  if v_link.expires_at is not null and v_link.expires_at < now() then
    raise exception 'expired';
  end if;

  -- Профайл байхгүй бол үүсгэнэ (утасны дугааргүй байж болно)
  insert into md_profiles (id) values (auth.uid()) on conflict (id) do nothing;

  -- Аль хэдийн энэ эрхтэй бол дахин тоолохгүй (нэг хүн дахин нээхэд)
  if v_link.series_id is not null
     and exists (select 1 from md_purchases
                 where user_id = auth.uid() and series_id = v_link.series_id
                   and status = 'confirmed') then
    return jsonb_build_object('ok', true, 'series_id', v_link.series_id, 'repeat', true);
  end if;

  if v_link.claims >= v_link.max_claims then
    raise exception 'used_up';
  end if;

  if v_link.series_id is not null then
    insert into md_purchases (user_id, series_id, price, amount, status, decided_at)
    values (auth.uid(), v_link.series_id, 0, 0, 'confirmed', now())
    on conflict do nothing;
  end if;

  if v_link.plan_days is not null then
    update md_profiles
       set vip_until = greatest(coalesce(vip_until, now()), now())
                       + (v_link.plan_days || ' days')::interval
     where id = auth.uid();
  end if;

  update md_access_links set claims = claims + 1 where token = p_token;

  return jsonb_build_object('ok', true, 'series_id', v_link.series_id,
                            'plan_days', v_link.plan_days);
end;
$$;

grant execute on function public.md_claim_access(text) to authenticated, anon;

-- АДМИН: линк үүсгэх
create or replace function public.md_create_links(
  p_series text,
  p_count integer default 1,
  p_max_claims integer default 1,
  p_note text default ''
)
returns setof text
language plpgsql
security definer
set search_path = public
as $$
declare
  i integer;
  v_token text;
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  if p_count < 1 or p_count > 50 then
    raise exception 'bad_count';
  end if;
  for i in 1..p_count loop
    -- pgcrypto өөр схемд байдаг тул суурь функцээр богино санамсаргүй токен үүсгэнэ
    v_token := substr(md5(random()::text || clock_timestamp()::text || i::text), 1, 10);
    insert into md_access_links (token, series_id, max_claims, note)
    values (v_token, p_series, greatest(1, p_max_claims), p_note);
    return next v_token;
  end loop;
end;
$$;

grant execute on function public.md_create_links(text, integer, integer, text) to authenticated;

-- АДМИН: линкийг хүчингүй болгох
create or replace function public.md_revoke_link(p_token text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  update md_access_links set revoked = true where token = p_token;
end;
$$;

grant execute on function public.md_revoke_link(text) to authenticated;

-- Нэг хэрэглэгч нэг киног давхардуулж хүсэх/авахгүй
create unique index if not exists md_purchases_one_pending
  on public.md_purchases (user_id, series_id) where status = 'pending';
create unique index if not exists md_purchases_one_confirmed
  on public.md_purchases (user_id, series_id) where status = 'confirmed';

-- ============================================================
-- RLS
-- ============================================================
alter table public.md_profiles enable row level security;
alter table public.md_series enable row level security;
alter table public.md_purchases enable row level security;
alter table public.md_settings enable row level security;

create or replace function public.md_is_admin()
returns boolean
language sql
security definer
set search_path = public
stable
as $$
  select coalesce(
    (select is_admin from md_profiles where id = auth.uid()),
    false
  );
$$;

drop policy if exists md_profiles_select on public.md_profiles;
create policy md_profiles_select on public.md_profiles
  for select using (id = auth.uid() or public.md_is_admin());

drop policy if exists md_profiles_insert on public.md_profiles;
create policy md_profiles_insert on public.md_profiles
  for insert with check (id = auth.uid());

drop policy if exists md_series_select on public.md_series;
create policy md_series_select on public.md_series
  for select using (true);

drop policy if exists md_purchases_select on public.md_purchases;
create policy md_purchases_select on public.md_purchases
  for select using (user_id = auth.uid() or public.md_is_admin());

drop policy if exists md_settings_select on public.md_settings;
create policy md_settings_select on public.md_settings
  for select using (true);

-- ============================================================
-- Функцууд (бүх мөнгөн гүйлгээ зөвхөн эндээс — атомар, сервер талын үнээр)
-- ============================================================

-- Худалдан авах хүсэлт үүсгэх
create or replace function public.md_request_purchase(p_series text)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_price integer;
  v_id bigint;
begin
  if auth.uid() is null then
    raise exception 'not_signed_in';
  end if;

  select price into v_price from md_series where id = p_series;
  if v_price is null then
    raise exception 'unknown_series';
  end if;
  if v_price <= 0 then
    raise exception 'free_series';
  end if;

  if exists (select 1 from md_purchases
             where user_id = auth.uid() and series_id = p_series and status = 'confirmed') then
    raise exception 'already_owned';
  end if;
  if exists (select 1 from md_purchases
             where user_id = auth.uid() and series_id = p_series and status = 'pending') then
    raise exception 'already_pending';
  end if;
  -- Спам хамгаалалт
  if (select count(*) from md_purchases where user_id = auth.uid() and status = 'pending') >= 10 then
    raise exception 'too_many_pending';
  end if;

  -- Өвөрмөц дүн онооно: зарласан үнээс 1..N төгрөг ХАСНА (нэмэхгүй — хэрэглэгч
  -- зарласнаас илүү төлөх ёсгүй). Хүлээгдэж буй бусад захиалгатай давхцахгүй.
  declare
    v_max_off integer := least(99, greatest(1, floor(v_price * 0.03)::integer));
    v_amount integer := null;
    v_off integer;
  begin
    for v_off in
      select g from generate_series(1, v_max_off) g order by random()
    loop
      if not exists (
        select 1 from md_purchases
        where amount = v_price - v_off
          and status = 'pending'
          and created_at > now() - interval '48 hours'
      ) then
        v_amount := v_price - v_off;
        exit;
      end if;
    end loop;
    if v_amount is null then v_amount := v_price; end if;

    insert into md_purchases (user_id, series_id, price, amount)
    values (auth.uid(), p_series, v_price, v_amount)
    returning id into v_id;
  end;

  return v_id;
end;
$$;

-- Сарын эрх захиалах (кино захиалахтай ижил өвөрмөц дүнгийн логик)
create or replace function public.md_request_subscription(p_plan text)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_price integer;
  v_days integer;
  v_id bigint;
  v_max_off integer;
  v_amount integer := null;
  v_off integer;
begin
  if auth.uid() is null then
    raise exception 'not_signed_in';
  end if;

  select price, days into v_price, v_days
    from md_plans where code = p_plan and active;
  if v_price is null then
    raise exception 'unknown_plan';
  end if;

  if exists (select 1 from md_purchases
             where user_id = auth.uid() and kind = 'sub' and status = 'pending') then
    raise exception 'already_pending';
  end if;

  v_max_off := least(99, greatest(1, floor(v_price * 0.03)::integer));
  for v_off in select g from generate_series(1, v_max_off) g order by random() loop
    if not exists (
      select 1 from md_purchases
      where amount = v_price - v_off
        and status = 'pending'
        and created_at > now() - interval '48 hours'
    ) then
      v_amount := v_price - v_off;
      exit;
    end if;
  end loop;
  if v_amount is null then v_amount := v_price; end if;

  insert into md_purchases (user_id, series_id, price, amount, kind, plan_code, plan_days)
  values (auth.uid(), null, v_price, v_amount, 'sub', p_plan, v_days)
  returning id into v_id;

  return v_id;
end;
$$;

grant execute on function public.md_request_subscription(text) to authenticated;

-- АДМИН: сарын эрхийг гараар нэмж өгөх
create or replace function public.md_admin_grant_vip(p_phone text, p_days integer)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid;
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  select id into v_user from md_profiles where phone = p_phone;
  if v_user is null then
    raise exception 'phone_not_found';
  end if;
  update md_profiles
     set vip_until = greatest(coalesce(vip_until, now()), now()) + (p_days || ' days')::interval
   where id = v_user;
end;
$$;

grant execute on function public.md_admin_grant_vip(text, integer) to authenticated;

-- ============================================================
-- Банкны мэдэгдлээр АВТОМАТ баталгаажуулах
-- Ямар ч суваг (Legion-ий и-мэйл, Android-ийн SMS, гар) энд залгана.
-- Нууц үгээр хамгаалагдсан тул нээлттэй дуудагдах боловч хуурах боломжгүй.
-- ============================================================
drop function if exists public.md_confirm_by_amount(text, numeric, text);

create or replace function public.md_confirm_by_amount(
  p_secret text,
  p_amount numeric,
  p_raw text,
  p_utga text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ok boolean;
  v_id bigint;
  v_series text;
  v_phone text;
  v_how text;
begin
  select bank_secret = p_secret and length(bank_secret) > 10
    into v_ok from md_config where id = 1;
  if not coalesce(v_ok, false) then
    raise exception 'bad_secret';
  end if;

  -- 1) ҮНДСЭН ЗАМ: яг тэр өвөрмөц дүнтэй хүлээгдэж буй захиалга
  select p.id, p.series_id, u.phone
    into v_id, v_series, v_phone
    from md_purchases p
    join md_profiles u on u.id = p.user_id
   where p.amount = p_amount
     and p.status = 'pending'
     and p.created_at > now() - interval '48 hours'
   order by p.created_at
   limit 1;
  if v_id is not null then v_how := 'amount'; end if;

  -- 2) НӨӨЦ ЗАМ: гүйлгээний утганд хэрэглэгчийн утасны дугаар байвал.
  --    Дүн нь киноны үнийг хангасан байх ёстой (дутуу төлбөрөөр нээхгүй).
  if v_id is null and coalesce(p_utga, '') <> '' then
    select p.id, p.series_id, u.phone
      into v_id, v_series, v_phone
      from md_purchases p
      join md_profiles u on u.id = p.user_id
     where p.status = 'pending'
       and p.created_at > now() - interval '48 hours'
       and length(u.phone) = 8
       and regexp_replace(p_utga, '\D', '', 'g') like '%' || u.phone || '%'
       and p_amount >= p.amount
     order by p.created_at
     limit 1;
    if v_id is not null then v_how := 'utga'; end if;
  end if;

  if v_id is null then
    insert into md_bank_msgs (raw, amount, matched) values (p_raw, p_amount, false);
    return jsonb_build_object('matched', false);
  end if;

  update md_purchases set status = 'confirmed', decided_at = now() where id = v_id;

  -- Сарын эрх бол хугацааг нь сунгана (идэвхтэй байвал үргэлжлүүлж нэмнэ)
  update md_profiles p
     set vip_until = greatest(coalesce(p.vip_until, now()), now())
                     + (b.plan_days || ' days')::interval
    from md_purchases b
   where b.id = v_id and b.kind = 'sub' and b.plan_days is not null and p.id = b.user_id;

  insert into md_bank_msgs (raw, amount, purchase_id, matched)
  values (p_raw, p_amount, v_id, true);

  return jsonb_build_object(
    'matched', true, 'how', v_how,
    'purchase_id', v_id, 'series_id', v_series, 'phone', v_phone
  );
end;
$$;

grant execute on function public.md_confirm_by_amount(text, numeric, text, text) to anon, authenticated;

-- АДМИН: хүсэлтийг баталгаажуулах (кино тухайн хэрэглэгчид бүрмөсөн нээгдэнэ)
create or replace function public.md_confirm_purchase(p_id bigint)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  update md_purchases
     set status = 'confirmed', decided_at = now()
   where id = p_id and status = 'pending';
  if not found then
    raise exception 'not_pending';
  end if;
end;
$$;

-- АДМИН: хүсэлтийг татгалзах
create or replace function public.md_reject_purchase(p_id bigint)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  update md_purchases
     set status = 'rejected', decided_at = now()
   where id = p_id and status = 'pending';
  if not found then
    raise exception 'not_pending';
  end if;
end;
$$;

-- АДМИН: утсаар нь киног гараар нээж өгөх (бэлнээр авсан, урамшуулал г.м)
create or replace function public.md_admin_grant(p_phone text, p_series text)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid;
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  select id into v_user from md_profiles where phone = p_phone;
  if v_user is null then
    raise exception 'phone_not_found';
  end if;
  if not exists (select 1 from md_series where id = p_series) then
    raise exception 'unknown_series';
  end if;

  -- Хүлээгдэж буй хүсэлт байвал түүнийг нь баталгаажуулна, үгүй бол шууд нээнэ
  update md_purchases
     set status = 'confirmed', decided_at = now()
   where user_id = v_user and series_id = p_series and status = 'pending';
  if not found then
    insert into md_purchases (user_id, series_id, price, status, decided_at)
    values (v_user, p_series, 0, 'confirmed', now())
    on conflict do nothing;
  end if;
end;
$$;

-- АДМИН: сайтын тохиргоог (данс) шинэчлэх
drop function if exists public.md_update_settings(text, text, text, text);

create or replace function public.md_update_settings(
  p_bank_name text,
  p_account_number text,
  p_iban text,
  p_account_name text,
  p_contact text
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  update md_settings
     set bank_name = p_bank_name,
         account_number = p_account_number,
         iban = p_iban,
         account_name = p_account_name,
         contact = p_contact
   where id = 1;
end;
$$;

-- АДМИН: киноны мэдээллийг засах (нэр, ангилал, үнэ, эрэмбэ, нуух)
create or replace function public.md_update_series(
  p_id text,
  p_title text,
  p_tagline text,
  p_genre text,
  p_price integer,
  p_free_minutes numeric,
  p_sort_order integer,
  p_hidden boolean
)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  if p_price < 0 then
    raise exception 'bad_price';
  end if;
  update md_series
     set title = p_title,
         tagline = p_tagline,
         genre = p_genre,
         price = p_price,
         free_minutes = greatest(0, p_free_minutes),
         sort_order = p_sort_order,
         hidden = p_hidden
   where id = p_id;
  if not found then
    raise exception 'unknown_series';
  end if;
end;
$$;

-- Админ хуудасны жагсаалт: хүсэлт + утасны дугаар
create or replace view public.md_purchases_admin as
  select t.id, t.series_id, t.price, t.status, t.created_at, t.decided_at, p.phone
    from public.md_purchases t
    join public.md_profiles p on p.id = t.user_id;

alter view public.md_purchases_admin set (security_invoker = true);

grant execute on function
  public.md_is_admin(),
  public.md_request_purchase(text),
  public.md_confirm_purchase(bigint),
  public.md_reject_purchase(bigint),
  public.md_admin_grant(text, text),
  public.md_update_settings(text, text, text, text, text),
  public.md_update_series(text, text, text, text, integer, numeric, integer, boolean)
to authenticated;

-- ============================================================
-- Coin эриний үлдэгдлийг цэвэрлэх (S2 → S2.5 шилжилт)
-- ============================================================
drop view if exists public.md_topups_admin;
drop function if exists public.md_unlock_episode(text, integer);
drop function if exists public.md_unlock_bundle(text, integer[]);
drop function if exists public.md_request_topup(integer);
drop function if exists public.md_confirm_topup(bigint);
drop function if exists public.md_reject_topup(bigint);
drop function if exists public.md_admin_credit(text, integer);
drop table if exists public.md_topups;
drop table if exists public.md_packs;
drop table if exists public.md_unlocks;
alter table public.md_profiles drop column if exists coins;

-- ============================================================
-- Постерын зураг (2026-08-05) — эзэн админ хуудаснаас сольдог
-- ============================================================
-- Постер нь өмнө нь сайттай хамт (public/posters/) гардаг байсан тул солихын
-- тулд компьютер дээрээс дахин «Сайт шинэчлэх» ажиллуулах шаардлагатай байв.
-- Одоо зураг R2 санд ордог ба хаяг нь энд хадгалагдана — утаснаасаа шууд солино.
alter table public.md_series add column if not exists poster_url text;

create or replace function public.md_set_poster(p_id text, p_url text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  if p_url is not null and p_url !~ '^/p/[A-Za-z0-9._-]+$' then
    raise exception 'bad_url';
  end if;
  update md_series set poster_url = p_url where id = p_id;
  if not found then
    raise exception 'unknown_series';
  end if;
end;
$$;

revoke all on function public.md_set_poster(text, text) from public, anon;
grant execute on function public.md_set_poster(text, text) to authenticated;

-- ============================================================
-- ЗАСВАР 2026-08-09: гараар баталгаажуулахад САРЫН ЭРХ олгогддоггүй байсан
-- ============================================================
-- Эрх олгох код зөвхөн банкны мессежээр автомат баталгаажуулах замд байсан.
-- Эзэн админ хуудаснаас гараар «Баталгаажуулах» дарахад төлбөр нь бүртгэгдэх ч
-- vip_until талбар хоосон хэвээр үлдэж, төлсөн хүн юу ч үзэж чаддаггүй байв
-- (7 захиалга, 67,889₮ ийнхүү хүчингүй болсон).
create or replace function public.md_confirm_purchase(p_id bigint)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  update md_purchases
     set status = 'confirmed', decided_at = now()
   where id = p_id and status = 'pending';
  if not found then
    raise exception 'not_pending';
  end if;

  -- Сарын эрх бол хугацааг нь сунгана (автомат замтай яг ижил логик).
  -- Идэвхтэй эрх байвал үргэлжлүүлж нэмнэ, дууссан бол өнөөдрөөс эхэлнэ.
  update md_profiles p
     set vip_until = greatest(coalesce(p.vip_until, now()), now())
                     + (b.plan_days || ' days')::interval
    from md_purchases b
   where b.id = p_id and b.kind = 'sub' and b.plan_days is not null and p.id = b.user_id;
end;
$$;

-- ============================================================
-- ЗАСВАР 2026-08-09: хүчингүй болгосон линкийг сэргээх / төхөөрөмж нэмэх
-- ============================================================
-- Админ дээр «Хуулах» ба «Хаах» товч яг ижил харагддаг байсан тул эзэн санамсаргүй
-- дарж 9 линкийн 6-г нь үхүүлсэн бөгөөд буцаах арга байгаагүй. Одоо буцаана.
create or replace function public.md_restore_link(p_token text, p_add_claims integer default 0)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  if p_add_claims < 0 or p_add_claims > 50 then
    raise exception 'bad_claims';
  end if;
  update md_access_links
     set revoked = false,
         max_claims = max_claims + p_add_claims
   where token = p_token;
  if not found then
    raise exception 'bad_link';
  end if;
end;
$$;

revoke all on function public.md_restore_link(text, integer) from public, anon;
grant execute on function public.md_restore_link(text, integer) to authenticated;

-- ============================================================
-- Автомат баталгаажуулалтын эрүүл мэндийн самбар (2026-08-09)
-- ============================================================
-- Банкны мессеж дамжуулагч ажиллаж байгаа эсэхийг ХАРАХ арга байгаагүй тул
-- ер ажиллаагүй хэвээр 8 хоног өнгөрч, захиалга бүр гараар баталгаажиж,
-- худалдан авагчид дунджаар 3.5 цаг хүлээсэн. Одоо админ хуудсанд харагдана.
create or replace function public.md_bank_status()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v jsonb;
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  select jsonb_build_object(
    'secret', (select bank_secret from md_config where id = 1),
    'total', (select count(*) from md_bank_msgs),
    'matched', (select count(*) from md_bank_msgs where matched),
    'last_at', (select max(created_at) from md_bank_msgs),
    'recent', coalesce((
      select jsonb_agg(x) from (
        select amount, matched, purchase_id, created_at
          from md_bank_msgs order by id desc limit 5
      ) x), '[]'::jsonb),
    'avg_minutes', (
      select round(avg(extract(epoch from (decided_at - created_at)) / 60))
        from md_purchases
       where status = 'confirmed' and amount > 0
         and created_at > now() - interval '30 days'),
    'pending', (select count(*) from md_purchases where status = 'pending')
  ) into v;
  return v;
end;
$$;

revoke all on function public.md_bank_status() from public, anon;
grant execute on function public.md_bank_status() to authenticated;

-- ============================================================
-- Линк устгах (2026-09-17) — дууссан линкүүд жагсаалтыг дүүргэдэг байсан
-- ============================================================
-- Зөвхөн линкийн мөрийг устгана. Тэр линкээр аль хэдийн олгогдсон эрх
-- (md_purchases) хөндөгдөхгүй — үзэж байгаа хүн үргэлжлүүлэн үзнэ.
create or replace function public.md_delete_link(p_token text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  delete from md_access_links where token = p_token;
  if not found then
    raise exception 'bad_link';
  end if;
end;
$$;

revoke all on function public.md_delete_link(text) from public, anon;
grant execute on function public.md_delete_link(text) to authenticated;

-- ============================================================
-- Нэг бүтэн кино (HLS) — 2026-09-17
-- ============================================================
-- hls = true бол кино ангиудаар биш, нэг тасралтгүй бичлэгээр (HLS хэсгүүд) дамжина.
-- Тэр үед ep_durations = ХЭСГҮҮДИЙН урт, free_eps = үнэгүй ХЭСГИЙН тоо болно —
-- тооцоолол нь яг ижил (md_free_eps_from) тул админ «үнэгүй минут»-ыг өөрчлөхөд
-- танилцуулгын хил автоматаар шилжинэ.
alter table public.md_series add column if not exists hls boolean not null default false;

-- ============================================================
-- Линкийг НЭХЭМЖЛЭХГҮЙГЭЭР урьдчилан харах (2026-09-22)
-- ============================================================
-- Messenger-ээр линк явуулмагц Facebook-ийн аюулгүй байдлын робот (66.220.x,
-- 31.13.x, 173.252.x — Chrome 74) хуудсыг JS-тэй нь нээдэг. Хуудас нээгдмэгц
-- эрх нэхэмжилдэг байсан тул робот бүр нэг «төхөөрөмж» зарцуулж, 14 хоногт 15
-- нэхэмжлэлийн 10 нь робот байв. Одоо хуудас зөвхөн энэ функцийг дуудаж киног
-- харуулна; эрх нь хүн «Үзэх» товч дарахад л олгогдоно.
create or replace function public.md_link_preview(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v md_access_links%rowtype;
begin
  select * into v from md_access_links where token = p_token;
  if v.token is null then return jsonb_build_object('ok', false, 'reason', 'bad_link'); end if;
  if v.revoked then return jsonb_build_object('ok', false, 'reason', 'revoked'); end if;
  if v.expires_at is not null and v.expires_at < now() then
    return jsonb_build_object('ok', false, 'reason', 'expired');
  end if;
  return jsonb_build_object(
    'ok', true,
    'series_id', v.series_id,
    'plan_days', v.plan_days,
    'full', v.claims >= v.max_claims
  );
end;
$$;

grant execute on function public.md_link_preview(text) to anon, authenticated;

-- ============================================================
-- ОНЛАЙН ТӨЛБӨР — Byl (QPay) 2026-09-24
-- ============================================================
-- Хэрэглэгч «QPay-ээр төлөх» дарахад /api/pay/byl нь Byl дээр төлбөрийн хуудас
-- (checkout) үүсгээд тэр рүү шилжүүлнэ. Төлбөр ормогц Byl гарын үсэгтэй мэдэгдлийг
-- /api/pay/byl-webhook руу илгээж, md_confirm_by_byl захиалгыг ДУГААРААР нь
-- (өвөрмөц дүнгээр биш) олж баталгаажуулна. Мөнгө Byl-ээр дамжихгүй — QPay шууд
-- эзний данс руу хийнэ.

-- Горим: off = хэнд ч харагдахгүй, admin = зөвхөн админд (туршилт), on = бүгдэд
alter table public.md_settings add column if not exists online_pay text not null default 'off';
do $$ begin
  alter table public.md_settings add constraint md_settings_online_pay_chk
    check (online_pay in ('off', 'admin', 'on'));
exception when duplicate_object then null; end $$;

alter table public.md_purchases add column if not exists pay_checkout_id bigint;
alter table public.md_purchases add column if not exists pay_url text;
-- Юугаар баталгаажсан: bank (SMS), admin (гараар), byl (QPay)
alter table public.md_purchases add column if not exists paid_via text;

-- Byl-ээс ирсэн мэдэгдэл бүр (таарсан ч, таараагүй ч). event_id давхцвал
-- дахин боловсруулахгүй — Byl нэг мэдэгдлийг хэд хэдэн удаа илгээж болдог.
create table if not exists public.md_pay_events (
  id bigint generated always as identity primary key,
  provider text not null default 'byl',
  event_id text not null,
  type text not null,
  purchase_id bigint references public.md_purchases (id) on delete set null,
  amount numeric,
  matched boolean not null default false,
  note text,
  raw jsonb,
  created_at timestamptz not null default now(),
  unique (provider, event_id)
);
alter table public.md_pay_events enable row level security;
drop policy if exists md_pay_events_select on public.md_pay_events;
create policy md_pay_events_select on public.md_pay_events
  for select using (public.md_is_admin());

-- Серверийн нууц түлхүүр (md_config.bank_secret) таарч байна уу
create or replace function public.md__secret_ok(p_secret text)
returns boolean
language sql
security definer
set search_path = public
as $$
  select coalesce((select bank_secret = p_secret and length(bank_secret) > 10
                     from md_config where id = 1), false);
$$;
revoke all on function public.md__secret_ok(text) from public, anon, authenticated;

-- ЭРХ ОЛГОХ ГАНЦ ГАЗАР. Банкны SMS, админы товч, QPay — гурвуулаа үүгээр дамжина.
-- 2026-08-09-нд VIP сунгах код зөвхөн нэг замд байсан тул гараар баталгаажуулсан
-- 7 захиалга юу ч олгоогүй. Одоо зам бүр нэг л функц дууддаг.
-- Буцаах утга: granted | already_confirmed | already_owned | not_found
create or replace function public.md__grant_purchase(p_id bigint, p_via text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_p md_purchases%rowtype;
begin
  select * into v_p from md_purchases where id = p_id for update;
  if v_p.id is null then return 'not_found'; end if;
  if v_p.status = 'confirmed' then return 'already_confirmed'; end if;

  -- Нэг хүн нэг киног хоёр удаа эзэмшихгүй (md_purchases_one_confirmed индекс).
  -- Өөр замаар (линк, гараар) аль хэдийн нээгдсэн бол энэ мөрийг хөндөхгүй —
  -- дуудагч нь бүртгэж, эзэн мөнгийг буцаана.
  if coalesce(v_p.kind, 'movie') = 'movie' and exists (
       select 1 from md_purchases
        where user_id = v_p.user_id and series_id = v_p.series_id
          and status = 'confirmed' and id <> p_id) then
    return 'already_owned';
  end if;

  update md_purchases
     set status = 'confirmed', decided_at = now(), paid_via = p_via
   where id = p_id;

  -- Сарын эрх: идэвхтэй бол үргэлжлүүлж нэмнэ, дууссан бол өнөөдрөөс эхэлнэ
  if v_p.kind = 'sub' and v_p.plan_days is not null then
    update md_profiles
       set vip_until = greatest(coalesce(vip_until, now()), now())
                       + (v_p.plan_days || ' days')::interval
     where id = v_p.user_id;
  end if;
  return 'granted';
end;
$$;
revoke all on function public.md__grant_purchase(bigint, text) from public, anon, authenticated;

-- АДМИН: гараар баталгаажуулах — одоо ганц эрх олгогчоор дамжина
create or replace function public.md_confirm_purchase(p_id bigint)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_res text;
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  if not exists (select 1 from md_purchases where id = p_id and status = 'pending') then
    raise exception 'not_pending';
  end if;
  v_res := public.md__grant_purchase(p_id, 'admin');
  if v_res <> 'granted' then
    raise exception '%', v_res;
  end if;
end;
$$;

-- БАНКНЫ SMS: тааруулах логик хэвээр, эрх олгох нь ганц функцээр
create or replace function public.md_confirm_by_amount(
  p_secret text,
  p_amount numeric,
  p_raw text,
  p_utga text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id bigint;
  v_series text;
  v_phone text;
  v_how text;
  v_res text;
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;

  -- 1) ҮНДСЭН ЗАМ: яг тэр өвөрмөц дүнтэй хүлээгдэж буй захиалга
  select p.id, p.series_id, u.phone
    into v_id, v_series, v_phone
    from md_purchases p
    join md_profiles u on u.id = p.user_id
   where p.amount = p_amount
     and p.status = 'pending'
     and p.created_at > now() - interval '48 hours'
   order by p.created_at
   limit 1;
  if v_id is not null then v_how := 'amount'; end if;

  -- 2) НӨӨЦ ЗАМ: гүйлгээний утганд хэрэглэгчийн утасны дугаар байвал.
  --    Дүн нь киноны үнийг хангасан байх ёстой (дутуу төлбөрөөр нээхгүй).
  if v_id is null and coalesce(p_utga, '') <> '' then
    select p.id, p.series_id, u.phone
      into v_id, v_series, v_phone
      from md_purchases p
      join md_profiles u on u.id = p.user_id
     where p.status = 'pending'
       and p.created_at > now() - interval '48 hours'
       and length(u.phone) = 8
       and regexp_replace(p_utga, '\D', '', 'g') like '%' || u.phone || '%'
       and p_amount >= p.amount
     order by p.created_at
     limit 1;
    if v_id is not null then v_how := 'utga'; end if;
  end if;

  if v_id is null then
    insert into md_bank_msgs (raw, amount, matched) values (p_raw, p_amount, false);
    return jsonb_build_object('matched', false);
  end if;

  v_res := public.md__grant_purchase(v_id, 'bank');
  if v_res <> 'granted' then
    insert into md_bank_msgs (raw, amount, purchase_id, matched)
    values (p_raw, p_amount, v_id, false);
    return jsonb_build_object('matched', false, 'reason', v_res, 'purchase_id', v_id);
  end if;

  insert into md_bank_msgs (raw, amount, purchase_id, matched)
  values (p_raw, p_amount, v_id, true);

  return jsonb_build_object(
    'matched', true, 'how', v_how,
    'purchase_id', v_id, 'series_id', v_series, 'phone', v_phone
  );
end;
$$;

-- /api/pay/byl үүсгэсэн төлбөрийн хуудсыг захиалгад холбоно. Аль хэдийн хуудастай
-- бол ХУУЧИН хуудас нь үлдэнэ (давхар дарахад хоёр хуудас үүсгэхгүйн тулд).
create or replace function public.md_attach_checkout(
  p_secret text, p_purchase bigint, p_checkout bigint, p_url text
)
returns text
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  update md_purchases
     set pay_checkout_id = p_checkout, pay_url = p_url
   where id = p_purchase and pay_url is null;
  return (select pay_url from md_purchases where id = p_purchase);
end;
$$;
grant execute on function public.md_attach_checkout(text, bigint, bigint, text) to anon, authenticated;

-- Byl-ийн «төлбөр орлоо» мэдэгдэл. Захиалгыг client_reference_id-аар (md-<id>)
-- олно — тэр нь манай сервер үүсгэсэн, Byl гарын үсэг зурсан тул хуурамчаар
-- өөрчлөх боломжгүй. Татгалзсан (rejected) захиалгыг ч нээнэ: мөнгө нь орсон.
create or replace function public.md_confirm_by_byl(
  p_secret text,
  p_event_id text,
  p_type text,
  p_purchase bigint,
  p_checkout bigint,
  p_amount numeric,
  p_raw jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ev bigint;
  v_p md_purchases%rowtype;
  v_res text;
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;

  select * into v_p from md_purchases where id = p_purchase;

  insert into md_pay_events (provider, event_id, type, purchase_id, amount, raw)
  values ('byl', p_event_id, p_type, v_p.id, p_amount, p_raw)
  on conflict (provider, event_id) do nothing
  returning id into v_ev;
  if v_ev is null then
    return jsonb_build_object('duplicate', true);
  end if;

  if v_p.id is null then
    v_res := 'unknown_purchase';
  elsif p_amount is null or p_amount < v_p.amount then
    v_res := 'underpaid';
  else
    v_res := public.md__grant_purchase(v_p.id, 'byl');
  end if;

  update md_pay_events set matched = (v_res = 'granted'), note = v_res where id = v_ev;
  if v_res = 'granted' and p_checkout is not null then
    update md_purchases set pay_checkout_id = coalesce(pay_checkout_id, p_checkout)
     where id = v_p.id;
  end if;

  return jsonb_build_object(
    'matched', v_res = 'granted', 'result', v_res,
    'purchase_id', v_p.id, 'kind', v_p.kind, 'series_id', v_p.series_id
  );
end;
$$;
grant execute on function public.md_confirm_by_byl(text, text, text, bigint, bigint, numeric, jsonb)
  to anon, authenticated;

-- АДМИН: онлайн төлбөрийн горим (off | admin | on)
create or replace function public.md_set_online_pay(p_mode text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  if p_mode not in ('off', 'admin', 'on') then
    raise exception 'bad_mode';
  end if;
  update md_settings set online_pay = p_mode where id = 1;
end;
$$;
grant execute on function public.md_set_online_pay(text) to authenticated;

-- ============================================================
-- 2026-09-26: QPay ГОЛ ТӨЛБӨР БОЛОВ — өвөрмөц дүн хасагдаж, нэг кино бүртгэлгүй
--
-- 1) Өвөрмөц дүн (3769₮ г.м) ХЭРЭГГҮЙ: QPay захиалгыг дугаараар нь (md-<id>) таньдаг.
--    Захиалга бүр зарласан үнээрээ. Банкны SMS зам зөвхөн утасны дугаараар таньна.
-- 2) Нэг кино: утасны дугааргүй «зочин» (Supabase-ийн нэргүй хэрэглэгч) QPay-ээр
--    төлж шууд үзнэ — эрх нь тэр төхөөрөмжийн сесст. Сарын эрх: заавал бүртгэлтэй.
-- 3) Зочин дараа нь бүртгүүлбэл/нэвтэрвэл авсан кинонууд нь данс руу нь шилжинэ
--    (md_guest_ticket → md_adopt_guest).
-- ============================================================

update public.md_plans set price = 9900 where code = 'm1';
update public.md_plans set price = 15500 where code = 'm3';

-- Нэвтэрсэн хэрэглэгч нэргүй (зочин) эсэх — Supabase JWT-ийн is_anonymous
create or replace function public.md__is_guest()
returns boolean
language sql
stable
as $$
  select coalesce((auth.jwt() ->> 'is_anonymous')::boolean, false);
$$;

-- Нэг кино захиалах: зочинд ч нээлттэй, дүн = зарласан үнэ
create or replace function public.md_request_purchase(p_series text)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_price integer;
  v_id bigint;
begin
  if auth.uid() is null then
    raise exception 'not_signed_in';
  end if;

  select price into v_price from md_series where id = p_series;
  if v_price is null then
    raise exception 'unknown_series';
  end if;
  if v_price <= 0 then
    raise exception 'free_series';
  end if;

  -- Зочинд профайл байхгүй (md_purchases.user_id → md_profiles). Утасгүй үүсгэнэ.
  insert into md_profiles (id) values (auth.uid()) on conflict (id) do nothing;

  if exists (select 1 from md_purchases
             where user_id = auth.uid() and series_id = p_series and status = 'confirmed') then
    raise exception 'already_owned';
  end if;
  if exists (select 1 from md_purchases
             where user_id = auth.uid() and series_id = p_series and status = 'pending') then
    raise exception 'already_pending';
  end if;
  -- Спам хамгаалалт
  if (select count(*) from md_purchases where user_id = auth.uid() and status = 'pending') >= 10 then
    raise exception 'too_many_pending';
  end if;

  insert into md_purchases (user_id, series_id, price, amount)
  values (auth.uid(), p_series, v_price, v_price)
  returning id into v_id;

  return v_id;
end;
$$;

-- Сарын эрх захиалах: ЗӨВХӨН бүртгэлтэй (утасны дугаартай) хэрэглэгч
create or replace function public.md_request_subscription(p_plan text)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_price integer;
  v_days integer;
  v_id bigint;
begin
  if auth.uid() is null then
    raise exception 'not_signed_in';
  end if;
  if public.md__is_guest() then
    raise exception 'register_required';
  end if;

  select price, days into v_price, v_days
    from md_plans where code = p_plan and active;
  if v_price is null then
    raise exception 'unknown_plan';
  end if;

  if exists (select 1 from md_purchases
             where user_id = auth.uid() and kind = 'sub' and status = 'pending') then
    raise exception 'already_pending';
  end if;

  insert into md_purchases (user_id, series_id, price, amount, kind, plan_code, plan_days)
  values (auth.uid(), null, v_price, v_price, 'sub', p_plan, v_days)
  returning id into v_id;

  return v_id;
end;
$$;

grant execute on function public.md_request_purchase(text) to authenticated;
grant execute on function public.md_request_subscription(text) to authenticated;

-- БАНКНЫ SMS: дүн давхцдаг болсон тул ДҮНГЭЭР ГАНЦААРАА хэзээ ч таньж болохгүй
-- (3800₮ хоёр хүн зэрэг захиалсан бол хэнийх нь болохыг мэдэхгүй). Зөвхөн хуучин
-- өвөрмөц дүнтэй (amount <> price) захиалга дүнгээрээ, бусад нь утасны дугаараар.
create or replace function public.md_confirm_by_amount(
  p_secret text,
  p_amount numeric,
  p_raw text,
  p_utga text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id bigint;
  v_series text;
  v_phone text;
  v_how text;
  v_res text;
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;

  -- 1) Хуучин өвөрмөц дүнтэй захиалга (2026-09-26-ноос өмнө үүссэн)
  select p.id, p.series_id, u.phone
    into v_id, v_series, v_phone
    from md_purchases p
    join md_profiles u on u.id = p.user_id
   where p.amount = p_amount
     and p.amount <> p.price
     and p.status = 'pending'
     and p.created_at > now() - interval '48 hours'
   order by p.created_at
   limit 1;
  if v_id is not null then v_how := 'amount'; end if;

  -- 2) Гүйлгээний утганд хэрэглэгчийн утасны дугаар байвал.
  --    Дүн нь захиалгын дүнг хангасан байх ёстой (дутуу төлбөрөөр нээхгүй).
  if v_id is null and coalesce(p_utga, '') <> '' then
    select p.id, p.series_id, u.phone
      into v_id, v_series, v_phone
      from md_purchases p
      join md_profiles u on u.id = p.user_id
     where p.status = 'pending'
       and p.created_at > now() - interval '48 hours'
       and length(u.phone) = 8
       and regexp_replace(p_utga, '\D', '', 'g') like '%' || u.phone || '%'
       and p_amount >= p.amount
     order by p.created_at
     limit 1;
    if v_id is not null then v_how := 'utga'; end if;
  end if;

  if v_id is null then
    insert into md_bank_msgs (raw, amount, matched) values (p_raw, p_amount, false);
    return jsonb_build_object('matched', false);
  end if;

  v_res := public.md__grant_purchase(v_id, 'bank');
  if v_res <> 'granted' then
    insert into md_bank_msgs (raw, amount, purchase_id, matched)
    values (p_raw, p_amount, v_id, false);
    return jsonb_build_object('matched', false, 'reason', v_res, 'purchase_id', v_id);
  end if;

  insert into md_bank_msgs (raw, amount, purchase_id, matched)
  values (p_raw, p_amount, v_id, true);

  return jsonb_build_object(
    'matched', true, 'how', v_how,
    'purchase_id', v_id, 'series_id', v_series, 'phone', v_phone
  );
end;
$$;

-- Зочноос бүртгэлтэй данс руу шилжүүлэх нэг удаагийн тасалбар.
-- Зочин нэвтрэх/бүртгүүлэхийн ӨМНӨ өөрийн сессээр авна (зөвхөн тэр л авч чадна),
-- дараа нь шинэ сессээр md_adopt_guest-д өгнө. 1 цаг хүчинтэй, нэг удаа.
create table if not exists public.md_guest_tickets (
  token text primary key,
  guest_id uuid not null,
  created_at timestamptz not null default now()
);
alter table public.md_guest_tickets enable row level security;
-- Бодлого (policy) байхгүй = клиент шууд уншиж/бичиж чадахгүй, зөвхөн функцээр

create or replace function public.md_guest_ticket()
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_token text;
begin
  if auth.uid() is null or not public.md__is_guest() then
    return null;
  end if;
  delete from md_guest_tickets where created_at < now() - interval '1 hour';
  -- gen_random_uuid() нь хүчтэй санамсаргүй тоо (pg_strong_random) ашигладаг
  v_token := replace(gen_random_uuid()::text, '-', '') || replace(gen_random_uuid()::text, '-', '');
  insert into md_guest_tickets (token, guest_id) values (v_token, auth.uid());
  return v_token;
end;
$$;
grant execute on function public.md_guest_ticket() to authenticated;

create or replace function public.md_adopt_guest(p_ticket text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_guest uuid;
  v_movies integer := 0;
  v_pending integer := 0;
  v_vip timestamptz;
begin
  if auth.uid() is null then
    raise exception 'not_signed_in';
  end if;
  if public.md__is_guest() then
    raise exception 'register_required';
  end if;

  delete from md_guest_tickets
   where token = p_ticket and created_at > now() - interval '1 hour'
  returning guest_id into v_guest;
  if v_guest is null or v_guest = auth.uid() then
    return jsonb_build_object('movies', 0, 'pending', 0);
  end if;

  -- Худалдаж авсан кинонууд (данс нь аль хэдийн эзэмшдэгийг нь үлдээнэ)
  update md_purchases g set user_id = auth.uid()
   where g.user_id = v_guest
     and coalesce(g.kind, 'movie') = 'movie'
     and g.status = 'confirmed'
     and not exists (select 1 from md_purchases t
                      where t.user_id = auth.uid() and t.series_id = g.series_id
                        and t.status = 'confirmed');
  get diagnostics v_movies = row_count;

  -- Төлөгдөж байгаа (QPay мэдэгдэл хараахан ирээгүй) захиалгууд
  update md_purchases g set user_id = auth.uid()
   where g.user_id = v_guest
     and coalesce(g.kind, 'movie') = 'movie'
     and g.status = 'pending'
     and not exists (select 1 from md_purchases t
                      where t.user_id = auth.uid() and t.series_id = g.series_id
                        and t.status in ('pending', 'confirmed'));
  get diagnostics v_pending = row_count;

  -- Линкээр авсан сарын эрх
  select vip_until into v_vip from md_profiles where id = v_guest;
  if v_vip is not null and v_vip > now()
     and exists (select 1 from md_profiles where id = auth.uid()) then
    update md_profiles set vip_until = greatest(coalesce(vip_until, now()), v_vip)
     where id = auth.uid();
    update md_profiles set vip_until = null where id = v_guest;
  end if;

  return jsonb_build_object('movies', v_movies, 'pending', v_pending);
end;
$$;
grant execute on function public.md_adopt_guest(text) to authenticated;

-- ============================================================
-- 2026-09-26 АЮУЛГҮЙ БАЙДАЛ: клиент профайл үүсгэхдээ is_admin / vip_until-ийг
-- өөрөө тавьж чаддаг байсан (INSERT бодлого зөвхөн id = auth.uid() шалгадаг,
-- багана бүрд эрх нээлттэй байв). Одоо клиент зөвхөн id, phone, full_name бичнэ;
-- админ эрх зөвхөн эзний дугаарт, сарын эрх зөвхөн сервер функцээр.
-- ============================================================
revoke insert, update, delete on public.md_profiles from anon, authenticated;
grant insert (id, phone, full_name) on public.md_profiles to authenticated;

create or replace function public.md_owner_is_admin()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  -- Шинэ профайл хэзээ ч сарын эрхтэй, админ эрхтэй «төрдөггүй» (эзний дугаараас бусад)
  new.is_admin := coalesce(new.phone = '91300737', false);
  new.vip_until := null;
  return new;
end;
$$;

-- ============================================================
-- 2026-09-26 (2): зочны төлбөрийн хамгаалалт — хяналтын дүнгээр
--
-- 1) Нэгдсэн зочин (merged_into): зочин бүртгүүлсний/нэвтэрсний ДАРАА түүний
--    QPay мэдэгдэл ирвэл кино нь хаягдсан зочинд биш — шинэ дансанд очно.
-- 2) Банкны SMS: зөвхөн ЯГ таарсан дүн + утасны дугаар (тусдаа 8 оронтой тоо),
--    ганцхан тохирох захиалга байвал л автоматаар нээнэ; эргэлзээтэйг админд.
-- 3) QPay хуудас 20 минутаас хуучин бол шинийг үүсгэнэ (хугацаа нь дуусч гацахгүй).
-- 4) Төлбөрийн линк: QPay-ийн дараа буцах хаяг нь нэг удаагийн линк — төлбөр
--    баталгаажмагц өөр хөтөч рүү буцсан ч кино тэнд нээгдэнэ (2 төхөөрөмж хүртэл).
-- ============================================================

alter table public.md_profiles add column if not exists merged_into uuid;
alter table public.md_purchases add column if not exists pay_at timestamptz;
alter table public.md_access_links add column if not exists purchase_id bigint
  references public.md_purchases (id) on delete cascade;

-- ЭРХ ОЛГОХ ГАНЦ ГАЗАР (өмнөхтэй ижил) + нэгдсэн зочны захиалгыг данс руу нь шилжүүлнэ
create or replace function public.md__grant_purchase(p_id bigint, p_via text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_p md_purchases%rowtype;
  v_target uuid;
begin
  select * into v_p from md_purchases where id = p_id for update;
  if v_p.id is null then return 'not_found'; end if;
  if v_p.status = 'confirmed' then return 'already_confirmed'; end if;

  -- Зочин аль хэдийн бүртгэлтэй данс руу нэгдсэн бол (сесс нь солигдсон) кино
  -- дансанд очно. Данс тэр киног аль хэдийн эзэмшдэг бол зочин дээр үлдээж,
  -- доорх already_owned-оор бүртгэгдэнэ (эзэн мөнгийг буцаана).
  select merged_into into v_target from md_profiles where id = v_p.user_id;
  if v_target is not null and coalesce(v_p.kind, 'movie') = 'movie'
     and not exists (select 1 from md_purchases
                      where user_id = v_target and series_id = v_p.series_id
                        and status = 'confirmed') then
    -- Дансанд ижил киноны хүлээгдэж буй (төлөгдөөгүй) захиалга байвал давхардал
    -- үүсгэхгүйн тулд татгалзана — энэ захиалга нь төлөгдсөн нь.
    update md_purchases set status = 'rejected', decided_at = now()
     where user_id = v_target and series_id = v_p.series_id and status = 'pending'
       and id <> p_id;
    update md_purchases set user_id = v_target where id = p_id;
    v_p.user_id := v_target;
  end if;

  -- Нэг хүн нэг киног хоёр удаа эзэмшихгүй (md_purchases_one_confirmed индекс).
  if coalesce(v_p.kind, 'movie') = 'movie' and exists (
       select 1 from md_purchases
        where user_id = v_p.user_id and series_id = v_p.series_id
          and status = 'confirmed' and id <> p_id) then
    return 'already_owned';
  end if;

  update md_purchases
     set status = 'confirmed', decided_at = now(), paid_via = p_via
   where id = p_id;

  -- Сарын эрх: идэвхтэй бол үргэлжлүүлж нэмнэ, дууссан бол өнөөдрөөс эхэлнэ
  if v_p.kind = 'sub' and v_p.plan_days is not null then
    update md_profiles
       set vip_until = greatest(coalesce(vip_until, now()), now())
                       + (v_p.plan_days || ' days')::interval
     where id = v_p.user_id;
  end if;
  return 'granted';
end;
$$;
revoke all on function public.md__grant_purchase(bigint, text) from public, anon, authenticated;

create or replace function public.md_adopt_guest(p_ticket text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_guest uuid;
  v_movies integer := 0;
  v_pending integer := 0;
  v_vip timestamptz;
begin
  if auth.uid() is null then
    raise exception 'not_signed_in';
  end if;
  if public.md__is_guest() then
    raise exception 'register_required';
  end if;

  delete from md_guest_tickets
   where token = p_ticket and created_at > now() - interval '1 hour'
  returning guest_id into v_guest;
  if v_guest is null or v_guest = auth.uid() then
    return jsonb_build_object('movies', 0, 'pending', 0);
  end if;
  -- Нэг зочин нэг л удаа нэгдэнэ: бусад тасалбарыг нь устгаж, мөрийг нь түгжинэ
  delete from md_guest_tickets where guest_id = v_guest;
  select vip_until into v_vip from md_profiles where id = v_guest for update;
  if not found then
    return jsonb_build_object('movies', 0, 'pending', 0);
  end if;
  -- Цаашид ирэх төлбөрийн мэдэгдэл энэ данс руу (md__grant_purchase)
  update md_profiles set merged_into = auth.uid() where id = v_guest;

  update md_purchases g set user_id = auth.uid()
   where g.user_id = v_guest
     and coalesce(g.kind, 'movie') = 'movie'
     and g.status = 'confirmed'
     and not exists (select 1 from md_purchases t
                      where t.user_id = auth.uid() and t.series_id = g.series_id
                        and t.status = 'confirmed');
  get diagnostics v_movies = row_count;

  -- Хүлээгдэж буй захиалгуудаас дансанд давхцахгүйг нь шилжүүлнэ. Давхцсан нь
  -- зочин дээр үлдэх ч төлбөр нь ирвэл merged_into-оор данс руу очно.
  update md_purchases g set user_id = auth.uid()
   where g.user_id = v_guest
     and coalesce(g.kind, 'movie') = 'movie'
     and g.status = 'pending'
     and not exists (select 1 from md_purchases t
                      where t.user_id = auth.uid() and t.series_id = g.series_id
                        and t.status in ('pending', 'confirmed'));
  get diagnostics v_pending = row_count;

  -- Линкээр авсан сарын эрхийн ҮЛДСЭН хугацааг нэмнэ
  if v_vip is not null and v_vip > now()
     and exists (select 1 from md_profiles where id = auth.uid()) then
    update md_profiles
       set vip_until = greatest(coalesce(vip_until, now()), now()) + (v_vip - now())
     where id = auth.uid();
    update md_profiles set vip_until = null where id = v_guest;
  end if;

  return jsonb_build_object('movies', v_movies, 'pending', v_pending);
end;
$$;
grant execute on function public.md_adopt_guest(text) to authenticated;

-- БАНКНЫ SMS
create or replace function public.md_confirm_by_amount(
  p_secret text,
  p_amount numeric,
  p_raw text,
  p_utga text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id bigint;
  v_series text;
  v_phone text;
  v_how text;
  v_res text;
  v_n integer;
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;

  -- 1) Хуучин өвөрмөц дүнтэй захиалга (2026-09-26-ноос өмнө үүссэн)
  select p.id, p.series_id, u.phone
    into v_id, v_series, v_phone
    from md_purchases p
    join md_profiles u on u.id = p.user_id
   where p.amount = p_amount
     and p.amount <> p.price
     and p.status = 'pending'
     and p.created_at > now() - interval '48 hours'
   order by p.created_at
   limit 1;
  if v_id is not null then v_how := 'amount'; end if;

  -- 2) Гүйлгээний утганд утасны дугаар (тусдаа 8 оронтой тоо) + ЯГ ижил дүн.
  --    Тохирох захиалга ганцхан байж л нээнэ — хоёр бол аль нь болохыг мэдэхгүй.
  if v_id is null and coalesce(p_utga, '') <> '' then
    select count(*), min(p.id) into v_n, v_id
      from md_purchases p
      join md_profiles u on u.id = p.user_id
     where p.status = 'pending'
       and p.created_at > now() - interval '48 hours'
       and length(u.phone) = 8
       and p_utga ~ ('(^|[^0-9])' || u.phone || '([^0-9]|$)')
       and p.amount = p_amount;
    if v_n = 1 then
      select p.series_id, u.phone into v_series, v_phone
        from md_purchases p join md_profiles u on u.id = p.user_id where p.id = v_id;
      v_how := 'utga';
    else
      v_id := null;
    end if;
  end if;

  if v_id is null then
    insert into md_bank_msgs (raw, amount, matched) values (p_raw, p_amount, false);
    return jsonb_build_object('matched', false);
  end if;

  v_res := public.md__grant_purchase(v_id, 'bank');
  if v_res <> 'granted' then
    insert into md_bank_msgs (raw, amount, purchase_id, matched)
    values (p_raw, p_amount, v_id, false);
    return jsonb_build_object('matched', false, 'reason', v_res, 'purchase_id', v_id);
  end if;

  insert into md_bank_msgs (raw, amount, purchase_id, matched)
  values (p_raw, p_amount, v_id, true);

  return jsonb_build_object(
    'matched', true, 'how', v_how,
    'purchase_id', v_id, 'series_id', v_series, 'phone', v_phone
  );
end;
$$;

-- QPay хуудсыг захиалгад холбоно. 20 минутаас хуучин хуудсыг шинээр солино
-- (хуучин хуудсаар төлсөн ч ижил захиалгын дугаар тул мөн л нээгдэнэ).
create or replace function public.md_attach_checkout(
  p_secret text, p_purchase bigint, p_checkout bigint, p_url text
)
returns text
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  update md_purchases
     set pay_checkout_id = p_checkout, pay_url = p_url, pay_at = now()
   where id = p_purchase
     and (pay_url is null or pay_at is null or pay_at < now() - interval '20 minutes');
  return (select pay_url from md_purchases where id = p_purchase);
end;
$$;
grant execute on function public.md_attach_checkout(text, bigint, bigint, text) to anon, authenticated;

-- QPay-ийн дараа буцах нэг удаагийн линк (киноны захиалгад). Сервер (/api/pay/byl)
-- л үүсгэнэ. Захиалга баталгаажтал линк «хүлээнэ»; баталгаажсаны дараа төлсөн
-- хүний өөр хөтөч/утсанд ч нээнэ — 2 төхөөрөмж хүртэл, 30 хоног.
create or replace function public.md_create_pay_link(p_secret text, p_purchase bigint)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_p md_purchases%rowtype;
  v_token text;
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  select * into v_p from md_purchases where id = p_purchase;
  if v_p.id is null or coalesce(v_p.kind, 'movie') <> 'movie' then
    return null;
  end if;
  select token into v_token from md_access_links
   where purchase_id = p_purchase and not revoked limit 1;
  if v_token is not null then return v_token; end if;
  v_token := replace(gen_random_uuid()::text, '-', '');
  insert into md_access_links (token, series_id, max_claims, note, expires_at, purchase_id)
  values (v_token, v_p.series_id, 2, 'QPay', now() + interval '30 days', p_purchase);
  return v_token;
end;
$$;
revoke all on function public.md_create_pay_link(text, bigint) from public;
grant execute on function public.md_create_pay_link(text, bigint) to anon, authenticated;

-- Линк ашиглах: төлбөрийн линк бол төлбөр баталгаажсан байх ёстой
create or replace function public.md_claim_access(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_link md_access_links%rowtype;
begin
  if auth.uid() is null then
    raise exception 'not_signed_in';
  end if;

  select * into v_link from md_access_links where token = p_token for update;
  if v_link.token is null then raise exception 'bad_link'; end if;
  if v_link.revoked then raise exception 'revoked'; end if;
  if v_link.expires_at is not null and v_link.expires_at < now() then
    raise exception 'expired';
  end if;

  -- Профайл байхгүй бол үүсгэнэ (утасны дугааргүй байж болно)
  insert into md_profiles (id) values (auth.uid()) on conflict (id) do nothing;

  -- Аль хэдийн энэ эрхтэй бол дахин тоолохгүй (нэг хүн дахин нээхэд)
  if v_link.series_id is not null
     and exists (select 1 from md_purchases
                 where user_id = auth.uid() and series_id = v_link.series_id
                   and status = 'confirmed') then
    return jsonb_build_object('ok', true, 'series_id', v_link.series_id, 'repeat', true);
  end if;

  if v_link.purchase_id is not null
     and not exists (select 1 from md_purchases
                      where id = v_link.purchase_id and status = 'confirmed') then
    raise exception 'not_paid_yet';
  end if;

  if v_link.claims >= v_link.max_claims then
    raise exception 'used_up';
  end if;

  if v_link.series_id is not null then
    insert into md_purchases (user_id, series_id, price, amount, status, decided_at, paid_via)
    values (auth.uid(), v_link.series_id, 0, 0, 'confirmed', now(),
            case when v_link.purchase_id is not null then 'link:' || v_link.purchase_id else null end)
    on conflict do nothing;
  end if;

  if v_link.plan_days is not null then
    update md_profiles
       set vip_until = greatest(coalesce(vip_until, now()), now())
                       + (v_link.plan_days || ' days')::interval
     where id = auth.uid();
  end if;

  update md_access_links set claims = claims + 1 where token = p_token;

  return jsonb_build_object('ok', true, 'series_id', v_link.series_id,
                            'plan_days', v_link.plan_days);
end;
$$;
grant execute on function public.md_claim_access(text) to authenticated, anon;

-- Линкийн урьдчилсан мэдээлэл: төлбөрийн линк бол төлбөр орсон эсэхийг ч хэлнэ
create or replace function public.md_link_preview(p_token text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v md_access_links%rowtype;
begin
  select * into v from md_access_links where token = p_token;
  if v.token is null then return jsonb_build_object('ok', false, 'reason', 'bad_link'); end if;
  if v.revoked then return jsonb_build_object('ok', false, 'reason', 'revoked'); end if;
  if v.expires_at is not null and v.expires_at < now() then
    return jsonb_build_object('ok', false, 'reason', 'expired');
  end if;
  return jsonb_build_object(
    'ok', true,
    'series_id', v.series_id,
    'plan_days', v.plan_days,
    'full', v.claims >= v.max_claims,
    'pay', v.purchase_id is not null,
    'paid', v.purchase_id is null or exists (select 1 from md_purchases
                                              where id = v.purchase_id and status = 'confirmed')
  );
end;
$$;

-- ============================================================
-- 2026-09-26 (3): хоёр дахь хяналтын засвар
--  * Утасны дугаар = зөвхөн 8 цифр, клиент ӨӨРИЙН нэвтрэх дугаараас өөрийг бичиж
--    чадахгүй (SMS тааруулалтанд regex-ээр орж ирэх, бусдын дугаарыг эзлэхээс хамгаална)
--  * SMS: гүйлгээний утгаас 8 оронтой тоонуудыг гаргаж ТЭНЦҮҮГЭЭР тулгана
--  * md__grant_purchase: эзний профайлыг түгжиж нэгдэлтэй дараалуулна; данс нь
--    киног аль хэдийн эзэмшдэг бол «already_owned» (эзэн мөнгийг буцаана)
--  * Төлбөрийн линк дахин ашиглагдахад хугацааг нь сунгана
-- ============================================================

alter table public.md_profiles drop constraint if exists md_profiles_phone_chk;
alter table public.md_profiles add constraint md_profiles_phone_chk
  check (phone is null or phone ~ '^[0-9]{8}$');

create or replace function public.md_owner_is_admin()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  -- Клиент зөвхөн өөрийн нэвтрэх дугаараа (<утас>@minidram.app) бичиж чадна
  if new.phone is not null
     and new.phone is distinct from split_part(coalesce(auth.jwt() ->> 'email', ''), '@', 1) then
    raise exception 'phone_mismatch';
  end if;
  -- Шинэ профайл хэзээ ч сарын эрхтэй, админ эрхтэй «төрдөггүй» (эзний дугаараас бусад)
  new.is_admin := coalesce(new.phone = '91300737', false);
  new.vip_until := null;
  return new;
end;
$$;

create or replace function public.md__grant_purchase(p_id bigint, p_via text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid;
  v_p md_purchases%rowtype;
  v_target uuid;
begin
  -- Эзний профайлыг ЭХЛЭЭД түгжинэ: зэрэг явж буй md_adopt_guest (мөн профайлыг
  -- түгжинэ) дуусахыг хүлээж, дараа нь merged_into-г шинэ утгаар нь уншина.
  select user_id into v_user from md_purchases where id = p_id;
  if v_user is null then return 'not_found'; end if;
  perform 1 from md_profiles where id = v_user for update;

  select * into v_p from md_purchases where id = p_id for update;
  if v_p.id is null then return 'not_found'; end if;
  if v_p.status = 'confirmed' then return 'already_confirmed'; end if;

  select merged_into into v_target from md_profiles where id = v_p.user_id;
  if v_target is not null and coalesce(v_p.kind, 'movie') = 'movie' then
    -- Данс нь энэ киног аль хэдийн эзэмшдэг: давхар төлбөр — эзэн буцаана
    if exists (select 1 from md_purchases
                where user_id = v_target and series_id = v_p.series_id
                  and status = 'confirmed') then
      return 'already_owned';
    end if;
    -- Дансны ижил киноны төлөгдөөгүй захиалгыг татгалзаж, энэ төлөгдсөнийг шилжүүлнэ
    update md_purchases set status = 'rejected', decided_at = now()
     where user_id = v_target and series_id = v_p.series_id and status = 'pending'
       and id <> p_id;
    update md_purchases set user_id = v_target where id = p_id;
    v_p.user_id := v_target;
  end if;

  -- Нэг хүн нэг киног хоёр удаа эзэмшихгүй (md_purchases_one_confirmed индекс).
  if coalesce(v_p.kind, 'movie') = 'movie' and exists (
       select 1 from md_purchases
        where user_id = v_p.user_id and series_id = v_p.series_id
          and status = 'confirmed' and id <> p_id) then
    return 'already_owned';
  end if;

  update md_purchases
     set status = 'confirmed', decided_at = now(), paid_via = p_via
   where id = p_id;

  -- Сарын эрх: идэвхтэй бол үргэлжлүүлж нэмнэ, дууссан бол өнөөдрөөс эхэлнэ
  if v_p.kind = 'sub' and v_p.plan_days is not null then
    update md_profiles
       set vip_until = greatest(coalesce(vip_until, now()), now())
                       + (v_p.plan_days || ' days')::interval
     where id = v_p.user_id;
  end if;
  return 'granted';
end;
$$;
revoke all on function public.md__grant_purchase(bigint, text) from public, anon, authenticated;

-- БАНКНЫ SMS: утгаас 8 оронтой тоонуудыг ялгаж, утастай ТЭНЦҮҮГЭЭР тулгана
create or replace function public.md_confirm_by_amount(
  p_secret text,
  p_amount numeric,
  p_raw text,
  p_utga text default ''
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_id bigint;
  v_series text;
  v_phone text;
  v_how text;
  v_res text;
  v_n integer;
  v_tokens text[];
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;

  -- 1) Хуучин өвөрмөц дүнтэй захиалга (2026-09-26-ноос өмнө үүссэн)
  select p.id, p.series_id, u.phone
    into v_id, v_series, v_phone
    from md_purchases p
    join md_profiles u on u.id = p.user_id
   where p.amount = p_amount
     and p.amount <> p.price
     and p.status = 'pending'
     and p.created_at > now() - interval '48 hours'
   order by p.created_at
   limit 1;
  if v_id is not null then v_how := 'amount'; end if;

  -- 2) Утганд бичсэн тусдаа 8 оронтой тоо = хэрэглэгчийн утас, дүн ЯГ тэнцүү,
  --    тохирох захиалга ганцхан байх ёстой.
  if v_id is null and coalesce(p_utga, '') <> '' then
    v_tokens := array(
      select (regexp_matches(p_utga, '(?:^|[^0-9])([0-9]{8})(?=[^0-9]|$)', 'g'))[1]
    );
    if cardinality(v_tokens) > 0 then
      select count(*), min(p.id) into v_n, v_id
        from md_purchases p
        join md_profiles u on u.id = p.user_id
       where p.status = 'pending'
         and p.created_at > now() - interval '48 hours'
         and u.phone = any (v_tokens)
         and p.amount = p_amount;
      if v_n = 1 then
        select p.series_id, u.phone into v_series, v_phone
          from md_purchases p join md_profiles u on u.id = p.user_id where p.id = v_id;
        v_how := 'utga';
      else
        v_id := null;
      end if;
    end if;
  end if;

  if v_id is null then
    insert into md_bank_msgs (raw, amount, matched) values (p_raw, p_amount, false);
    return jsonb_build_object('matched', false);
  end if;

  v_res := public.md__grant_purchase(v_id, 'bank');
  if v_res <> 'granted' then
    insert into md_bank_msgs (raw, amount, purchase_id, matched)
    values (p_raw, p_amount, v_id, false);
    return jsonb_build_object('matched', false, 'reason', v_res, 'purchase_id', v_id);
  end if;

  insert into md_bank_msgs (raw, amount, purchase_id, matched)
  values (p_raw, p_amount, v_id, true);

  return jsonb_build_object(
    'matched', true, 'how', v_how,
    'purchase_id', v_id, 'series_id', v_series, 'phone', v_phone
  );
end;
$$;

create or replace function public.md_create_pay_link(p_secret text, p_purchase bigint)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_p md_purchases%rowtype;
  v_token text;
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  select * into v_p from md_purchases where id = p_purchase;
  if v_p.id is null or coalesce(v_p.kind, 'movie') <> 'movie' then
    return null;
  end if;
  -- Байгаа линкийг дахин ашиглахдаа хугацааг нь сунгана (хуучин захиалгаа
  -- удаан хугацааны дараа төлсөн ч буцах хуудас «хугацаа дууссан» болохгүй)
  update md_access_links set expires_at = now() + interval '30 days'
   where purchase_id = p_purchase and not revoked
  returning token into v_token;
  if v_token is not null then return v_token; end if;
  v_token := replace(gen_random_uuid()::text, '-', '');
  insert into md_access_links (token, series_id, max_claims, note, expires_at, purchase_id)
  values (v_token, v_p.series_id, 2, 'QPay', now() + interval '30 days', p_purchase);
  return v_token;
end;
$$;

-- ============================================================
-- 2026-09-27: QPay-ийн «Byl-ээс шалгах» нөөц зам + админы тодорхой жагсаалт
--  * Webhook-оос гадна /api/pay/byl-check нь Byl-ийн checkout төлөвийг шууд асууж
--    нээж чадна. Нэг checkout-ын төлбөр хоёр замаар ирвэл «давхар төлбөр» биш.
--  * Эзэн гараар нээсэн захиалгын төлбөр хожим орж ирвэл — зүгээр (давхар биш).
--  * Админы харагдац QPay захиалгыг (pay_checkout_id) ялгана — төлөөгүй QPay
--    захиалга «гараар батлах» жагсаалтад холилдохгүй.
-- ============================================================

create or replace view public.md_purchases_admin as
  select t.id, t.series_id, t.price, t.status, t.created_at, t.decided_at, p.phone,
         t.kind, t.plan_code, t.pay_checkout_id, t.paid_via
    from public.md_purchases t
    join public.md_profiles p on p.id = t.user_id;
alter view public.md_purchases_admin set (security_invoker = true);

create or replace function public.md_confirm_by_byl(
  p_secret text,
  p_event_id text,
  p_type text,
  p_purchase bigint,
  p_checkout bigint,
  p_amount numeric,
  p_raw jsonb
)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_ev bigint;
  v_p md_purchases%rowtype;
  v_res text;
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;

  select * into v_p from md_purchases where id = p_purchase;

  insert into md_pay_events (provider, event_id, type, purchase_id, amount, raw)
  values ('byl', p_event_id, p_type, v_p.id, p_amount, p_raw)
  on conflict (provider, event_id) do nothing
  returning id into v_ev;
  if v_ev is null then
    return jsonb_build_object('duplicate', true);
  end if;

  if v_p.id is null then
    v_res := 'unknown_purchase';
  elsif p_amount is null or p_amount < v_p.amount then
    v_res := 'underpaid';
  elsif v_p.status = 'confirmed' and v_p.paid_via = 'byl'
        and p_checkout is not null and v_p.pay_checkout_id = p_checkout then
    -- Ижил checkout-ын төлбөр хоёр замаар (webhook + шалгалт) ирсэн — нэг л төлбөр
    v_res := 'same_checkout';
  elsif v_p.status = 'confirmed' and v_p.paid_via = 'admin' then
    -- Эзэн гараар нээсэн захиалгын мөнгө хожим орж ирсэн — асуудалгүй
    v_res := 'paid_after_manual';
  else
    v_res := public.md__grant_purchase(v_p.id, 'byl');
  end if;

  update md_pay_events
     set matched = v_res in ('granted', 'same_checkout', 'paid_after_manual'), note = v_res
   where id = v_ev;
  if v_res = 'granted' and p_checkout is not null then
    update md_purchases set pay_checkout_id = coalesce(pay_checkout_id, p_checkout)
     where id = v_p.id;
  end if;

  return jsonb_build_object(
    'matched', v_res in ('granted', 'same_checkout', 'paid_after_manual'), 'result', v_res,
    'purchase_id', v_p.id, 'kind', v_p.kind, 'series_id', v_p.series_id
  );
end;
$$;
grant execute on function public.md_confirm_by_byl(text, text, text, bigint, bigint, numeric, jsonb)
  to anon, authenticated;

-- 2026-09-27: Facebook/Messenger-ийн дотоод хөтчийн төлбөрийн дэлгэцийн хэмжилт
-- (хэдэн хүнд гарч, аль гарцаар — Safari / дахин / линк хуулах / QR — гарсан)
drop policy if exists md_events_insert on public.md_events;
create policy md_events_insert on public.md_events
  for insert to anon, authenticated
  with check (
    event in ('open_series', 'watch_start', 'paywall_hit', 'buy_click', 'order_created', 'share', 'install',
              'iab_gate', 'iab_safari', 'iab_retry', 'iab_copy', 'iab_qr')
    and length(sid) between 8 and 40
    and (series_id is null or length(series_id) <= 40)
  );

-- ============================================================================
-- Кино Мандал Messenger bot (2026-09-28, owner-approved): movie links in chat.
-- Two functions, secret-checked like md_create_pay_link (md__secret_ok). The
-- site's pages and code are unchanged.
--
-- A bot link opens ONE device (max_claims 1) — the owner: "it must not be
-- possible to log in on another device with that link, or pass it to others".
-- One link per note: asking twice for the same checkout/receipt gives the
-- same link, never a second one.
-- ============================================================================

create or replace function public.md_bot_movie_link(p_secret text, p_series text, p_note text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_token text;
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  if p_note is null or length(p_note) < 4 or not exists (select 1 from md_series where id = p_series) then
    return null;
  end if;
  select token into v_token from md_access_links where note = p_note and not revoked limit 1;
  if v_token is not null then
    return v_token;
  end if;
  v_token := replace(gen_random_uuid()::text, '-', '');
  insert into md_access_links (token, series_id, max_claims, note, expires_at)
  values (v_token, p_series, 1, p_note, now() + interval '30 days');
  return v_token;
end;
$$;
revoke all on function public.md_bot_movie_link(text, text, text) from public;
grant execute on function public.md_bot_movie_link(text, text, text) to anon, authenticated;

-- Paid movie orders near a receipt's amount and time — the bot finds whose
-- receipt it is (a person who paid by QPay on the site and lost the page).
-- `linked` = the bot already gave this order its link (note 'receipt:md-<id>').
create or replace function public.md_bot_find_paid(p_secret text, p_amount integer, p_from timestamptz, p_to timestamptz)
returns table (purchase_id bigint, series_id text, title text, paid_at timestamptz, linked boolean)
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  return query
    select p.id, p.series_id, s.title, coalesce(p.decided_at, p.created_at),
           exists (select 1 from md_access_links l where l.note = 'receipt:md-' || p.id)
      from md_purchases p
      left join md_series s on s.id = p.series_id
     where p.status = 'confirmed'
       and coalesce(p.kind, 'movie') = 'movie'
       and coalesce(p.amount, p.price) between p_amount - 150 and p_amount + 150
       and coalesce(p.decided_at, p.created_at) between p_from and p_to
     order by coalesce(p.decided_at, p.created_at) desc
     limit 10;
end;
$$;
revoke all on function public.md_bot_find_paid(text, integer, timestamptz, timestamptz) from public;
grant execute on function public.md_bot_find_paid(text, integer, timestamptz, timestamptz) to anon, authenticated;
-- ============================================================================
-- Кино устгах (эзэн 2026-09-28): «админ хэсэгт киног устгах боломж».
--
-- Устгах = сайтаас алга болгох + худалдаж авсан хүмүүсийг (төлсөн, төлөгдөж
-- буй захиалга, /u/ линкүүд) сонгосон кино руу шилжүүлэх. Хуучин хаяг (зар,
-- пост, бот) шинэ кино руу дамжина (replaced_by). Бичлэгийн файл «Устгасан
-- кинонууд» хэсгээс эзэн бүрмөсөн устгах хүртэл хадгалагдана — тэр хүртэл
-- «Сэргээх» нь бүх шилжүүлгийг буцаана (md_series_moves).
--
-- md_series мөрийг өөрийг нь УСТГАХГҮЙ: «Сайт шинэчлэх» catalog.json-оос
-- кинонуудыг дахин бүртгэдэг тул мөр алга болвол кино амилна. deleted_at +
-- hidden нь тэр бүртгэлд хөндөгддөггүй.
-- ============================================================================

alter table public.md_series add column if not exists deleted_at timestamptz;
alter table public.md_series add column if not exists replaced_by text;
alter table public.md_series add column if not exists purged_at timestamptz;

create table if not exists public.md_series_moves (
  id bigserial primary key,
  series_id text not null,
  replacement text,
  purchase_ids bigint[] not null default '{}',
  link_tokens text[] not null default '{}',
  created_at timestamptz not null default now(),
  undone_at timestamptz
);
alter table public.md_series_moves enable row level security;
-- Бодлого байхгүй = зөвхөн доорх функцээр

-- Устгахын өмнө эзэнд харуулах тоо
create or replace function public.md_admin_series_usage(p_series text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  return jsonb_build_object(
    'buyers', (select count(*) from md_purchases where series_id = p_series and status = 'confirmed'),
    'pending', (select count(*) from md_purchases where series_id = p_series and status = 'pending'),
    'links', (select count(*) from md_access_links where series_id = p_series and not revoked)
  );
end;
$$;
revoke all on function public.md_admin_series_usage(text) from public, anon;
grant execute on function public.md_admin_series_usage(text) to authenticated;

create or replace function public.md_admin_delete_series(p_series text, p_replacement text default null)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row md_series;
  v_to md_series;
  v_confirmed bigint[] := '{}';
  v_pending bigint[] := '{}';
  v_links text[] := '{}';
  v_left integer := 0;
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  select * into v_row from md_series where id = p_series for update;
  if not found then
    raise exception 'unknown_series';
  end if;
  if v_row.deleted_at is not null then
    raise exception 'already_deleted';
  end if;

  if nullif(p_replacement, '') is not null then
    select * into v_to from md_series where id = p_replacement;
    -- шилжүүлэх кино нь сайтад гарсан, тоглодог байх ёстой
    if not found or v_to.id = p_series or v_to.deleted_at is not null or v_to.hidden
       or not (coalesce(v_to.hls, false) or coalesce(array_length(v_to.ep_durations, 1), 0) > 0) then
      raise exception 'bad_replacement';
    end if;

    -- Төлсөн хүмүүс (шинэ киног аль хэдийн эзэмшдэгийг нь хөндөхгүй — давхардахгүй)
    with moved as (
      update md_purchases g set series_id = p_replacement
       where g.series_id = p_series and g.status = 'confirmed'
         and not exists (select 1 from md_purchases t
                          where t.user_id = g.user_id and t.series_id = p_replacement
                            and t.status = 'confirmed')
      returning g.id
    )
    select coalesce(array_agg(id), '{}') into v_confirmed from moved;

    -- Төлөгдөж буй захиалга: мөнгө нь орвол шинэ кино нээгдэнэ
    with moved as (
      update md_purchases g set series_id = p_replacement
       where g.series_id = p_series and g.status = 'pending'
         and not exists (select 1 from md_purchases t
                          where t.user_id = g.user_id and t.series_id = p_replacement
                            and t.status in ('pending', 'confirmed'))
      returning g.id
    )
    select coalesce(array_agg(id), '{}') into v_pending from moved;

    -- /u/ линкүүд (QPay, бот, админы линк) — нээхэд шинэ кино
    with moved as (
      update md_access_links set series_id = p_replacement
       where series_id = p_series
      returning token
    )
    select coalesce(array_agg(token), '{}') into v_links from moved;

    select count(*) into v_left from md_purchases
     where series_id = p_series and status in ('confirmed', 'pending');
  end if;

  update md_series
     set hidden = true, deleted_at = now(), replaced_by = nullif(p_replacement, '')
   where id = p_series;
  insert into md_series_moves (series_id, replacement, purchase_ids, link_tokens)
  values (p_series, nullif(p_replacement, ''), v_confirmed || v_pending, v_links);

  return jsonb_build_object(
    'ok', true,
    'buyers', coalesce(array_length(v_confirmed, 1), 0),
    'pending', coalesce(array_length(v_pending, 1), 0),
    'links', coalesce(array_length(v_links, 1), 0),
    'left', v_left
  );
end;
$$;
revoke all on function public.md_admin_delete_series(text, text) from public, anon;
grant execute on function public.md_admin_delete_series(text, text) to authenticated;

-- Сэргээх: кино буцаж гарна, шилжүүлсэн бүхэн буцна (бичлэг нь устаагүй бол)
create or replace function public.md_admin_restore_series(p_series text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_row md_series;
  v_move md_series_moves;
  v_moved boolean;
  v_back integer := 0;
  v_links integer := 0;
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  select * into v_row from md_series where id = p_series for update;
  if not found or v_row.deleted_at is null then
    raise exception 'not_deleted';
  end if;
  if v_row.purged_at is not null then
    raise exception 'purged';
  end if;

  select * into v_move from md_series_moves
   where series_id = p_series and undone_at is null
   order by id desc limit 1;
  v_moved := found;
  if v_moved and v_move.replacement is not null then
    update md_purchases g set series_id = p_series
     where g.id = any(v_move.purchase_ids) and g.series_id = v_move.replacement
       and not exists (select 1 from md_purchases t
                        where t.user_id = g.user_id and t.series_id = p_series
                          and t.status = g.status);
    get diagnostics v_back = row_count;
    update md_access_links set series_id = p_series
     where token = any(v_move.link_tokens) and series_id = v_move.replacement;
    get diagnostics v_links = row_count;
  end if;
  if v_moved then
    update md_series_moves set undone_at = now() where id = v_move.id;
  end if;

  update md_series set hidden = false, deleted_at = null, replaced_by = null where id = p_series;
  return jsonb_build_object('ok', true, 'purchases', v_back, 'links', v_links);
end;
$$;
revoke all on function public.md_admin_restore_series(text) from public, anon;
grant execute on function public.md_admin_restore_series(text) to authenticated;

-- Бичлэгийн файлыг бүрмөсөн устгасны тэмдэг (functions/api/admin/purge.js-ийн дараа)
create or replace function public.md_admin_mark_purged(p_series text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  update md_series set purged_at = now() where id = p_series and deleted_at is not null;
  if not found then
    raise exception 'not_deleted';
  end if;
end;
$$;
revoke all on function public.md_admin_mark_purged(text) from public, anon;
grant execute on function public.md_admin_mark_purged(text) to authenticated;

notify pgrst, 'reload schema';

-- Ботын линк устгасан кинонд хэзээ ч үүсэхгүй (2026-09-28): кино устгагдаж
-- шилжсэн бол (replaced_by) шинэ кинонд үүснэ; шилжүүлэлтгүй устгасан бол үүсэхгүй.
create or replace function public.md_bot_movie_link(p_secret text, p_series text, p_note text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_token text;
  v_series text := p_series;
  v_next text;
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  for hop in 1..5 loop
    select replaced_by into v_next from md_series where id = v_series and deleted_at is not null;
    exit when v_next is null;
    v_series := v_next;
  end loop;
  if p_note is null or length(p_note) < 4
     or not exists (select 1 from md_series where id = v_series and deleted_at is null and not hidden) then
    return null;
  end if;
  select token into v_token from md_access_links where note = p_note and not revoked limit 1;
  if v_token is not null then
    return v_token;
  end if;
  v_token := replace(gen_random_uuid()::text, '-', '');
  insert into md_access_links (token, series_id, max_claims, note, expires_at)
  values (v_token, v_series, 1, p_note, now() + interval '30 days');
  return v_token;
end;
$$;
revoke all on function public.md_bot_movie_link(text, text, text) from public;
grant execute on function public.md_bot_movie_link(text, text, text) to anon, authenticated;

notify pgrst, 'reload schema';

-- Автомат линк 7 хоног (эзэн 2026-09-28): бүртгэлгүй хүнд чатаар/QPay-ээр өгсөн
-- линк 7 хоногийн дараа устана — удаан байх хэрэггүй, өгөгдөл эзэлдэг. Үзэх эрх нь
-- (md_purchases мөр) хэвээр: линк устахад зөвхөн шинэ төхөөрөмжөөр нээх боломж хаагдана.
-- Админы гараар үүсгэсэн линкэнд хүрэхгүй.
create or replace function public.md_bot_movie_link(p_secret text, p_series text, p_note text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_token text;
  v_series text := p_series;
  v_next text;
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  -- хугацаа нь дууссан автомат линкүүдийг цэвэрлэнэ (бот, баримт, шилжүүлэг, сайтын QPay)
  delete from md_access_links
   where (note like 'bot:%' or note like 'receipt:%' or note like 'transfer:%')
     and expires_at < now();
  delete from md_access_links l
   where l.note = 'QPay' and l.created_at < now() - interval '7 days'
     and exists (select 1 from md_purchases p where p.id = l.purchase_id and p.status = 'confirmed'
                  and coalesce(p.decided_at, p.created_at) < now() - interval '7 days');
  for hop in 1..5 loop
    select replaced_by into v_next from md_series where id = v_series and deleted_at is not null;
    exit when v_next is null;
    v_series := v_next;
  end loop;
  if p_note is null or length(p_note) < 4
     or not exists (select 1 from md_series where id = v_series and deleted_at is null and not hidden) then
    return null;
  end if;
  select token into v_token from md_access_links where note = p_note and not revoked limit 1;
  if v_token is not null then
    return v_token;
  end if;
  v_token := replace(gen_random_uuid()::text, '-', '');
  insert into md_access_links (token, series_id, max_claims, note, expires_at)
  values (v_token, v_series, 1, p_note, now() + interval '7 days');
  return v_token;
end;
$$;
revoke all on function public.md_bot_movie_link(text, text, text) from public;
grant execute on function public.md_bot_movie_link(text, text, text) to anon, authenticated;

-- өмнө нь 30 хоногоор үүссэн автомат линкүүд: 7 хоног болгоно
update md_access_links set expires_at = least(expires_at, created_at + interval '7 days')
 where note like 'bot:%' or note like 'receipt:%' or note like 'transfer:%';

notify pgrst, 'reload schema';

-- Ботын линкээр нээгдсэн ҮЗЭХ ЭРХ ч 7 хоног (эзэн 2026-09-28: «үзэх эрх ч үлдэх
-- хэрэггүй — бүхэл 7 хоногт үзчихсэн байх»). Ботын линк (bot:/receipt:/transfer:)
-- нээгдэхэд худалдан авалтын мөр paid_via = 'bot7:<note>' гэж тэмдэглэгдэнэ; нээснээс
-- хойш 7 хоногийн дараа тэр мөр устана. Сайтын өөрийн худалдан авалт, админы
-- гараар өгсөн линкэнд хүрэхгүй.
CREATE OR REPLACE FUNCTION public.md_claim_access(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_link md_access_links%rowtype;
begin
  if auth.uid() is null then
    raise exception 'not_signed_in';
  end if;

  select * into v_link from md_access_links where token = p_token for update;
  if v_link.token is null then raise exception 'bad_link'; end if;
  if v_link.revoked then raise exception 'revoked'; end if;
  if v_link.expires_at is not null and v_link.expires_at < now() then
    raise exception 'expired';
  end if;

  -- Профайл байхгүй бол үүсгэнэ (утасны дугааргүй байж болно)
  insert into md_profiles (id) values (auth.uid()) on conflict (id) do nothing;

  -- Аль хэдийн энэ эрхтэй бол дахин тоолохгүй (нэг хүн дахин нээхэд)
  if v_link.series_id is not null
     and exists (select 1 from md_purchases
                 where user_id = auth.uid() and series_id = v_link.series_id
                   and status = 'confirmed') then
    return jsonb_build_object('ok', true, 'series_id', v_link.series_id, 'repeat', true);
  end if;

  if v_link.purchase_id is not null
     and not exists (select 1 from md_purchases
                      where id = v_link.purchase_id and status = 'confirmed') then
    raise exception 'not_paid_yet';
  end if;

  if v_link.claims >= v_link.max_claims then
    raise exception 'used_up';
  end if;

  if v_link.series_id is not null then
    insert into md_purchases (user_id, series_id, price, amount, status, decided_at, paid_via)
    values (auth.uid(), v_link.series_id, 0, 0, 'confirmed', now(),
            case when v_link.purchase_id is not null then 'link:' || v_link.purchase_id
                 -- Messenger ботын линк: эрх нь 7 хоног (md__bot_prune)
                 when v_link.note like 'bot:%' or v_link.note like 'receipt:%' or v_link.note like 'transfer:%'
                   then left('bot7:' || v_link.note, 60)
                 else null end)
    on conflict do nothing;
  end if;

  if v_link.plan_days is not null then
    update md_profiles
       set vip_until = greatest(coalesce(vip_until, now()), now())
                       + (v_link.plan_days || ' days')::interval
     where id = auth.uid();
  end if;

  update md_access_links set claims = claims + 1 where token = p_token;

  return jsonb_build_object('ok', true, 'series_id', v_link.series_id,
                            'plan_days', v_link.plan_days);
end;
$function$;

-- Цэвэрлэгээ: 7 хоног болсон ботын эрх, хугацаа дууссан автомат линкүүд
create or replace function public.md__bot_prune()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_access integer;
  v_links integer;
  v_qpay integer;
begin
  delete from md_purchases
   where paid_via like 'bot7:%' and coalesce(decided_at, created_at) < now() - interval '7 days';
  get diagnostics v_access = row_count;
  delete from md_access_links
   where (note like 'bot:%' or note like 'receipt:%' or note like 'transfer:%') and expires_at < now();
  get diagnostics v_links = row_count;
  delete from md_access_links l
   where l.note = 'QPay' and l.created_at < now() - interval '7 days'
     and exists (select 1 from md_purchases p where p.id = l.purchase_id and p.status = 'confirmed'
                  and coalesce(p.decided_at, p.created_at) < now() - interval '7 days');
  get diagnostics v_qpay = row_count;
  return jsonb_build_object('access', v_access, 'links', v_links, 'qpay_links', v_qpay);
end;
$$;
revoke all on function public.md__bot_prune() from public, anon, authenticated;

-- Бот цаг тутам дууддаг (нууц үгтэй)
create or replace function public.md_bot_prune(p_secret text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  return public.md__bot_prune();
end;
$$;
revoke all on function public.md_bot_prune(text) from public;
grant execute on function public.md_bot_prune(text) to anon, authenticated;

notify pgrst, 'reload schema';

-- Админы «бүртгэлгүй хүнд» линк ч 7 хоног (эзэн 2026-09-28: «угаас төлбөр төлсөн
-- хүмүүст л явуулдаг»): ШИНЭЭР үүсгэх линк 7 хоногийн дараа устана, түүгээр нээгдсэн
-- эрх нээснээс 7 хоногийн дараа хаагдана. Хуучин (хугацаагүй) линкүүд хэвээр.
CREATE OR REPLACE FUNCTION public.md_create_links(p_series text, p_count integer DEFAULT 1, p_max_claims integer DEFAULT 1, p_note text DEFAULT ''::text)
 RETURNS SETOF text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  i integer;
  v_token text;
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  if p_count < 1 or p_count > 50 then
    raise exception 'bad_count';
  end if;
  for i in 1..p_count loop
    -- pgcrypto өөр схемд байдаг тул суурь функцээр богино санамсаргүй токен үүсгэнэ
    v_token := substr(md5(random()::text || clock_timestamp()::text || i::text), 1, 10);
    insert into md_access_links (token, series_id, max_claims, note, expires_at)
    values (v_token, p_series, greatest(1, p_max_claims), p_note, now() + interval '7 days');
    return next v_token;
  end loop;
end;
$function$;

-- Нээхэд: хугацаатай, QPay-ийн биш линк (бот ба шинэ админы линк) → эрх 7 хоног
CREATE OR REPLACE FUNCTION public.md_claim_access(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_link md_access_links%rowtype;
begin
  if auth.uid() is null then
    raise exception 'not_signed_in';
  end if;

  select * into v_link from md_access_links where token = p_token for update;
  if v_link.token is null then raise exception 'bad_link'; end if;
  if v_link.revoked then raise exception 'revoked'; end if;
  if v_link.expires_at is not null and v_link.expires_at < now() then
    raise exception 'expired';
  end if;

  -- Профайл байхгүй бол үүсгэнэ (утасны дугааргүй байж болно)
  insert into md_profiles (id) values (auth.uid()) on conflict (id) do nothing;

  -- Аль хэдийн энэ эрхтэй бол дахин тоолохгүй (нэг хүн дахин нээхэд)
  if v_link.series_id is not null
     and exists (select 1 from md_purchases
                 where user_id = auth.uid() and series_id = v_link.series_id
                   and status = 'confirmed') then
    return jsonb_build_object('ok', true, 'series_id', v_link.series_id, 'repeat', true);
  end if;

  if v_link.purchase_id is not null
     and not exists (select 1 from md_purchases
                      where id = v_link.purchase_id and status = 'confirmed') then
    raise exception 'not_paid_yet';
  end if;

  if v_link.claims >= v_link.max_claims then
    raise exception 'used_up';
  end if;

  if v_link.series_id is not null then
    insert into md_purchases (user_id, series_id, price, amount, status, decided_at, paid_via)
    values (auth.uid(), v_link.series_id, 0, 0, 'confirmed', now(),
            case when v_link.purchase_id is not null then 'link:' || v_link.purchase_id
                 -- 7 хоногийн линк (Messenger бот, шинэ админы линк): эрх нь 7 хоног (md__bot_prune)
                 when v_link.expires_at is not null
                   then left('bot7:' || coalesce(nullif(v_link.note, ''), 'admin'), 60)
                 else null end)
    on conflict do nothing;
  end if;

  if v_link.plan_days is not null then
    update md_profiles
       set vip_until = greatest(coalesce(vip_until, now()), now())
                       + (v_link.plan_days || ' days')::interval
     where id = auth.uid();
  end if;

  update md_access_links set claims = claims + 1 where token = p_token;

  return jsonb_build_object('ok', true, 'series_id', v_link.series_id,
                            'plan_days', v_link.plan_days);
end;
$function$;

-- Цэвэрлэгээ: хугацаа нь дууссан бүх 7 хоногийн линк (бот ба шинэ админы)
create or replace function public.md__bot_prune()
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_access integer;
  v_links integer;
  v_qpay integer;
begin
  delete from md_purchases
   where paid_via like 'bot7:%' and coalesce(decided_at, created_at) < now() - interval '7 days';
  get diagnostics v_access = row_count;
  delete from md_access_links
   where purchase_id is null and expires_at is not null and expires_at < now();
  get diagnostics v_links = row_count;
  delete from md_access_links l
   where l.note = 'QPay' and l.created_at < now() - interval '7 days'
     and exists (select 1 from md_purchases p where p.id = l.purchase_id and p.status = 'confirmed'
                  and coalesce(p.decided_at, p.created_at) < now() - interval '7 days');
  get diagnostics v_qpay = row_count;
  return jsonb_build_object('access', v_access, 'links', v_links, 'qpay_links', v_qpay);
end;
$$;
revoke all on function public.md__bot_prune() from public, anon, authenticated;

notify pgrst, 'reload schema';

-- Автомат линк 7 хоног (эзэн 2026-09-28): бүртгэлгүй хүнд чатаар/QPay-ээр өгсөн
-- линк 7 хоногийн дараа устана — удаан байх хэрэггүй, өгөгдөл эзэлдэг. Үзэх эрх нь
-- (md_purchases мөр) хэвээр: линк устахад зөвхөн шинэ төхөөрөмжөөр нээх боломж хаагдана.
-- Админы гараар үүсгэсэн линкэнд хүрэхгүй.
create or replace function public.md_bot_movie_link(p_secret text, p_series text, p_note text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_token text;
  v_series text := p_series;
  v_next text;
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  -- хугацаа нь дууссан 7 хоногийн линк, эрхийг цэвэрлэнэ (md__bot_prune)
  perform public.md__bot_prune();
  for hop in 1..5 loop
    select replaced_by into v_next from md_series where id = v_series and deleted_at is not null;
    exit when v_next is null;
    v_series := v_next;
  end loop;
  if p_note is null or length(p_note) < 4
     or not exists (select 1 from md_series where id = v_series and deleted_at is null and not hidden) then
    return null;
  end if;
  select token into v_token from md_access_links where note = p_note and not revoked limit 1;
  if v_token is not null then
    return v_token;
  end if;
  v_token := replace(gen_random_uuid()::text, '-', '');
  insert into md_access_links (token, series_id, max_claims, note, expires_at)
  values (v_token, v_series, 1, p_note, now() + interval '7 days');
  return v_token;
end;
$$;
revoke all on function public.md_bot_movie_link(text, text, text) from public;
grant execute on function public.md_bot_movie_link(text, text, text) to anon, authenticated;


notify pgrst, 'reload schema';


-- ============================================================
-- 2026-10-21 (эзэн): сайтыг 2 ангилалд хуваана — «AI кино», «Эротик кино».
-- Сарын эрх ангилал тус бүрд (11,900₮/сар) эсвэл бүх кинонд (15,900₮/сар),
-- 3 ба 6 сарын хямдралтай багцтай. Хуучин m1/m3 эрхтэй хүмүүс (vip_until)
-- «бүх кино» эрхтэйгээ хэвээр үлдэнэ.
-- ============================================================

-- 1) Кино бүр нэг ангилалтай. Шинэ кино: ангилал нь «18+» бол эротик, бусад нь AI
--    (add-series/deploy ангилал илгээдэггүй тул trigger тавина; админ сольж болно).
alter table public.md_series add column if not exists category text not null default 'ai';
alter table public.md_series drop constraint if exists md_series_category_chk;
alter table public.md_series add constraint md_series_category_chk check (category in ('ai', 'erotic'));
update public.md_series set category = 'erotic' where genre ilike '%18+%' and category <> 'erotic';

create or replace function public.md_series_default_category()
returns trigger
language plpgsql
as $$
begin
  if tg_op = 'INSERT' and new.genre ilike '%18+%' then
    new.category := 'erotic';
  end if;
  return new;
end;
$$;
drop trigger if exists md_series_default_category on public.md_series;
create trigger md_series_default_category before insert on public.md_series
  for each row execute function public.md_series_default_category();

-- 2) Ангиллын сарын эрх (vip_until = бүх кино, хуучнаараа)
alter table public.md_profiles add column if not exists vip_ai_until timestamptz;
alter table public.md_profiles add column if not exists vip_erotic_until timestamptz;

-- Шинэ профайл хэзээ ч эрхтэй «төрдөггүй» (клиент эдгээр баганыг бичих эрхгүй ч давхар хамгаалалт)
create or replace function public.md_owner_is_admin()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  new.is_admin := coalesce(new.phone = '91300737', false);
  new.vip_until := null;
  new.vip_ai_until := null;
  new.vip_erotic_until := null;
  return new;
end;
$$;

-- 3) Багцууд: scope = ai | erotic | all
alter table public.md_plans add column if not exists scope text not null default 'all';
insert into public.md_plans (code, label, days, price, sort_order, scope, active) values
  ('ai1',  'AI кино · 1 сар',      30, 11900, 11, 'ai',     true),
  ('ai3',  'AI кино · 3 сар',      90, 29900, 12, 'ai',     true),
  ('ai6',  'AI кино · 6 сар',     180, 49900, 13, 'ai',     true),
  ('er1',  'Эротик кино · 1 сар',  30, 11900, 21, 'erotic', true),
  ('er3',  'Эротик кино · 3 сар',  90, 29900, 22, 'erotic', true),
  ('er6',  'Эротик кино · 6 сар', 180, 49900, 23, 'erotic', true),
  ('all1', 'Бүх кино · 1 сар',     30, 15900, 31, 'all',    true),
  ('all3', 'Бүх кино · 3 сар',     90, 39900, 32, 'all',    true),
  ('all6', 'Бүх кино · 6 сар',    180, 66900, 33, 'all',    true)
on conflict (code) do update
  set label = excluded.label, days = excluded.days, price = excluded.price,
      sort_order = excluded.sort_order, scope = excluded.scope, active = true;
-- Хуучин багцууд шинээр зарагдахгүй (өмнө нь авсан эрх vip_until-ээр хүчинтэй хэвээр)
update public.md_plans set active = false where code in ('m1', 'm3');

-- 4) Нэг газар: багцын scope-оор зөв баганыг сунгана (идэвхтэй бол үргэлжлүүлнэ)
create or replace function public.md__extend_vip(p_user uuid, p_plan text, p_days integer)
returns void
language plpgsql
security definer
set search_path = public
as $$
declare
  v_scope text;
  v_add interval := (p_days || ' days')::interval;
begin
  select scope into v_scope from md_plans where code = p_plan;
  v_scope := coalesce(v_scope, 'all');
  if v_scope = 'ai' then
    update md_profiles set vip_ai_until = greatest(coalesce(vip_ai_until, now()), now()) + v_add where id = p_user;
  elsif v_scope = 'erotic' then
    update md_profiles set vip_erotic_until = greatest(coalesce(vip_erotic_until, now()), now()) + v_add where id = p_user;
  else
    update md_profiles set vip_until = greatest(coalesce(vip_until, now()), now()) + v_add where id = p_user;
  end if;
end;
$$;
revoke all on function public.md__extend_vip(uuid, text, integer) from public, anon, authenticated;

-- 5) Бүх төлбөрийн зам (QPay, банк, админ) эндээр дамждаг — сарын эрхийг scope-оор олгоно
create or replace function public.md__grant_purchase(p_id bigint, p_via text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid;
  v_p md_purchases%rowtype;
  v_target uuid;
begin
  select user_id into v_user from md_purchases where id = p_id;
  if v_user is null then return 'not_found'; end if;
  perform 1 from md_profiles where id = v_user for update;

  select * into v_p from md_purchases where id = p_id for update;
  if v_p.id is null then return 'not_found'; end if;
  if v_p.status = 'confirmed' then return 'already_confirmed'; end if;

  select merged_into into v_target from md_profiles where id = v_p.user_id;
  if v_target is not null and coalesce(v_p.kind, 'movie') = 'movie' then
    if exists (select 1 from md_purchases
                where user_id = v_target and series_id = v_p.series_id
                  and status = 'confirmed') then
      return 'already_owned';
    end if;
    update md_purchases set status = 'rejected', decided_at = now()
     where user_id = v_target and series_id = v_p.series_id and status = 'pending'
       and id <> p_id;
    update md_purchases set user_id = v_target where id = p_id;
    v_p.user_id := v_target;
  end if;

  if coalesce(v_p.kind, 'movie') = 'movie' and exists (
       select 1 from md_purchases
        where user_id = v_p.user_id and series_id = v_p.series_id
          and status = 'confirmed' and id <> p_id) then
    return 'already_owned';
  end if;

  update md_purchases
     set status = 'confirmed', decided_at = now(), paid_via = p_via
   where id = p_id;

  if v_p.kind = 'sub' and v_p.plan_days is not null then
    perform public.md__extend_vip(v_p.user_id, v_p.plan_code, v_p.plan_days);
  end if;
  return 'granted';
end;
$$;
revoke all on function public.md__grant_purchase(bigint, text) from public, anon, authenticated;

-- 6) Админ: киноны ангиллыг солих
create or replace function public.md_set_category(p_id text, p_category text)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if not public.md_is_admin() then raise exception 'not_admin'; end if;
  if p_category not in ('ai', 'erotic') then raise exception 'bad_category'; end if;
  update md_series set category = p_category where id = p_id;
end;
$$;
grant execute on function public.md_set_category(text, text) to authenticated;

-- 7) Өөр багц сонгоход хуучин ТӨЛӨГДӨӨГҮЙ сарын эрхийн захиалгыг цуцалж шинийг үүсгэнэ.
--    Өмнө нь «already_pending» гээд QPay хуучин захиалгыг (жишээ нь AI 3 сар) төлүүлдэг байсан —
--    одоо 9 багц тул «Эротик 1 сар» дарсан хүн буруу багц төлөх эрсдэлтэй байв.
create or replace function public.md_request_subscription(p_plan text)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_price integer;
  v_days integer;
  v_id bigint;
  v_old record;
begin
  if auth.uid() is null then
    raise exception 'not_signed_in';
  end if;
  if public.md__is_guest() then
    raise exception 'register_required';
  end if;

  select price, days into v_price, v_days
    from md_plans where code = p_plan and active;
  if v_price is null then
    raise exception 'unknown_plan';
  end if;

  select id, plan_code into v_old from md_purchases
   where user_id = auth.uid() and kind = 'sub' and status = 'pending'
   order by created_at desc limit 1;
  if v_old.id is not null then
    if v_old.plan_code = p_plan then
      return v_old.id; -- ижил багц: хуучин захиалга (QPay хуудас нь хэвээр)
    end if;
    update md_purchases set status = 'rejected', decided_at = now()
     where user_id = auth.uid() and kind = 'sub' and status = 'pending';
  end if;

  insert into md_purchases (user_id, series_id, price, amount, kind, plan_code, plan_days)
  values (auth.uid(), null, v_price, v_price, 'sub', p_plan, v_days)
  returning id into v_id;

  return v_id;
end;
$$;
grant execute on function public.md_request_subscription(text) to authenticated;

notify pgrst, 'reload schema';


-- ============================================================
-- 2026-10-21 (эзэн): НЭГ КИНОНЫ эрх 3 хоног («7 хоног» → «3 хоног болгы»).
-- Худалдан авалт баталгаажих мөчөөс 3 хоног. Үүнээс өмнө авсан кинонууд
-- (expires_at хоосон) хязгааргүй хэвээр — тэд «хязгааргүй» гэж төлсөн.
-- Хугацаа дууссан мөр «expired» болж, тэр киног дахин худалдаж авч болно.
-- ============================================================
alter table public.md_purchases add column if not exists expires_at timestamptz;
alter table public.md_purchases drop constraint if exists md_purchases_status_check;
alter table public.md_purchases add constraint md_purchases_status_check
  check (status in ('pending', 'confirmed', 'rejected', 'expired'));

create or replace function public.md_purchases_movie_expiry()
returns trigger
language plpgsql
as $$
begin
  if new.status = 'confirmed' and coalesce(new.kind, 'movie') = 'movie' and new.expires_at is null
     and (tg_op = 'INSERT' or old.status is distinct from 'confirmed') then
    new.expires_at := coalesce(new.decided_at, now()) + interval '3 days';
  end if;
  return new;
end;
$$;
drop trigger if exists md_purchases_movie_expiry on public.md_purchases;
create trigger md_purchases_movie_expiry before insert or update on public.md_purchases
  for each row execute function public.md_purchases_movie_expiry();

create or replace function public.md__expire_movies(p_user uuid, p_series text)
returns void
language sql
security definer
set search_path = public
as $$
  update md_purchases set status = 'expired'
   where user_id = p_user and series_id = p_series and status = 'confirmed'
     and coalesce(kind, 'movie') = 'movie' and expires_at is not null and expires_at < now();
$$;
revoke all on function public.md__expire_movies(uuid, text) from public, anon, authenticated;

create or replace function public.md_request_purchase(p_series text)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_price integer;
  v_id bigint;
begin
  if auth.uid() is null then
    raise exception 'not_signed_in';
  end if;

  select price into v_price from md_series where id = p_series;
  if v_price is null then
    raise exception 'unknown_series';
  end if;
  if v_price <= 0 then
    raise exception 'free_series';
  end if;

  -- Зочинд профайл байхгүй (md_purchases.user_id → md_profiles). Утасгүй үүсгэнэ.
  -- (2026-10-22: 3 хоногийн засвар энэ мөрийг алдсан → зочин «foreign key» алдаа авч байсан)
  insert into md_profiles (id) values (auth.uid()) on conflict (id) do nothing;

  perform public.md__expire_movies(auth.uid(), p_series); -- 3 хоног өнгөрсөн бол дахин авна
  if exists (select 1 from md_purchases
             where user_id = auth.uid() and series_id = p_series and status = 'confirmed') then
    raise exception 'already_owned';
  end if;
  if exists (select 1 from md_purchases
             where user_id = auth.uid() and series_id = p_series and status = 'pending') then
    raise exception 'already_pending';
  end if;
  -- Спам хамгаалалт
  if (select count(*) from md_purchases where user_id = auth.uid() and status = 'pending') >= 10 then
    raise exception 'too_many_pending';
  end if;

  -- Өвөрмөц дүн онооно: зарласан үнээс 1..N төгрөг ХАСНА (нэмэхгүй — хэрэглэгч
  -- зарласнаас илүү төлөх ёсгүй). Хүлээгдэж буй бусад захиалгатай давхцахгүй.
  declare
    v_max_off integer := least(99, greatest(1, floor(v_price * 0.03)::integer));
    v_amount integer := null;
    v_off integer;
  begin
    for v_off in
      select g from generate_series(1, v_max_off) g order by random()
    loop
      if not exists (
        select 1 from md_purchases
        where amount = v_price - v_off
          and status = 'pending'
          and created_at > now() - interval '48 hours'
      ) then
        v_amount := v_price - v_off;
        exit;
      end if;
    end loop;
    if v_amount is null then v_amount := v_price; end if;

    insert into md_purchases (user_id, series_id, price, amount)
    values (auth.uid(), p_series, v_price, v_amount)
    returning id into v_id;
  end;

  return v_id;
end;
$$;

create or replace function public.md__grant_purchase(p_id bigint, p_via text)
returns text
language plpgsql
security definer
set search_path = public
as $$
declare
  v_user uuid;
  v_p md_purchases%rowtype;
  v_target uuid;
begin
  select user_id into v_user from md_purchases where id = p_id;
  if v_user is null then return 'not_found'; end if;
  perform 1 from md_profiles where id = v_user for update;

  select * into v_p from md_purchases where id = p_id for update;
  if v_p.id is null then return 'not_found'; end if;
  if v_p.status = 'confirmed' then return 'already_confirmed'; end if;

  select merged_into into v_target from md_profiles where id = v_p.user_id;
  -- 3 хоног өнгөрсөн нэг киноны эрх дахин авахад саад болохгүй (2026-10-21)
  if coalesce(v_p.kind, 'movie') = 'movie' then
    perform public.md__expire_movies(v_p.user_id, v_p.series_id);
    if v_target is not null then perform public.md__expire_movies(v_target, v_p.series_id); end if;
  end if;
  if v_target is not null and coalesce(v_p.kind, 'movie') = 'movie' then
    if exists (select 1 from md_purchases
                where user_id = v_target and series_id = v_p.series_id
                  and status = 'confirmed') then
      return 'already_owned';
    end if;
    update md_purchases set status = 'rejected', decided_at = now()
     where user_id = v_target and series_id = v_p.series_id and status = 'pending'
       and id <> p_id;
    update md_purchases set user_id = v_target where id = p_id;
    v_p.user_id := v_target;
  end if;

  if coalesce(v_p.kind, 'movie') = 'movie' and exists (
       select 1 from md_purchases
        where user_id = v_p.user_id and series_id = v_p.series_id
          and status = 'confirmed' and id <> p_id) then
    return 'already_owned';
  end if;

  update md_purchases
     set status = 'confirmed', decided_at = now(), paid_via = p_via
   where id = p_id;

  if v_p.kind = 'sub' and v_p.plan_days is not null then
    perform public.md__extend_vip(v_p.user_id, v_p.plan_code, v_p.plan_days);
  end if;
  return 'granted';
end;
$$;
revoke all on function public.md__grant_purchase(bigint, text) from public, anon, authenticated;

CREATE OR REPLACE FUNCTION public.md_claim_access(p_token text)
 RETURNS jsonb
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_link md_access_links%rowtype;
begin
  if auth.uid() is null then
    raise exception 'not_signed_in';
  end if;

  select * into v_link from md_access_links where token = p_token for update;
  if v_link.token is null then raise exception 'bad_link'; end if;
  if v_link.revoked then raise exception 'revoked'; end if;
  if v_link.expires_at is not null and v_link.expires_at < now() then
    raise exception 'expired';
  end if;

  -- Профайл байхгүй бол үүсгэнэ (утасны дугааргүй байж болно)
  insert into md_profiles (id) values (auth.uid()) on conflict (id) do nothing;

  -- 3 хоног өнгөрсөн эрх «эзэмшиж байна» гэж тооцогдохгүй (2026-10-21)
  if v_link.series_id is not null then perform public.md__expire_movies(auth.uid(), v_link.series_id); end if;
  -- Аль хэдийн энэ эрхтэй бол дахин тоолохгүй (нэг хүн дахин нээхэд)
  if v_link.series_id is not null
     and exists (select 1 from md_purchases
                 where user_id = auth.uid() and series_id = v_link.series_id
                   and status = 'confirmed') then
    return jsonb_build_object('ok', true, 'series_id', v_link.series_id, 'repeat', true);
  end if;

  if v_link.purchase_id is not null
     and not exists (select 1 from md_purchases
                      where id = v_link.purchase_id and status = 'confirmed') then
    raise exception 'not_paid_yet';
  end if;

  if v_link.claims >= v_link.max_claims then
    raise exception 'used_up';
  end if;

  if v_link.series_id is not null then
    insert into md_purchases (user_id, series_id, price, amount, status, decided_at, paid_via)
    values (auth.uid(), v_link.series_id, 0, 0, 'confirmed', now(),
            case when v_link.purchase_id is not null then 'link:' || v_link.purchase_id
                 -- 7 хоногийн линк (Messenger бот, шинэ админы линк): эрх нь 7 хоног (md__bot_prune)
                 when v_link.expires_at is not null
                   then left('bot7:' || coalesce(nullif(v_link.note, ''), 'admin'), 60)
                 else null end)
    on conflict do nothing;
  end if;

  if v_link.plan_days is not null then
    update md_profiles
       set vip_until = greatest(coalesce(vip_until, now()), now())
                       + (v_link.plan_days || ' days')::interval
     where id = auth.uid();
  end if;

  update md_access_links set claims = claims + 1 where token = p_token;

  return jsonb_build_object('ok', true, 'series_id', v_link.series_id,
                            'plan_days', v_link.plan_days);
end;
$function$;

notify pgrst, 'reload schema';

-- ===== 2026-10-22 =====
-- Нэг кино захиалах: зочинд ч нээлттэй, дүн = зарласан үнэ (2026-10-22: 10-21-ний 3 хоногийн засвар
-- хуучин хувилбар дээр суурилж «өвөрмөц дүн» (3,752₮) болон зочны профайлыг алдсаныг засав)
create or replace function public.md_request_purchase(p_series text)
returns bigint
language plpgsql
security definer
set search_path = public
as $$
declare
  v_price integer;
  v_id bigint;
begin
  if auth.uid() is null then
    raise exception 'not_signed_in';
  end if;

  select price into v_price from md_series where id = p_series;
  if v_price is null then
    raise exception 'unknown_series';
  end if;
  if v_price <= 0 then
    raise exception 'free_series';
  end if;

  -- Зочинд профайл байхгүй (md_purchases.user_id → md_profiles). Утасгүй үүсгэнэ.
  insert into md_profiles (id) values (auth.uid()) on conflict (id) do nothing;

  perform public.md__expire_movies(auth.uid(), p_series); -- 3 хоног өнгөрсөн бол дахин авна
  if exists (select 1 from md_purchases
             where user_id = auth.uid() and series_id = p_series and status = 'confirmed') then
    raise exception 'already_owned';
  end if;
  if exists (select 1 from md_purchases
             where user_id = auth.uid() and series_id = p_series and status = 'pending') then
    raise exception 'already_pending';
  end if;
  -- Спам хамгаалалт
  if (select count(*) from md_purchases where user_id = auth.uid() and status = 'pending') >= 10 then
    raise exception 'too_many_pending';
  end if;

  insert into md_purchases (user_id, series_id, price, amount)
  values (auth.uid(), p_series, v_price, v_price)
  returning id into v_id;

  return v_id;
end;
$$;

-- 2026-10-22 эзэн: «бүгд ижил — 2 төхөөрөмж, 7 хоногийн дотор нээх, нээснээс хойш 3 хоног»

-- (live pg_get_functiondef-ээс эхэлсэн; өөрчлөлт нь зөвхөн тоо)

CREATE OR REPLACE FUNCTION public.md_bot_movie_link(p_secret text, p_series text, p_note text)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_token text;
  v_series text := p_series;
  v_next text;
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  -- хугацаа нь дууссан 7 хоногийн линк, эрхийг цэвэрлэнэ (md__bot_prune)
  perform public.md__bot_prune();
  for hop in 1..5 loop
    select replaced_by into v_next from md_series where id = v_series and deleted_at is not null;
    exit when v_next is null;
    v_series := v_next;
  end loop;
  if p_note is null or length(p_note) < 4
     or not exists (select 1 from md_series where id = v_series and deleted_at is null and not hidden) then
    return null;
  end if;
  select token into v_token from md_access_links where note = p_note and not revoked limit 1;
  if v_token is not null then
    return v_token;
  end if;
  v_token := replace(gen_random_uuid()::text, '-', '');
  insert into md_access_links (token, series_id, max_claims, note, expires_at)
  values (v_token, v_series, 2, p_note, now() + interval '7 days');
  return v_token;
end;
$function$;


CREATE OR REPLACE FUNCTION public.md_create_pay_link(p_secret text, p_purchase bigint)
 RETURNS text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  v_p md_purchases%rowtype;
  v_token text;
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  select * into v_p from md_purchases where id = p_purchase;
  if v_p.id is null or coalesce(v_p.kind, 'movie') <> 'movie' then
    return null;
  end if;
  -- Байгаа линкийг дахин ашиглахдаа хугацааг нь сунгана (хуучин захиалгаа
  -- удаан хугацааны дараа төлсөн ч буцах хуудас «хугацаа дууссан» болохгүй)
  update md_access_links set expires_at = now() + interval '7 days'
   where purchase_id = p_purchase and not revoked
  returning token into v_token;
  if v_token is not null then return v_token; end if;
  v_token := replace(gen_random_uuid()::text, '-', '');
  insert into md_access_links (token, series_id, max_claims, note, expires_at, purchase_id)
  values (v_token, v_p.series_id, 2, 'QPay', now() + interval '7 days', p_purchase);
  return v_token;
end;
$function$;


CREATE OR REPLACE FUNCTION public.md_create_links(p_series text, p_count integer DEFAULT 1, p_max_claims integer DEFAULT 2, p_note text DEFAULT ''::text)
 RETURNS SETOF text
 LANGUAGE plpgsql
 SECURITY DEFINER
 SET search_path TO 'public'
AS $function$
declare
  i integer;
  v_token text;
begin
  if not public.md_is_admin() then
    raise exception 'not_admin';
  end if;
  if p_count < 1 or p_count > 50 then
    raise exception 'bad_count';
  end if;
  for i in 1..p_count loop
    -- pgcrypto өөр схемд байдаг тул суурь функцээр богино санамсаргүй токен үүсгэнэ
    v_token := substr(md5(random()::text || clock_timestamp()::text || i::text), 1, 10);
    insert into md_access_links (token, series_id, max_claims, note, expires_at)
    values (v_token, p_series, greatest(1, p_max_claims), p_note, now() + interval '7 days');
    return next v_token;
  end loop;
end;
$function$;


update md_access_links set max_claims = 2
 where max_claims = 1 and not revoked and (expires_at is null or expires_at > now())
   and (note like 'bot:%' or note like 'transfer:%' or note like 'receipt:%');

update md_access_links set expires_at = created_at + interval '7 days'
 where note = 'QPay' and expires_at > created_at + interval '7 days';

-- 2026-10-22 (эзэн): сайтын сарын эрхийг ДАНСААР шилжүүлээд баримтаа чатаар илгээсэн хүн
-- (сайт дээр захиалгагүй байж болно) — бот утасны дугаарыг нь асууж, энэ функцээр эрхийг нээнэ.
-- Нууц үгээр (md__secret_ok) хамгаалагдсан; нэг баримтад (p_note) нэг л удаа.
--   1) тэр дугаарын хүлээгдэж буй сарын эрхийн захиалга (дүн нь таарах) байвал — түүнийг батална
--   2) эс бөгөөс дүнгээр багцыг олно; AI/эротик хоёулаа таарвал киноных нь ангилал, мэдэхгүй бол эротик
-- Хариу: {"ok":true,"plan":"er1","until":"..."} эсвэл {"ok":false,"error":"phone_not_found"|"no_plan"|...}
create or replace function public.md_bot_grant_vip(
  p_secret text, p_phone text, p_amount integer, p_series text, p_note text)
returns jsonb
language plpgsql
security definer
set search_path = public
as $$
declare
  v_phone text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 8);
  v_user uuid;
  v_id bigint;
  v_plan md_plans%rowtype;
  v_scope text;
  v_until timestamptz;
  v_via text := 'bottransfer:' || coalesce(p_note, '');
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  if length(v_phone) <> 8 or p_amount is null or p_amount <= 0 or length(coalesce(p_note, '')) < 4 then
    return jsonb_build_object('ok', false, 'error', 'bad_input');
  end if;
  select id into v_user from md_profiles where phone = v_phone;
  if v_user is null then
    return jsonb_build_object('ok', false, 'error', 'phone_not_found');
  end if;
  -- энэ баримтаар аль хэдийн нээсэн бол дахин нээхгүй
  select id, plan_code into v_id, v_plan.code from md_purchases where paid_via = v_via limit 1;
  if v_id is not null then
    return jsonb_build_object('ok', false, 'error', 'already', 'plan', v_plan.code);
  end if;

  -- 1) тэр хүний хүлээгдэж буй сарын эрхийн захиалга, дүн нь таарвал
  select id into v_id from md_purchases
   where user_id = v_user and kind = 'sub' and status = 'pending'
     and abs(price - p_amount) <= price * 0.03
   order by created_at desc limit 1;

  if v_id is null then
    -- 2) дүнгээр багц
    select category into v_scope from md_series where id = p_series;
    select * into v_plan from md_plans
     where active and abs(price - p_amount) <= price * 0.03
     order by (scope = case when v_scope = 'ai' then 'ai' else 'erotic' end) desc, (scope = 'all') desc
     limit 1;
    if v_plan.code is null then
      return jsonb_build_object('ok', false, 'error', 'no_plan');
    end if;
    insert into md_purchases (user_id, series_id, price, amount, kind, plan_code, plan_days)
    values (v_user, null, v_plan.price, p_amount, 'sub', v_plan.code, v_plan.days)
    returning id into v_id;
  end if;

  perform public.md__grant_purchase(v_id, v_via);
  select p.plan_code, pl.scope into v_plan.code, v_scope
    from md_purchases p left join md_plans pl on pl.code = p.plan_code where p.id = v_id;
  select case when v_scope = 'ai' then vip_ai_until when v_scope = 'erotic' then vip_erotic_until else vip_until end
    into v_until from md_profiles where id = v_user;
  return jsonb_build_object('ok', true, 'plan', v_plan.code, 'scope', coalesce(v_scope, 'all'), 'until', v_until);
end;
$$;

revoke all on function public.md_bot_grant_vip(text, text, integer, text, text) from public;
grant execute on function public.md_bot_grant_vip(text, text, integer, text, text) to anon, authenticated;

-- 2026-12-08: нууц үгээ мартсан хүнд Messenger-ийн бот шинэ нууц үг өгнө (эзэн: «тэг хий»).
-- Бот зөвхөн ӨӨРӨӨ тухайн Messenger хүнтэй холбосон бүртгэлийн нууц үгийг сольж чадна:
--   * p_phone — бот тэр хүний сарын эрхийг нээхдээ авсан дугаар (бот баталгаажуулсан), эсвэл
--   * p_psid  — сайтын худалдан авалтын paid_via-д тэр хүний PSID бичигдсэн бүртгэл
--               ('bottransfer:<page>:<psid>:…', 'bot7:…:<page>:<psid>:…').
-- Зөвхөн утасны бүртгэл (<8 орон>@minidram.app), админ биш. Нэг бүртгэлд 24 цагт 3-аас илүүгүй.

create table if not exists public.md_bot_pw_resets (
  id bigserial primary key,
  user_id uuid not null,
  psid text not null,
  at timestamptz not null default now()
);
alter table public.md_bot_pw_resets enable row level security;
revoke all on public.md_bot_pw_resets from anon, authenticated;

create or replace function public.md_bot_reset_password(
  p_secret text, p_psid text, p_phone text, p_password text
) returns jsonb
language plpgsql security definer set search_path = public, extensions
as $$
declare
  v_psid text := regexp_replace(coalesce(p_psid, ''), '\D', '', 'g');
  v_phone text := right(regexp_replace(coalesce(p_phone, ''), '\D', '', 'g'), 8);
  v_user uuid;
  v_email text;
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  if length(v_psid) < 10 or coalesce(p_password, '') !~ '^[0-9]{6,12}$' then
    return jsonb_build_object('ok', false, 'error', 'bad_input');
  end if;

  if length(v_phone) = 8 then
    select id into v_user from auth.users where email = v_phone || '@minidram.app';
  else
    select p.user_id into v_user from md_purchases p
     where p.user_id is not null
       and (p.paid_via like 'bottransfer:%:' || v_psid || ':%' or p.paid_via like 'bot7:%:' || v_psid || ':%')
     order by p.created_at desc limit 1;
  end if;
  if v_user is null then
    return jsonb_build_object('ok', false, 'error', 'not_linked');
  end if;

  select email into v_email from auth.users where id = v_user;
  if v_email is null or v_email !~ '^[0-9]{8}@minidram\.app$' then
    return jsonb_build_object('ok', false, 'error', 'not_phone_account');
  end if;
  if exists (select 1 from md_profiles where id = v_user and is_admin) then
    return jsonb_build_object('ok', false, 'error', 'not_phone_account');
  end if;
  if (select count(*) from md_bot_pw_resets where user_id = v_user and at > now() - interval '24 hours') >= 3 then
    return jsonb_build_object('ok', false, 'error', 'too_many');
  end if;

  update auth.users
     set encrypted_password = extensions.crypt(p_password, extensions.gen_salt('bf')),
         updated_at = now()
   where id = v_user;
  insert into md_bot_pw_resets (user_id, psid) values (v_user, v_psid);
  return jsonb_build_object('ok', true, 'phone', split_part(v_email, '@', 1));
end;
$$;

revoke all on function public.md_bot_reset_password(text, text, text, text) from public;
grant execute on function public.md_bot_reset_password(text, text, text, text) to anon, authenticated;
-- 2026-12-12: the bot's /report shows the site's own QPay (Byl) money for a day,
-- per movie, next to the money that came through the chats. Read-only, secret-checked
-- like the other md_bot_* doors. «expired» rows were paid too (a movie's days ran out).
create or replace function public.md_bot_day_revenue(p_secret text, p_from timestamptz, p_to timestamptz)
returns table(series_id text, title text, kind text, n bigint, amount bigint)
language plpgsql
security definer
set search_path to 'public'
as $function$
begin
  if not public.md__secret_ok(p_secret) then
    raise exception 'bad_secret';
  end if;
  return query
    select p.series_id, coalesce(s.title, pl.label, p.plan_code, '—'), coalesce(p.kind, 'movie'),
           count(*), sum(coalesce(p.amount, p.price))::bigint
      from md_purchases p
      left join md_series s on s.id = p.series_id
      left join md_plans pl on pl.code = p.plan_code
     where p.paid_via = 'byl'
       and p.status in ('confirmed', 'expired')
       and coalesce(p.pay_at, p.decided_at, p.created_at) >= p_from
       and coalesce(p.pay_at, p.decided_at, p.created_at) < p_to
     group by 1, 2, 3
     order by 5 desc;
end;
$function$;
revoke all on function public.md_bot_day_revenue(text, timestamptz, timestamptz) from public;
grant execute on function public.md_bot_day_revenue(text, timestamptz, timestamptz) to anon, authenticated;
