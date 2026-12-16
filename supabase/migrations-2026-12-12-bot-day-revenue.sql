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
