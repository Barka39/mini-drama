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
