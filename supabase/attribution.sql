create table if not exists public.md_first_entry (
 purchase_id bigint primary key references public.md_purchases(id) on delete cascade,
 channel text not null, landing text not null, ad_id text
);
alter table public.md_first_entry enable row level security;
revoke all on public.md_first_entry from public,anon,authenticated;
create or replace function public.md_save_entry() returns trigger language plpgsql
security definer set search_path = pg_catalog as $$
declare tag text;
begin
 tag := current_setting('request.headers',true)::jsonb->>'x-client-info';
 if tag ~ '^md:(meta|chat|fb|web):[a-zA-Z0-9_-]{1,70}:(-|[0-9]{5,25})$' then
 insert into public.md_first_entry values(new.id,split_part(tag,':',2),split_part(tag,':',3),nullif(split_part(tag,':',4),'-')) on conflict do nothing;
 end if;
 return new;
exception when others then
 raise warning 'entry tracking failed %', SQLSTATE;
 return new;
end $$;
revoke all on function public.md_save_entry() from public,anon,authenticated;
create or replace trigger md_save_entry after insert on public.md_purchases
for each row when (new.status='pending') execute function public.md_save_entry();
