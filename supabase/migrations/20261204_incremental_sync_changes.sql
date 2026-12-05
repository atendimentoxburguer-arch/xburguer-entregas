-- Mantém um diário pequeno de alterações para que cada aparelho baixe apenas
-- os registros alterados, em vez de todo o histórico de entregas.

begin;

alter table public.sync_state
  add column if not exists change_floor_revision bigint not null default 0
  check (change_floor_revision >= 0);

-- O diário começa vazio. Aparelhos que já estavam sincronizados antes desta
-- migração fazem uma única conferência completa antes de usar deltas.
update public.sync_state
set change_floor_revision = revision
where change_floor_revision = 0;

create table if not exists public.sync_changes (
  change_id bigint generated always as identity primary key,
  user_id uuid not null references auth.users(id) on delete cascade,
  revision bigint not null,
  table_name text not null check (table_name in ('app_settings', 'couriers', 'deliveries', 'daily_closings')),
  record_id text not null,
  operation text not null check (operation in ('upsert', 'delete')),
  changed_at timestamptz not null default pg_catalog.clock_timestamp()
);

create index if not exists sync_changes_user_revision_idx
  on public.sync_changes (user_id, revision, change_id);
create index if not exists sync_changes_user_change_id_idx
  on public.sync_changes (user_id, change_id desc);

alter table public.sync_changes enable row level security;
revoke all on table public.sync_changes from public, anon, authenticated;

create or replace function public.xb_prune_sync_changes(p_user_id uuid)
returns void
language plpgsql
security definer
set search_path = ''
as $$
declare
  pruned_through bigint;
begin
  if p_user_id is null then
    return;
  end if;

  with overflow as (
    select change_id
    from public.sync_changes
    where user_id = p_user_id
    order by change_id desc
    offset 20000
  ), removed as (
    delete from public.sync_changes as changes
    using overflow
    where changes.change_id = overflow.change_id
    returning changes.revision
  )
  select max(revision) into pruned_through from removed;

  if pruned_through is not null then
    update public.sync_state
    set change_floor_revision = greatest(change_floor_revision, pruned_through)
    where user_id = p_user_id;
  end if;
end;
$$;

revoke all on function public.xb_prune_sync_changes(uuid) from public, anon, authenticated;

create or replace function public.xb_bump_sync_revision()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
declare
  key_column text;
  key_expression text;
  old_key_expression text;
  same_key_expression text;
  rows_added bigint;
  inserted_count bigint := 0;
  current_revision bigint;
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

  -- Tombstones já têm sua própria recuperação; mudanças nas tabelas usadas
  -- pela tela são registradas pelo identificador, sem copiar payloads.
  if tg_table_name in ('app_settings', 'couriers', 'deliveries', 'daily_closings') then
    key_column := case when tg_table_name = 'daily_closings' then 'date' else 'id' end;
    key_expression := case
      when tg_table_name = 'app_settings' then '''settings'''
      else pg_catalog.format('n.%I::text', key_column)
    end;
    old_key_expression := case
      when tg_table_name = 'app_settings' then '''settings'''
      else pg_catalog.format('o.%I::text', key_column)
    end;
    same_key_expression := case
      when tg_table_name = 'app_settings' then 'n.user_id = o.user_id'
      else pg_catalog.format('n.user_id = o.user_id and n.%I = o.%I', key_column, key_column)
    end;

    if tg_op = 'INSERT' then
      execute pg_catalog.format(
        'insert into public.sync_changes(user_id, revision, table_name, record_id, operation) '
        'select n.user_id, s.revision, %L, %s, %L '
        'from new_rows n join public.sync_state s on s.user_id = n.user_id '
        'where exists (select 1 from auth.users owner where owner.id = n.user_id)',
        tg_table_name, key_expression, 'upsert'
      );
      get diagnostics rows_added = row_count;
      inserted_count := inserted_count + rows_added;
    elsif tg_op = 'UPDATE' then
      execute pg_catalog.format(
        'insert into public.sync_changes(user_id, revision, table_name, record_id, operation) '
        'select n.user_id, s.revision, %L, %s, %L '
        'from new_rows n join public.sync_state s on s.user_id = n.user_id '
        'where exists (select 1 from auth.users owner where owner.id = n.user_id)',
        tg_table_name, key_expression, 'upsert'
      );
      get diagnostics rows_added = row_count;
      inserted_count := inserted_count + rows_added;
      execute pg_catalog.format(
        'insert into public.sync_changes(user_id, revision, table_name, record_id, operation) '
        'select o.user_id, s.revision, %L, %s, %L '
        'from old_rows o join public.sync_state s on s.user_id = o.user_id '
        'where exists (select 1 from auth.users owner where owner.id = o.user_id) '
        'and not exists (select 1 from new_rows n where %s)',
        tg_table_name, old_key_expression, 'delete', same_key_expression
      );
      get diagnostics rows_added = row_count;
      inserted_count := inserted_count + rows_added;
    elsif tg_op = 'DELETE' then
      execute pg_catalog.format(
        'insert into public.sync_changes(user_id, revision, table_name, record_id, operation) '
        'select o.user_id, s.revision, %L, %s, %L '
        'from old_rows o join public.sync_state s on s.user_id = o.user_id '
        'where exists (select 1 from auth.users owner where owner.id = o.user_id)',
        tg_table_name, old_key_expression, 'delete'
      );
      get diagnostics rows_added = row_count;
      inserted_count := inserted_count + rows_added;
    end if;

    -- O aplicativo só altera dados do usuário autenticado. O limite mantém o
    -- diário perto de 20 mil chaves sem varrer esse índice a cada gravação.
    if inserted_count > 0 and auth.uid() is not null then
      select state.revision into current_revision
      from public.sync_state as state
      where state.user_id = auth.uid();
      if inserted_count > 2000 or mod(coalesce(current_revision, 0), 50) = 0 then
        perform public.xb_prune_sync_changes(auth.uid());
      end if;
    end if;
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

create or replace function public.xb_get_sync_delta(p_since_revision bigint)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  current_user_id uuid := auth.uid();
  current_revision bigint;
  change_floor bigint;
  change_count integer;
  settings_changed boolean;
  courier_upserts jsonb;
  courier_deletes jsonb;
  delivery_upserts jsonb;
  delivery_deletes jsonb;
  closing_upserts jsonb;
  closing_deletes jsonb;
begin
  if current_user_id is null then
    raise exception 'authentication required' using errcode = '42501';
  end if;

  select state.revision, state.change_floor_revision
  into current_revision, change_floor
  from public.sync_state as state
  where state.user_id = current_user_id;

  if not found then
    return pg_catalog.jsonb_build_object('reset_required', true, 'revision', 0);
  end if;

  if p_since_revision is null
    or p_since_revision < change_floor
    or p_since_revision > current_revision
  then
    return pg_catalog.jsonb_build_object('reset_required', true, 'revision', current_revision);
  end if;

  with latest_changes as (
    select distinct on (changes.table_name, changes.record_id)
      changes.table_name, changes.record_id, changes.operation
    from public.sync_changes as changes
    where changes.user_id = current_user_id
      and changes.revision > p_since_revision
    order by changes.table_name, changes.record_id, changes.revision desc, changes.change_id desc
  )
  select
    count(*)::integer,
    coalesce(bool_or(table_name = 'app_settings'), false),
    coalesce(jsonb_agg(record_id order by record_id) filter (where table_name = 'couriers' and operation = 'upsert'), '[]'::jsonb),
    coalesce(jsonb_agg(record_id order by record_id) filter (where table_name = 'couriers' and operation = 'delete'), '[]'::jsonb),
    coalesce(jsonb_agg(record_id order by record_id) filter (where table_name = 'deliveries' and operation = 'upsert'), '[]'::jsonb),
    coalesce(jsonb_agg(record_id order by record_id) filter (where table_name = 'deliveries' and operation = 'delete'), '[]'::jsonb),
    coalesce(jsonb_agg(record_id order by record_id) filter (where table_name = 'daily_closings' and operation = 'upsert'), '[]'::jsonb),
    coalesce(jsonb_agg(record_id order by record_id) filter (where table_name = 'daily_closings' and operation = 'delete'), '[]'::jsonb)
  into
    change_count, settings_changed,
    courier_upserts, courier_deletes,
    delivery_upserts, delivery_deletes,
    closing_upserts, closing_deletes
  from latest_changes;

  -- Grandes importações são mais eficientes e seguras com uma conferência única.
  if change_count > 2000 then
    return pg_catalog.jsonb_build_object('reset_required', true, 'revision', current_revision);
  end if;

  return pg_catalog.jsonb_build_object(
    'reset_required', false,
    'revision', current_revision,
    'settings_changed', settings_changed,
    'upserts', pg_catalog.jsonb_build_object(
      'couriers', courier_upserts,
      'deliveries', delivery_upserts,
      'daily_closings', closing_upserts
    ),
    'deletes', pg_catalog.jsonb_build_object(
      'couriers', courier_deletes,
      'deliveries', delivery_deletes,
      'daily_closings', closing_deletes
    )
  );
end;
$$;

revoke all on function public.xb_get_sync_delta(bigint) from public, anon, authenticated;
grant execute on function public.xb_get_sync_delta(bigint) to authenticated;

commit;
