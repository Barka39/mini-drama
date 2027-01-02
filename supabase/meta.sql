alter table public.md_first_entry add column if not exists agent text, add column if not exists browser_id text, add column if not exists click_id text, add column if not exists sent_at timestamptz;
create or replace function public.md_save_entry() returns trigger language plpgsql
security definer set search_path = pg_catalog as $$
declare tag text; b text; c text;
begin
 tag := current_setting('request.headers',true)::jsonb->>'x-client-info';
 b:=split_part(tag,':',5); c:=split_part(tag,':',6);
 if split_part(tag,':',1)='md' and split_part(tag,':',2) in ('meta','fb','chat','web')
 and split_part(tag,':',3) ~ '^[a-zA-Z0-9_-]{1,70}$' and split_part(tag,':',4) ~ '^(-|[0-9]{5,25})$' then
 if (new.series_id in ('series-261231-1553','series-261231-1623','series-270101-1616') or new.plan_code in ('all1','ai1')) is not true
 or b !~ '^fb\.1\.[0-9]{13}\.[0-9]{1,20}$' then b:=null; end if;
 if b is null or c !~ '^fb\.1\.[0-9]{13}\.[a-zA-Z0-9_-]{5,500}$' then c:=null; end if;
 insert into public.md_first_entry(purchase_id,channel,landing,ad_id,browser_id,click_id,agent)
 values(new.id,split_part(tag,':',2),split_part(tag,':',3),nullif(split_part(tag,':',4),'-'),b,c,case when b is not null then left(current_setting('request.headers',true)::jsonb->>'user-agent',512) end) on conflict do nothing;
 end if;
 return new;
exception when others then raise warning 'entry tracking failed %', SQLSTATE; return new;
end $$;
create or replace function public.md_ad_report(p_secret text,p_day date) returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
begin
 if public.md__secret_ok(p_secret) is not true then raise exception 'denied'; end if;
 return (select coalesce(jsonb_agg(x),'[]') from (
 select f.landing,f.channel,case when p.kind='sub' then 'sub' when f.landing=p.series_id then 'direct' else 'other' end kind,
 sum(coalesce(p.amount,p.price)) total,count(*) n from public.md_purchases p join public.md_first_entry f on f.purchase_id=p.id
 where p.status in ('confirmed','expired') and p.paid_via='byl'
 and (coalesce(p.pay_at,p.decided_at,p.created_at) at time zone 'Asia/Ulaanbaatar')::date=p_day group by 1,2,3) x);
end $$;
create or replace function public.md_meta_queue(p_secret text,p_done bigint[]) returns jsonb language plpgsql security definer set search_path=pg_catalog as $$
begin
 if public.md__secret_ok(p_secret) is not true then raise exception 'denied'; end if;
 update public.md_first_entry set sent_at=now(),agent=null,browser_id=null,click_id=null where purchase_id=any(p_done) and browser_id is not null;
 update public.md_first_entry f set agent=null,browser_id=null, click_id=null from public.md_purchases p
 where f.purchase_id=p.id and f.browser_id is not null and p.created_at<now()-interval '6 days';
 return (select coalesce(jsonb_agg(x),'[]') from (
 select p.id, f.agent, f.browser_id,f.click_id,extract(epoch from coalesce(p.pay_at,p.decided_at))::bigint t,coalesce(p.amount,p.price) amount
 from public.md_first_entry f join public.md_purchases p on p.id=f.purchase_id
 where length(f.agent)>0 and f.browser_id is not null and f.sent_at is null and p.status='confirmed' and p.paid_via='byl' and coalesce(p.amount,p.price)>0
 and coalesce(p.pay_at,p.decided_at) between now()-interval '6 days' and now()
 order by p.id limit 30) x);
end $$;
revoke all on function public.md_meta_queue(text,bigint[]),public.md_ad_report(text,date) from public;
grant execute on function public.md_meta_queue(text,bigint[]),public.md_ad_report(text,date) to anon;

