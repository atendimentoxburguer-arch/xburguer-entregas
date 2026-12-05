-- Evita baixar todas as entregas em verificações periódicas sem alterações.
-- Cada mudança operacional incrementa uma revisão pequena por usuário.

begin;

create table if not exists public.sync_state (
  user_id uuid primary key references auth.users(id) on delete cascade,
  revision bigint not null default 1 check (revision > 0),
  changed_at timestamptz not null default now()
);

alter table public.sync_state enable row level security;
revoke all on table public.sync_state from public, anon, authenticated;
grant select on table public.sync_state to authenticated;

drop policy if exists sync_state_owner_select on public.sync_state;
create policy sync_state_owner_select on public.sync_state
for select to authenticated
using (user_id = (select auth.uid()));

-- Existing users start with a revision so their next check can be conditional.
insert into public.sync_state(user_id)
select id from auth.users
on conflict (user_id) do nothing;

create or replace function public.xb_bump_sync_revision()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  affected_user_id uuid;
begin
  if tg_op = 'DELETE' then
    affected_user_id := old.user_id;
  else
    affected_user_id := new.user_id;
  end if;

  -- Cascades de exclusão da conta não devem tentar recriar a revisão do usuário.
  if not exists (select 1 from auth.users where id = affected_user_id) then
    if tg_op = 'DELETE' then return old; end if;
    return new;
  end if;

  insert into public.sync_state as current_state(user_id, revision, changed_at)
  values (affected_user_id, 1, pg_catalog.clock_timestamp())
  on conflict (user_id) do update
    set revision = current_state.revision + 1,
        changed_at = excluded.changed_at;

  if tg_op = 'DELETE' then return old; end if;
  return new;
end;
$$;

revoke execute on function public.xb_bump_sync_revision() from public, anon, authenticated;

drop trigger if exists app_settings_bump_sync_revision on public.app_settings;
create trigger app_settings_bump_sync_revision
after insert or update or delete on public.app_settings
for each row execute function public.xb_bump_sync_revision();

drop trigger if exists couriers_bump_sync_revision on public.couriers;
create trigger couriers_bump_sync_revision
after insert or update or delete on public.couriers
for each row execute function public.xb_bump_sync_revision();

drop trigger if exists deliveries_bump_sync_revision on public.deliveries;
create trigger deliveries_bump_sync_revision
after insert or update or delete on public.deliveries
for each row execute function public.xb_bump_sync_revision();

drop trigger if exists daily_closings_bump_sync_revision on public.daily_closings;
create trigger daily_closings_bump_sync_revision
after insert or update or delete on public.daily_closings
for each row execute function public.xb_bump_sync_revision();

drop trigger if exists delivery_tombstones_bump_sync_revision on public.delivery_tombstones;
create trigger delivery_tombstones_bump_sync_revision
after insert or update or delete on public.delivery_tombstones
for each row execute function public.xb_bump_sync_revision();

do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'sync_state'
  ) then
    alter publication supabase_realtime add table public.sync_state;
  end if;
end $$;

commit;
