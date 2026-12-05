-- X-Burguer Entregas — esquema inicial para Supabase
-- Este arquivo espelha a estrutura usada no projeto dedicado da X-Burguer.

begin;

create table if not exists public.app_settings (
  user_id uuid primary key references auth.users(id) on delete cascade,
  store_name text not null default 'X-Burguer Entregas',
  default_fee numeric(10,2) not null default 0 check (default_fee >= 0),
  next_delivery_code bigint not null default 1 check (next_delivery_code > 0),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table if not exists public.couriers (
  user_id uuid not null references auth.users(id) on delete cascade,
  id text not null,
  name text not null,
  phone text not null default '',
  fee numeric(10,2) not null default 0 check (fee >= 0),
  active boolean not null default true,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (user_id, id)
);

create table if not exists public.deliveries (
  user_id uuid not null references auth.users(id) on delete cascade,
  id text not null,
  code bigint not null check (code > 0),
  client text not null default '',
  phone text not null default '',
  address text not null default '',
  reference text not null default '',
  courier_id text null,
  fee numeric(10,2) not null default 0 check (fee >= 0),
  order_value numeric(12,2) not null default 0 check (order_value >= 0),
  payment text not null check (payment in ('Dinheiro','PIX','Cartão','Pago online')),
  change_for numeric(12,2) null check (change_for is null or change_for >= 0),
  notes text not null default '',
  status text not null default 'Aguardando' check (status in ('Aguardando','Entregue','Cancelada')),
  payment_confirmed_at timestamptz null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (user_id, id),
  unique (user_id, code)
);

-- courier_id é mantido como referência histórica em texto de propósito.
-- Assim, remover/inativar um entregador não apaga nem bloqueia entregas antigas.

create table if not exists public.daily_closings (
  user_id uuid not null references auth.users(id) on delete cascade,
  date date not null,
  closed_at timestamptz null,
  reopened_at timestamptz null,
  details_v2 jsonb null,
  delivery_snapshot_v1 jsonb null,
  legacy_payload jsonb null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  primary key (user_id, date)
);

-- Revisão pequena por usuário para que a aplicação verifique mudanças sem
-- baixar o histórico completo a cada reconciliação.
create table if not exists public.sync_state (
  user_id uuid primary key references auth.users(id) on delete cascade,
  revision bigint not null default 1 check (revision > 0),
  changed_at timestamptz not null default now()
);

insert into public.sync_state(user_id)
select id from auth.users
on conflict (user_id) do nothing;

create index if not exists deliveries_user_created_idx
  on public.deliveries (user_id, created_at desc);
create index if not exists deliveries_user_courier_idx
  on public.deliveries (user_id, courier_id);

create or replace function public.xb_set_updated_at()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
begin
  new.updated_at = now();
  return new;
end;
$$;

drop trigger if exists app_settings_set_updated_at on public.app_settings;
create trigger app_settings_set_updated_at
before update on public.app_settings
for each row execute function public.xb_set_updated_at();

drop trigger if exists couriers_set_updated_at on public.couriers;
create trigger couriers_set_updated_at
before update on public.couriers
for each row execute function public.xb_set_updated_at();

drop trigger if exists deliveries_set_updated_at on public.deliveries;
create trigger deliveries_set_updated_at
before update on public.deliveries
for each row execute function public.xb_set_updated_at();

drop trigger if exists daily_closings_set_updated_at on public.daily_closings;
create trigger daily_closings_set_updated_at
before update on public.daily_closings
for each row execute function public.xb_set_updated_at();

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
  foreach target_table in array array['app_settings', 'couriers', 'deliveries', 'daily_closings'] loop
    execute pg_catalog.format('drop trigger if exists %I on public.%I', target_table || '_bump_sync_revision', target_table);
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

-- Proteção de integridade das taxas.
-- Taxas personalizadas positivas continuam permitidas, mas um entregador com taxa
-- padrão positiva nunca pode receber acidentalmente R$ 0,00. Ao trocar o entregador,
-- se a taxa ainda for a do anterior, o banco assume automaticamente a taxa do novo.
create or replace function public.xb_guard_delivery_fee()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
declare
  courier_default_fee numeric;
begin
  if new.fee is null then
    new.fee := 0;
  end if;

  if new.courier_id is null then
    if new.fee < 0 then
      raise exception 'delivery fee cannot be negative';
    end if;
    return new;
  end if;

  select c.fee
    into courier_default_fee
  from public.couriers c
  where c.user_id = new.user_id
    and c.id = new.courier_id;

  if not found then
    -- Entregas antigas podem manter a referência histórica de um entregador já
    -- removido. Porém uma nova entrega, ou troca para um ID inexistente, é bloqueada.
    if tg_op = 'INSERT' or (tg_op = 'UPDATE' and new.courier_id is distinct from old.courier_id) then
      raise exception 'courier does not exist for this user';
    end if;
    if new.fee < 0 then
      raise exception 'delivery fee cannot be negative';
    end if;
    return new;
  end if;

  if tg_op = 'UPDATE' and new.courier_id is distinct from old.courier_id then
    if new.fee is null or new.fee <= 0 or new.fee = old.fee then
      new.fee := courier_default_fee;
    end if;
  elsif courier_default_fee > 0 and new.fee <= 0 then
    new.fee := courier_default_fee;
  end if;

  if new.fee < 0 then
    raise exception 'delivery fee cannot be negative';
  end if;

  return new;
end;
$$;

drop trigger if exists deliveries_guard_fee on public.deliveries;
create trigger deliveries_guard_fee
before insert or update of courier_id, fee on public.deliveries
for each row execute function public.xb_guard_delivery_fee();

-- Mantém o estado do pagamento coerente mesmo se um aparelho antigo enviar dados.
-- Pago online nasce confirmado, pedido entregue sempre tem confirmação e troco só
-- pode existir em pagamento em dinheiro.
create or replace function public.xb_guard_delivery_state()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
begin
  if new.payment <> 'Dinheiro' then
    new.change_for := null;
  end if;

  if new.payment = 'Pago online' and new.payment_confirmed_at is null then
    new.payment_confirmed_at := coalesce(new.created_at, now());
  elsif new.status = 'Entregue' and new.payment_confirmed_at is null then
    new.payment_confirmed_at := now();
  elsif new.status = 'Aguardando' and new.payment <> 'Pago online' then
    new.payment_confirmed_at := null;
  end if;

  return new;
end;
$$;

drop trigger if exists deliveries_guard_state on public.deliveries;
create trigger deliveries_guard_state
before insert or update of status, payment, payment_confirmed_at, change_for on public.deliveries
for each row execute function public.xb_guard_delivery_state();

-- Reserva números de pedido de forma atômica entre todos os aparelhos do mesmo usuário.
-- Também se recupera automaticamente caso o contador fique atrás do maior código já salvo.
create or replace function public.xb_next_delivery_code()
returns bigint
language plpgsql
security invoker
set search_path = public
as $$
declare
  current_user_id uuid := auth.uid();
  reserved_code bigint;
begin
  if current_user_id is null then
    raise exception 'Usuário não autenticado';
  end if;

  insert into public.app_settings (user_id, next_delivery_code)
  values (
    current_user_id,
    greatest(
      1,
      coalesce((select max(code) + 1 from public.deliveries where user_id = current_user_id), 1)
    )
  )
  on conflict (user_id) do nothing;

  update public.app_settings
     set next_delivery_code = greatest(
       next_delivery_code,
       coalesce((select max(code) + 1 from public.deliveries where user_id = current_user_id), 1)
     ) + 1
   where user_id = current_user_id
   returning next_delivery_code - 1 into reserved_code;

  if reserved_code is null then
    raise exception 'Não foi possível reservar o número do pedido';
  end if;

  return reserved_code;
end;
$$;

alter table public.app_settings enable row level security;
alter table public.couriers enable row level security;
alter table public.deliveries enable row level security;
alter table public.daily_closings enable row level security;
alter table public.sync_state enable row level security;

revoke all on table public.sync_state from public, anon, authenticated;
grant select on table public.sync_state to authenticated;

drop policy if exists app_settings_owner_all on public.app_settings;
create policy app_settings_owner_all on public.app_settings
for all to authenticated
using (user_id = (select auth.uid()))
with check (user_id = (select auth.uid()));

drop policy if exists couriers_owner_all on public.couriers;
create policy couriers_owner_all on public.couriers
for all to authenticated
using (user_id = (select auth.uid()))
with check (user_id = (select auth.uid()));

drop policy if exists deliveries_owner_all on public.deliveries;
create policy deliveries_owner_all on public.deliveries
for all to authenticated
using (user_id = (select auth.uid()))
with check (user_id = (select auth.uid()));

drop policy if exists daily_closings_owner_all on public.daily_closings;
create policy daily_closings_owner_all on public.daily_closings
for all to authenticated
using (user_id = (select auth.uid()))
with check (user_id = (select auth.uid()));

drop policy if exists sync_state_owner_select on public.sync_state;
create policy sync_state_owner_select on public.sync_state
for select to authenticated
using (user_id = (select auth.uid()));

grant select, insert, update, delete on public.app_settings to authenticated;
grant select, insert, update, delete on public.couriers to authenticated;
grant select, insert, update, delete on public.deliveries to authenticated;
grant select, insert, update, delete on public.daily_closings to authenticated;
grant execute on function public.xb_next_delivery_code() to authenticated;

do $$
begin
  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'app_settings'
  ) then
    alter publication supabase_realtime add table public.app_settings;
  end if;

  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'couriers'
  ) then
    alter publication supabase_realtime add table public.couriers;
  end if;

  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'deliveries'
  ) then
    alter publication supabase_realtime add table public.deliveries;
  end if;

  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'daily_closings'
  ) then
    alter publication supabase_realtime add table public.daily_closings;
  end if;

  if not exists (
    select 1 from pg_publication_tables
    where pubname = 'supabase_realtime' and schemaname = 'public' and tablename = 'sync_state'
  ) then
    alter publication supabase_realtime add table public.sync_state;
  end if;
end $$;

commit;
