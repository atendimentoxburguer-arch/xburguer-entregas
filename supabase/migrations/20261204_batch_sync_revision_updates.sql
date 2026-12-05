-- Uma revisão só precisa indicar que houve alguma mudança no comando SQL.
-- Incrementá-la por linha gerava milhares de gravações e mensagens Realtime
-- ao importar/atualizar lotes de entregas.

begin;

create or replace function public.xb_bump_sync_revision()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  if tg_op = 'INSERT' then
    insert into public.sync_state as current_state(user_id, revision, changed_at)
    select affected.user_id, 1, pg_catalog.clock_timestamp()
    from (select distinct user_id from new_rows where user_id is not null) as affected
    where exists (select 1 from auth.users as owner where owner.id = affected.user_id)
    on conflict (user_id) do update
      set revision = current_state.revision + 1,
          changed_at = excluded.changed_at;
  elsif tg_op = 'UPDATE' then
    insert into public.sync_state as current_state(user_id, revision, changed_at)
    select affected.user_id, 1, pg_catalog.clock_timestamp()
    from (
      select user_id from new_rows where user_id is not null
      union
      select user_id from old_rows where user_id is not null
    ) as affected
    where exists (select 1 from auth.users as owner where owner.id = affected.user_id)
    on conflict (user_id) do update
      set revision = current_state.revision + 1,
          changed_at = excluded.changed_at;
  elsif tg_op = 'DELETE' then
    insert into public.sync_state as current_state(user_id, revision, changed_at)
    select affected.user_id, 1, pg_catalog.clock_timestamp()
    from (select distinct user_id from old_rows where user_id is not null) as affected
    where exists (select 1 from auth.users as owner where owner.id = affected.user_id)
    on conflict (user_id) do update
      set revision = current_state.revision + 1,
          changed_at = excluded.changed_at;
  end if;

  return null;
end;
$$;

revoke execute on function public.xb_bump_sync_revision() from public, anon, authenticated;

do $$
declare
  target_table text;
  operation text;
  trigger_name text;
  referencing_clause text;
begin
  foreach target_table in array array[
    'app_settings', 'couriers', 'deliveries', 'daily_closings', 'delivery_tombstones'
  ] loop
    execute pg_catalog.format(
      'drop trigger if exists %I on public.%I',
      target_table || '_bump_sync_revision', target_table
    );

    foreach operation in array array['insert', 'update', 'delete'] loop
      trigger_name := target_table || '_bump_sync_revision_' || operation;
      execute pg_catalog.format('drop trigger if exists %I on public.%I', trigger_name, target_table);

      if operation = 'insert' then
        referencing_clause := 'referencing new table as new_rows';
      elsif operation = 'update' then
        referencing_clause := 'referencing old table as old_rows new table as new_rows';
      else
        referencing_clause := 'referencing old table as old_rows';
      end if;

      execute pg_catalog.format(
        'create trigger %I after %s on public.%I %s for each statement execute function public.xb_bump_sync_revision()',
        trigger_name, operation, target_table, referencing_clause
      );
    end loop;
  end loop;
end;
$$;

-- Este índice nunca participa nas consultas remotas do aplicativo, que filtram
-- por usuário e ordenam por data. Removê-lo reduz armazenamento e custo de escrita.
drop index if exists public.deliveries_user_status_idx;

commit;
