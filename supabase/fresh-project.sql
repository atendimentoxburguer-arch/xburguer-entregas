-- X-Burguer Entregas - projeto Supabase novo e vazio
-- Consolidado do schema atual e das migrações mantidas no repositório.
-- Execute uma vez no SQL Editor do projeto novo. Não execute no projeto atual.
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


-- Fonte: supabase/migrations/20260912_guard_closing_metric_consistency.sql
-- Protege somas e quantidades salvas nos fechamentos.
-- Totais monetários ficam com 2 casas e são derivados dos detalhamentos.

create or replace function public.xb_guard_closing_details()
returns trigger
language plpgsql
security invoker
set search_path = public
as $$
declare
  payments jsonb;
  couriers jsonb;
  total_value numeric := 0;
  total_count integer := 0;
  total_fees numeric := 0;
  cancelled_count integer := 0;
  cancelled_fees numeric := 0;
begin
  if new.details_v2 is null or jsonb_typeof(new.details_v2) <> 'object' then
    return new;
  end if;

  if jsonb_typeof(new.details_v2->'payments') = 'array' then
    select coalesce(jsonb_agg(
      case when jsonb_typeof(item->'value') = 'number'
        then jsonb_set(item, '{value}', to_jsonb(round((item->>'value')::numeric, 2)), true)
        else item end
    ), '[]'::jsonb)
    into payments
    from jsonb_array_elements(new.details_v2->'payments') item;

    new.details_v2 := jsonb_set(new.details_v2, '{payments}', payments, true);
    select coalesce(sum(round((item->>'value')::numeric, 2)), 0),
           coalesce(sum(greatest(0, (item->>'count')::integer)), 0)
      into total_value, total_count
    from jsonb_array_elements(payments) item;

    new.details_v2 := jsonb_set(new.details_v2, '{totalOrderValue}', to_jsonb(round(total_value, 2)), true);
    new.details_v2 := jsonb_set(new.details_v2, '{totalDeliveries}', to_jsonb(total_count), true);
  elsif new.details_v2 ? 'totalOrderValue' then
    new.details_v2 := jsonb_set(new.details_v2, '{totalOrderValue}', to_jsonb(round(coalesce((new.details_v2->>'totalOrderValue')::numeric, 0), 2)), true);
  end if;

  if jsonb_typeof(new.details_v2->'couriers') = 'array' then
    select coalesce(jsonb_agg(
      jsonb_set(
        jsonb_set(item, '{fees}', to_jsonb(round(coalesce((item->>'fees')::numeric, 0), 2)), true),
        '{cancelledFees}', to_jsonb(round(coalesce((item->>'cancelledFees')::numeric, 0), 2)), true
      )
    ), '[]'::jsonb)
    into couriers
    from jsonb_array_elements(new.details_v2->'couriers') item;

    new.details_v2 := jsonb_set(new.details_v2, '{couriers}', couriers, true);
    select coalesce(sum(round((item->>'fees')::numeric, 2)), 0),
           coalesce(sum(greatest(0, (item->>'cancelled')::integer)), 0),
           coalesce(sum(round((item->>'cancelledFees')::numeric, 2)), 0)
      into total_fees, cancelled_count, cancelled_fees
    from jsonb_array_elements(couriers) item;

    new.details_v2 := jsonb_set(new.details_v2, '{totalFees}', to_jsonb(round(total_fees, 2)), true);
    new.details_v2 := jsonb_set(new.details_v2, '{cancelledDeliveries}', to_jsonb(cancelled_count), true);
    new.details_v2 := jsonb_set(new.details_v2, '{cancelledFees}', to_jsonb(round(cancelled_fees, 2)), true);
  end if;

  if new.details_v2 ? 'pending' then
    new.details_v2 := jsonb_set(new.details_v2, '{pending}', to_jsonb(greatest(0, floor(coalesce((new.details_v2->>'pending')::numeric, 0))::integer)), true);
  end if;

  return new;
end;
$$;

drop trigger if exists daily_closings_guard_details on public.daily_closings;
create trigger daily_closings_guard_details
before insert or update of details_v2 on public.daily_closings
for each row execute function public.xb_guard_closing_details();

update public.daily_closings
set details_v2 = details_v2
where details_v2 is not null;


-- Fonte: supabase/migrations/20260913_harden_closing_and_delivery_integrity_v2.sql
-- Integridade de fechamento e entregas - 13/09/2026
-- Aplicada no projeto de produção antes deste arquivo ser versionado.

create or replace function public.xb_closing_is_consistent(p_details jsonb, p_snapshot jsonb)
returns boolean
language plpgsql
security invoker
set search_path = public
as $$
declare
  delivered_count integer; cancelled_count integer; pending_count integer;
  total_value numeric; total_fees numeric; cancelled_fees numeric;
  payment_count integer; payment_value numeric;
  courier_delivered integer; courier_cancelled integer; courier_fees numeric; courier_cancelled_fees numeric;
  snapshot_delivered integer; snapshot_cancelled integer; snapshot_value numeric; snapshot_fees numeric;
begin
  if p_details is null or jsonb_typeof(p_details) <> 'object' then return false; end if;
  if jsonb_typeof(p_details->'payments') <> 'array' then return false; end if;
  if jsonb_typeof(p_details->'couriers') <> 'array' then return false; end if;
  if p_snapshot is null or jsonb_typeof(p_snapshot) <> 'array' then return false; end if;

  delivered_count := greatest(0, coalesce((p_details->>'totalDeliveries')::integer,0));
  cancelled_count := greatest(0, coalesce((p_details->>'cancelledDeliveries')::integer,0));
  pending_count := greatest(0, coalesce((p_details->>'pending')::integer,0));
  total_value := round(coalesce((p_details->>'totalOrderValue')::numeric,0),2);
  total_fees := round(coalesce((p_details->>'totalFees')::numeric,0),2);
  cancelled_fees := round(coalesce((p_details->>'cancelledFees')::numeric,0),2);
  if pending_count <> 0 then return false; end if;

  select coalesce(sum(greatest(0,(x->>'count')::integer)),0), round(coalesce(sum((x->>'value')::numeric),0),2)
    into payment_count,payment_value from jsonb_array_elements(p_details->'payments') x;
  select coalesce(sum(greatest(0,(x->>'count')::integer)),0),
         coalesce(sum(greatest(0,(x->>'cancelled')::integer)),0),
         round(coalesce(sum((x->>'fees')::numeric),0),2),
         round(coalesce(sum((x->>'cancelledFees')::numeric),0),2)
    into courier_delivered,courier_cancelled,courier_fees,courier_cancelled_fees
    from jsonb_array_elements(p_details->'couriers') x;
  select count(*) filter (where x->>'status'='Entregue'),
         count(*) filter (where x->>'status'='Cancelada'),
         round(coalesce(sum((x->>'orderValue')::numeric) filter (where x->>'status'='Entregue'),0),2),
         round(coalesce(sum((x->>'fee')::numeric) filter (where x->>'status' in ('Entregue','Cancelada')),0),2)
    into snapshot_delivered,snapshot_cancelled,snapshot_value,snapshot_fees
    from jsonb_array_elements(p_snapshot) x;

  return payment_count=delivered_count and payment_value=total_value
     and courier_delivered=delivered_count and courier_cancelled=cancelled_count
     and courier_fees=total_fees and courier_cancelled_fees=cancelled_fees
     and snapshot_delivered=delivered_count and snapshot_cancelled=cancelled_count
     and jsonb_array_length(p_snapshot)=delivered_count+cancelled_count
     and snapshot_value=total_value and snapshot_fees=total_fees;
exception when others then return false;
end;
$$;

create or replace function public.xb_lock_delivery_business_day()
returns trigger language plpgsql security invoker set search_path=public as $$
declare
  user_value uuid; old_day date; new_day date; old_key bigint; new_key bigint;
begin
  user_value := coalesce(new.user_id,old.user_id);
  if tg_op <> 'INSERT' then old_day := (old.created_at at time zone 'America/Sao_Paulo')::date; end if;
  if tg_op <> 'DELETE' then new_day := (new.created_at at time zone 'America/Sao_Paulo')::date; end if;
  if old_day is not null then old_key := hashtextextended(user_value::text||':'||old_day::text,0); end if;
  if new_day is not null then new_key := hashtextextended(user_value::text||':'||new_day::text,0); end if;
  if old_key is not null and new_key is not null and old_key <> new_key then
    perform pg_advisory_xact_lock(least(old_key,new_key)); perform pg_advisory_xact_lock(greatest(old_key,new_key));
  else
    perform pg_advisory_xact_lock(coalesce(new_key,old_key));
  end if;
  return coalesce(new,old);
end;
$$;

drop trigger if exists deliveries_lock_business_day on public.deliveries;
create trigger deliveries_lock_business_day before insert or update or delete on public.deliveries
for each row execute function public.xb_lock_delivery_business_day();

create or replace function public.xb_guard_delivery_state()
returns trigger language plpgsql security invoker set search_path=public as $$
begin
  if new.payment <> 'Dinheiro' then
    new.change_for := null;
  elsif new.change_for is not null and new.change_for < new.order_value then
    raise exception 'O valor para troco não pode ser menor que o valor do pedido';
  end if;
  if tg_op='INSERT' and new.order_value <= 0 then raise exception 'O valor do pedido precisa ser maior que zero'; end if;
  if tg_op='INSERT' and btrim(coalesce(new.address,''))='' then raise exception 'O endereço da entrega é obrigatório'; end if;
  if new.status='Entregue' and new.order_value <= 0 then raise exception 'Não é possível concluir uma entrega com valor de pedido zerado'; end if;
  if new.status='Entregue' and new.courier_id is null then raise exception 'Não é possível concluir uma entrega sem entregador'; end if;
  if new.payment='Pago online' and new.payment_confirmed_at is null then
    new.payment_confirmed_at := coalesce(new.created_at,now());
  elsif new.status='Entregue' and new.payment_confirmed_at is null then
    new.payment_confirmed_at := now();
  elsif new.status='Aguardando' and new.payment <> 'Pago online' then
    new.payment_confirmed_at := null;
  end if;
  return new;
end;
$$;

drop trigger if exists deliveries_guard_state on public.deliveries;
create trigger deliveries_guard_state before insert or update on public.deliveries
for each row execute function public.xb_guard_delivery_state();

drop trigger if exists deliveries_guard_fee on public.deliveries;
create trigger deliveries_guard_fee before insert or update on public.deliveries
for each row execute function public.xb_guard_delivery_fee();

create or replace function public.xb_authoritative_closing_write()
returns trigger language plpgsql security invoker set search_path=public as $$
begin
  if coalesce(current_setting('xburguer.closing_write',true),'')='1' then return coalesce(new,old); end if;
  if tg_op='UPDATE' then return old; end if;
  return null;
end;
$$;

drop trigger if exists daily_closings_authoritative_write on public.daily_closings;
create trigger daily_closings_authoritative_write before insert or update or delete on public.daily_closings
for each row execute function public.xb_authoritative_closing_write();

create or replace function public.xb_finalize_day(p_date date, p_allow_pending boolean default false)
returns jsonb language plpgsql security invoker set search_path=public as $$
declare
  current_user_id uuid := auth.uid(); business_today date := (now() at time zone 'America/Sao_Paulo')::date;
  pending_count integer:=0; invalid_count integer:=0; final_count integer:=0; delivered_count integer:=0; cancelled_count integer:=0;
  total_order_value numeric(12,2):=0; total_fees numeric(12,2):=0; cancelled_fees numeric(12,2):=0;
  payments jsonb:='[]'::jsonb; couriers jsonb:='[]'::jsonb; snapshot jsonb:='[]'::jsonb; details jsonb; result jsonb;
  existing public.daily_closings%rowtype;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  if p_date is null then raise exception 'Data do fechamento é obrigatória'; end if;
  if p_date > business_today then raise exception 'Não é possível fechar uma data futura'; end if;
  perform pg_advisory_xact_lock(hashtextextended(current_user_id::text||':'||p_date::text,0));
  select * into existing from public.daily_closings where user_id=current_user_id and date=p_date;
  if found and public.xb_closing_is_consistent(existing.details_v2,existing.delivery_snapshot_v1) then
    return jsonb_build_object('date',existing.date,'closedAt',existing.closed_at,'detailsV2',existing.details_v2,'deliverySnapshotV1',existing.delivery_snapshot_v1);
  end if;

  select count(*) filter(where status='Aguardando'), count(*) filter(where status in ('Entregue','Cancelada')),
         count(*) filter(where status='Entregue'), count(*) filter(where status='Cancelada'),
         coalesce(round(sum(order_value) filter(where status='Entregue'),2),0),
         coalesce(round(sum(fee) filter(where status in ('Entregue','Cancelada')),2),0),
         coalesce(round(sum(fee) filter(where status='Cancelada'),2),0),
         count(*) filter(where status='Entregue' and (order_value<=0 or courier_id is null or btrim(coalesce(address,''))=''))
  into pending_count,final_count,delivered_count,cancelled_count,total_order_value,total_fees,cancelled_fees,invalid_count
  from public.deliveries where user_id=current_user_id and (created_at at time zone 'America/Sao_Paulo')::date=p_date;

  if final_count=0 and pending_count=0 then raise exception 'Nenhuma entrega encontrada para esta data'; end if;
  if pending_count>0 then raise exception 'Existem % entrega(s) pendente(s). Conclua ou cancele antes de fechar o dia.',pending_count; end if;
  if invalid_count>0 then raise exception 'Existem % entrega(s) concluída(s) com dados inválidos. Corrija antes de fechar o dia.',invalid_count; end if;

  select coalesce(jsonb_agg(jsonb_build_object('name',method,'count',item_count,'value',item_value) order by ord),'[]'::jsonb)
  into payments from (
    select methods.ord,methods.method,count(d.id)::integer item_count,coalesce(round(sum(d.order_value),2),0)::numeric(12,2) item_value
    from (values(1,'Dinheiro'::text),(2,'PIX'::text),(3,'Cartão'::text),(4,'Pago online'::text)) methods(ord,method)
    left join public.deliveries d on d.user_id=current_user_id and (d.created_at at time zone 'America/Sao_Paulo')::date=p_date and d.status='Entregue' and d.payment=methods.method
    group by methods.ord,methods.method
  ) p;

  select coalesce(jsonb_agg(jsonb_build_object('id',courier_key,'name',courier_name,'count',delivered_qty,'cancelled',cancelled_qty,'cancelledFees',cancelled_fee_value,'fees',fee_value) order by courier_name),'[]'::jsonb)
  into couriers from (
    select coalesce(d.courier_id,'__without_courier__') courier_key,coalesce(max(c.name),'Sem entregador definido') courier_name,
      count(*) filter(where d.status='Entregue')::integer delivered_qty,count(*) filter(where d.status='Cancelada')::integer cancelled_qty,
      coalesce(round(sum(d.fee) filter(where d.status='Cancelada'),2),0)::numeric(12,2) cancelled_fee_value,
      coalesce(round(sum(d.fee),2),0)::numeric(12,2) fee_value
    from public.deliveries d left join public.couriers c on c.user_id=d.user_id and c.id=d.courier_id
    where d.user_id=current_user_id and (d.created_at at time zone 'America/Sao_Paulo')::date=p_date and d.status in ('Entregue','Cancelada')
    group by coalesce(d.courier_id,'__without_courier__')
  ) q;

  select coalesce(jsonb_agg(jsonb_build_object('id',d.id,'code',d.code,'client',d.client,'phone',d.phone,'address',d.address,'reference',d.reference,
    'courierId',d.courier_id,'courierName',coalesce(c.name,'Sem entregador definido'),'fee',d.fee,'orderValue',d.order_value,'payment',d.payment,
    'changeFor',d.change_for,'notes',d.notes,'status',d.status,'createdAt',d.created_at,'updatedAt',d.updated_at,'paymentConfirmedAt',d.payment_confirmed_at)
    order by d.created_at,d.code),'[]'::jsonb)
  into snapshot from public.deliveries d left join public.couriers c on c.user_id=d.user_id and c.id=d.courier_id
  where d.user_id=current_user_id and (d.created_at at time zone 'America/Sao_Paulo')::date=p_date and d.status in ('Entregue','Cancelada');

  details := jsonb_build_object('totalDeliveries',delivered_count,'totalOrderValue',total_order_value,'totalFees',total_fees,
    'cancelledDeliveries',cancelled_count,'cancelledFees',cancelled_fees,'pending',0,'payments',payments,'couriers',couriers);
  perform set_config('xburguer.closing_write','1',true);
  insert into public.daily_closings(user_id,date,closed_at,reopened_at,details_v2,delivery_snapshot_v1,legacy_payload)
  values(current_user_id,p_date,coalesce(existing.closed_at,now()),null,details,snapshot,
    jsonb_build_object('date',p_date,'closedAt',coalesce(existing.closed_at,now()),'detailsV2',details,'deliverySnapshotV1',snapshot))
  on conflict(user_id,date) do update set closed_at=coalesce(public.daily_closings.closed_at,excluded.closed_at),reopened_at=null,
    details_v2=excluded.details_v2,delivery_snapshot_v1=excluded.delivery_snapshot_v1,legacy_payload=excluded.legacy_payload
  returning jsonb_build_object('date',date,'closedAt',closed_at,'detailsV2',details_v2,'deliverySnapshotV1',delivery_snapshot_v1) into result;
  return result;
end;
$$;

create or replace function public.xb_reopen_day(p_date date)
returns boolean language plpgsql security invoker set search_path=public as $$
declare current_user_id uuid:=auth.uid(); deleted_count integer;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  if p_date is null then raise exception 'Data do fechamento é obrigatória'; end if;
  perform pg_advisory_xact_lock(hashtextextended(current_user_id::text||':'||p_date::text,0));
  perform set_config('xburguer.closing_write','1',true);
  delete from public.daily_closings where user_id=current_user_id and date=p_date;
  get diagnostics deleted_count=row_count;
  return deleted_count>0;
end;
$$;

grant execute on function public.xb_closing_is_consistent(jsonb,jsonb) to authenticated;
grant execute on function public.xb_finalize_day(date,boolean) to authenticated;
grant execute on function public.xb_reopen_day(date) to authenticated;


-- Fonte: supabase/migrations/20260913_add_delivery_consistency_constraints_v2.sql
-- Restrições declarativas adicionais para impedir inconsistências operacionais.
-- A primeira fica NOT VALID enquanto existir algum registro legado pendente com valor zero;
-- mesmo assim já é aplicada a todo INSERT/UPDATE novo.

alter table public.deliveries
  drop constraint if exists deliveries_positive_order_when_active;
alter table public.deliveries
  add constraint deliveries_positive_order_when_active
  check (status = 'Cancelada' or order_value > 0) not valid;

alter table public.deliveries
  drop constraint if exists deliveries_noncash_has_no_change;
alter table public.deliveries
  add constraint deliveries_noncash_has_no_change
  check (payment = 'Dinheiro' or change_for is null);

alter table public.deliveries
  drop constraint if exists deliveries_delivered_has_courier;
alter table public.deliveries
  add constraint deliveries_delivered_has_courier
  check (status <> 'Entregue' or courier_id is not null);

alter table public.deliveries
  drop constraint if exists deliveries_cash_change_covers_order;
alter table public.deliveries
  add constraint deliveries_cash_change_covers_order
  check (payment <> 'Dinheiro' or change_for is null or change_for >= order_value);


-- Fonte: supabase/migrations/20260918_harden_runtime_integrity_and_rpc_access_v3.sql
-- Revisão arquitetural 2026-09-18
-- Reforça integridade das entregas e limita RPCs críticos a usuários autenticados.

alter table public.deliveries
  validate constraint deliveries_positive_order_when_active;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.deliveries'::regclass
      and conname = 'deliveries_courier_fk'
  ) then
    alter table public.deliveries
      add constraint deliveries_courier_fk
      foreign key (user_id, courier_id)
      references public.couriers(user_id, id)
      on update cascade
      on delete restrict
      not valid;
    alter table public.deliveries validate constraint deliveries_courier_fk;
  end if;
end $$;

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.deliveries'::regclass
      and conname = 'deliveries_online_requires_confirmation'
  ) then
    alter table public.deliveries
      add constraint deliveries_online_requires_confirmation
      check (payment <> 'Pago online' or payment_confirmed_at is not null)
      not valid;
    alter table public.deliveries validate constraint deliveries_online_requires_confirmation;
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid = 'public.deliveries'::regclass
      and conname = 'deliveries_completed_requires_confirmation'
  ) then
    alter table public.deliveries
      add constraint deliveries_completed_requires_confirmation
      check (status <> 'Entregue' or payment_confirmed_at is not null)
      not valid;
    alter table public.deliveries validate constraint deliveries_completed_requires_confirmation;
  end if;
end $$;

revoke execute on function public.xb_next_delivery_code() from public;
revoke execute on function public.xb_finalize_day(date, boolean) from public;
revoke execute on function public.xb_reopen_day(date) from public;

grant execute on function public.xb_next_delivery_code() to authenticated;
grant execute on function public.xb_finalize_day(date, boolean) to authenticated;
grant execute on function public.xb_reopen_day(date) to authenticated;


-- Fonte: supabase/migrations/20260918_add_authoritative_backup_restore_admin_rpcs_v4.sql
-- Operações administrativas autoritativas para limpeza e restauração de backup.
-- Evita que o navegador trate como concluída uma escrita de fechamento bloqueada pelo trigger.

create or replace function public.xb_clear_operational_data()
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  current_user_id uuid := auth.uid();
  delivery_count integer := 0;
  closing_count integer := 0;
begin
  if current_user_id is null then
    raise exception 'Usuário não autenticado';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(current_user_id::text || ':admin-clear', 0));
  perform set_config('xburguer.closing_write','1',true);

  delete from public.daily_closings where user_id = current_user_id;
  get diagnostics closing_count = row_count;

  delete from public.deliveries where user_id = current_user_id;
  get diagnostics delivery_count = row_count;

  update public.app_settings
     set next_delivery_code = 1
   where user_id = current_user_id;

  return jsonb_build_object(
    'deliveriesDeleted', delivery_count,
    'closingsDeleted', closing_count
  );
end;
$$;

create or replace function public.xb_import_closing(
  p_date date,
  p_closed_at timestamptz,
  p_details jsonb,
  p_snapshot jsonb
)
returns boolean
language plpgsql
set search_path = public
as $$
declare
  current_user_id uuid := auth.uid();
begin
  if current_user_id is null then
    raise exception 'Usuário não autenticado';
  end if;
  if p_date is null then
    raise exception 'Data do fechamento é obrigatória';
  end if;
  if p_details is null or p_snapshot is null then
    raise exception 'Dados do fechamento são obrigatórios';
  end if;
  if not public.xb_closing_is_consistent(p_details, p_snapshot) then
    raise exception 'Fechamento importado está inconsistente';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(current_user_id::text || ':' || p_date::text, 0));
  perform set_config('xburguer.closing_write','1',true);

  insert into public.daily_closings(
    user_id,date,closed_at,reopened_at,details_v2,delivery_snapshot_v1,legacy_payload
  )
  values(
    current_user_id,
    p_date,
    coalesce(p_closed_at, now()),
    null,
    p_details,
    p_snapshot,
    jsonb_build_object(
      'date',p_date,
      'closedAt',coalesce(p_closed_at,now()),
      'detailsV2',p_details,
      'deliverySnapshotV1',p_snapshot
    )
  )
  on conflict(user_id,date) do update set
    closed_at = excluded.closed_at,
    reopened_at = null,
    details_v2 = excluded.details_v2,
    delivery_snapshot_v1 = excluded.delivery_snapshot_v1,
    legacy_payload = excluded.legacy_payload;

  return true;
end;
$$;

revoke execute on function public.xb_clear_operational_data() from public;
revoke execute on function public.xb_import_closing(date,timestamptz,jsonb,jsonb) from public;
grant execute on function public.xb_clear_operational_data() to authenticated;
grant execute on function public.xb_import_closing(date,timestamptz,jsonb,jsonb) to authenticated;


-- Fonte: supabase/migrations/20260918_enforce_delivery_value_and_address_v5.sql
-- Garante que toda entrega persistida tenha valor positivo e endereço válido.

do $$
begin
  if not exists (
    select 1 from pg_constraint
    where conrelid='public.deliveries'::regclass
      and conname='deliveries_order_value_positive'
  ) then
    alter table public.deliveries
      add constraint deliveries_order_value_positive
      check (order_value > 0)
      not valid;
    alter table public.deliveries validate constraint deliveries_order_value_positive;
  end if;

  if not exists (
    select 1 from pg_constraint
    where conrelid='public.deliveries'::regclass
      and conname='deliveries_address_required'
  ) then
    alter table public.deliveries
      add constraint deliveries_address_required
      check (btrim(coalesce(address,'')) <> '')
      not valid;
    alter table public.deliveries validate constraint deliveries_address_required;
  end if;
end $$;


-- Fonte: supabase/migrations/20260918_strengthen_closing_snapshot_validation_v6.sql
-- Reforça a validação interna dos fechamentos e da importação de snapshots.

create or replace function public.xb_closing_is_consistent(p_details jsonb, p_snapshot jsonb)
returns boolean
language plpgsql
set search_path = public
as $$
declare
  delivered_count integer;
  cancelled_count integer;
  pending_count integer;
  total_value numeric;
  total_fees numeric;
  cancelled_fees numeric;
  payment_count integer;
  payment_value numeric;
  courier_delivered integer;
  courier_cancelled integer;
  courier_fees numeric;
  courier_cancelled_fees numeric;
  snapshot_delivered integer;
  snapshot_cancelled integer;
  snapshot_value numeric;
  snapshot_fees numeric;
  snapshot_cancelled_fees numeric;
begin
  if p_details is null or jsonb_typeof(p_details) <> 'object' then return false; end if;
  if jsonb_typeof(p_details->'payments') <> 'array' then return false; end if;
  if jsonb_typeof(p_details->'couriers') <> 'array' then return false; end if;
  if p_snapshot is null or jsonb_typeof(p_snapshot) <> 'array' then return false; end if;

  delivered_count := greatest(0, coalesce((p_details->>'totalDeliveries')::integer, 0));
  cancelled_count := greatest(0, coalesce((p_details->>'cancelledDeliveries')::integer, 0));
  pending_count := greatest(0, coalesce((p_details->>'pending')::integer, 0));
  total_value := round(coalesce((p_details->>'totalOrderValue')::numeric, 0), 2);
  total_fees := round(coalesce((p_details->>'totalFees')::numeric, 0), 2);
  cancelled_fees := round(coalesce((p_details->>'cancelledFees')::numeric, 0), 2);

  if pending_count <> 0 then return false; end if;

  select coalesce(sum(greatest(0, (x->>'count')::integer)),0),
         round(coalesce(sum((x->>'value')::numeric),0),2)
    into payment_count, payment_value
  from jsonb_array_elements(p_details->'payments') x;

  select coalesce(sum(greatest(0, (x->>'count')::integer)),0),
         coalesce(sum(greatest(0, (x->>'cancelled')::integer)),0),
         round(coalesce(sum((x->>'fees')::numeric),0),2),
         round(coalesce(sum((x->>'cancelledFees')::numeric),0),2)
    into courier_delivered, courier_cancelled, courier_fees, courier_cancelled_fees
  from jsonb_array_elements(p_details->'couriers') x;

  select count(*) filter (where x->>'status' = 'Entregue'),
         count(*) filter (where x->>'status' = 'Cancelada'),
         round(coalesce(sum((x->>'orderValue')::numeric) filter (where x->>'status' = 'Entregue'),0),2),
         round(coalesce(sum((x->>'fee')::numeric) filter (where x->>'status' in ('Entregue','Cancelada')),0),2),
         round(coalesce(sum((x->>'fee')::numeric) filter (where x->>'status' = 'Cancelada'),0),2)
    into snapshot_delivered, snapshot_cancelled, snapshot_value, snapshot_fees, snapshot_cancelled_fees
  from jsonb_array_elements(p_snapshot) x;

  return payment_count = delivered_count
     and payment_value = total_value
     and courier_delivered = delivered_count
     and courier_cancelled = cancelled_count
     and courier_fees = total_fees
     and courier_cancelled_fees = cancelled_fees
     and snapshot_delivered = delivered_count
     and snapshot_cancelled = cancelled_count
     and jsonb_array_length(p_snapshot) = delivered_count + cancelled_count
     and snapshot_value = total_value
     and snapshot_fees = total_fees
     and snapshot_cancelled_fees = cancelled_fees;
exception when others then
  return false;
end;
$$;

create or replace function public.xb_import_closing(
  p_date date,
  p_closed_at timestamptz,
  p_details jsonb,
  p_snapshot jsonb
)
returns boolean
language plpgsql
set search_path = public
as $$
declare
  current_user_id uuid := auth.uid();
  wrong_date_count integer := 0;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  if p_date is null then raise exception 'Data do fechamento é obrigatória'; end if;
  if p_details is null or p_snapshot is null then raise exception 'Dados do fechamento são obrigatórios'; end if;
  if not public.xb_closing_is_consistent(p_details, p_snapshot) then
    raise exception 'Fechamento importado está inconsistente';
  end if;

  begin
    select count(*)
      into wrong_date_count
    from jsonb_array_elements(p_snapshot) x
    where nullif(x->>'createdAt','') is null
       or (((x->>'createdAt')::timestamptz at time zone 'America/Sao_Paulo')::date <> p_date);
  exception when others then
    raise exception 'Snapshot do fechamento possui data inválida';
  end;

  if wrong_date_count > 0 then
    raise exception 'Snapshot do fechamento contém registro de outra data';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(current_user_id::text || ':' || p_date::text, 0));
  perform set_config('xburguer.closing_write','1',true);

  insert into public.daily_closings(user_id,date,closed_at,reopened_at,details_v2,delivery_snapshot_v1,legacy_payload)
  values(
    current_user_id,p_date,coalesce(p_closed_at,now()),null,p_details,p_snapshot,
    jsonb_build_object('date',p_date,'closedAt',coalesce(p_closed_at,now()),'detailsV2',p_details,'deliverySnapshotV1',p_snapshot)
  )
  on conflict(user_id,date) do update set
    closed_at=excluded.closed_at,
    reopened_at=null,
    details_v2=excluded.details_v2,
    delivery_snapshot_v1=excluded.delivery_snapshot_v1,
    legacy_payload=excluded.legacy_payload;

  return true;
end;
$$;

revoke execute on function public.xb_import_closing(date,timestamptz,jsonb,jsonb) from public;
grant execute on function public.xb_import_closing(date,timestamptz,jsonb,jsonb) to authenticated;


-- Fonte: supabase/migrations/20260918_add_atomic_backup_restore_v7.sql
-- Restauração autoritativa e atômica do backup.
-- Qualquer erro desfaz a operação inteira no PostgreSQL.

create or replace function public.xb_restore_backup(
  p_settings jsonb,
  p_couriers jsonb,
  p_deliveries jsonb,
  p_closings jsonb
)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  current_user_id uuid := auth.uid();
  item jsonb;
  closing_date date;
  details jsonb;
  snapshot jsonb;
  wrong_date_count integer;
  delivery_count integer := 0;
  courier_count integer := 0;
  closing_count integer := 0;
  maximum_code bigint := 0;
  requested_next bigint := 1;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  if p_couriers is null or jsonb_typeof(p_couriers) <> 'array'
     or p_deliveries is null or jsonb_typeof(p_deliveries) <> 'array'
     or p_closings is null or jsonb_typeof(p_closings) <> 'array' then
    raise exception 'Backup possui estrutura inválida';
  end if;

  perform pg_advisory_xact_lock(hashtextextended(current_user_id::text || ':backup-restore', 0));
  perform set_config('xburguer.closing_write','1',true);

  delete from public.daily_closings where user_id = current_user_id;
  delete from public.deliveries where user_id = current_user_id;
  delete from public.couriers where user_id = current_user_id;

  for item in select value from jsonb_array_elements(p_couriers)
  loop
    if btrim(coalesce(item->>'id','')) = '' or btrim(coalesce(item->>'name','')) = '' then
      raise exception 'Backup possui entregador sem ID ou nome';
    end if;
    insert into public.couriers(user_id,id,name,phone,fee,active,created_at,updated_at)
    values(
      current_user_id,item->>'id',item->>'name',coalesce(item->>'phone',''),
      coalesce(nullif(item->>'fee','')::numeric,0),
      coalesce(nullif(item->>'active','')::boolean,true),
      coalesce(nullif(item->>'createdAt','')::timestamptz,now()),
      coalesce(nullif(item->>'updatedAt','')::timestamptz,nullif(item->>'createdAt','')::timestamptz,now())
    );
    courier_count := courier_count + 1;
  end loop;

  for item in select value from jsonb_array_elements(p_deliveries)
  loop
    if btrim(coalesce(item->>'id','')) = '' then raise exception 'Backup possui entrega sem ID'; end if;
    if nullif(item->>'createdAt','') is null then raise exception 'Backup possui entrega sem data de criação'; end if;

    insert into public.deliveries(
      user_id,id,code,client,phone,address,reference,courier_id,fee,order_value,
      payment,change_for,notes,status,payment_confirmed_at,created_at,updated_at
    ) values (
      current_user_id,item->>'id',(item->>'code')::bigint,
      coalesce(item->>'client',''),coalesce(item->>'phone',''),coalesce(item->>'address',''),
      coalesce(item->>'reference',''),nullif(item->>'courierId',''),
      coalesce(nullif(item->>'fee','')::numeric,0),coalesce(nullif(item->>'orderValue','')::numeric,0),
      coalesce(nullif(item->>'payment',''),'Dinheiro'),nullif(item->>'changeFor','')::numeric,
      coalesce(item->>'notes',''),
      case when item->>'status'='Em rota' then 'Aguardando' else coalesce(nullif(item->>'status',''),'Aguardando') end,
      nullif(item->>'paymentConfirmedAt','')::timestamptz,
      (item->>'createdAt')::timestamptz,
      coalesce(nullif(item->>'updatedAt','')::timestamptz,(item->>'createdAt')::timestamptz)
    );
    delivery_count := delivery_count + 1;
  end loop;

  select coalesce(max(code),0) into maximum_code
  from public.deliveries where user_id=current_user_id;

  begin
    requested_next := greatest(1,coalesce(nullif(p_settings->>'nextDeliveryCode','')::bigint,1));
  exception when others then
    requested_next := 1;
  end;

  insert into public.app_settings(user_id,store_name,default_fee,next_delivery_code)
  values(
    current_user_id,
    coalesce(nullif(btrim(p_settings->>'storeName'),''),'X-Burguer Entregas'),
    greatest(0,coalesce(nullif(p_settings->>'defaultFee','')::numeric,0)),
    greatest(maximum_code+1,requested_next,1)
  )
  on conflict(user_id) do update set
    store_name=excluded.store_name,
    default_fee=excluded.default_fee,
    next_delivery_code=excluded.next_delivery_code,
    updated_at=now();

  for item in select value from jsonb_array_elements(p_closings)
  loop
    if nullif(item->>'date','') is null then raise exception 'Backup possui fechamento sem data'; end if;
    closing_date := (item->>'date')::date;
    details := item->'detailsV2';
    snapshot := item->'deliverySnapshotV1';

    if details is null or snapshot is null or jsonb_typeof(snapshot) <> 'array' then
      perform public.xb_finalize_day(closing_date,false);
      closing_count := closing_count + 1;
      continue;
    end if;

    if not public.xb_closing_is_consistent(details,snapshot) then
      raise exception 'Fechamento % está inconsistente no backup',closing_date;
    end if;

    begin
      select count(*) into wrong_date_count
      from jsonb_array_elements(snapshot) x
      where nullif(x->>'createdAt','') is null
         or (((x->>'createdAt')::timestamptz at time zone 'America/Sao_Paulo')::date <> closing_date);
    exception when others then
      raise exception 'Fechamento % possui data inválida no snapshot',closing_date;
    end;

    if wrong_date_count > 0 then raise exception 'Fechamento % contém registro de outra data',closing_date; end if;

    insert into public.daily_closings(user_id,date,closed_at,reopened_at,details_v2,delivery_snapshot_v1,legacy_payload)
    values(
      current_user_id,closing_date,coalesce(nullif(item->>'closedAt','')::timestamptz,now()),
      null,details,snapshot,item
    );
    closing_count := closing_count + 1;
  end loop;

  return jsonb_build_object(
    'deliveries',delivery_count,'couriers',courier_count,'closings',closing_count,
    'nextDeliveryCode',greatest(maximum_code+1,requested_next,1)
  );
end;
$$;

revoke execute on function public.xb_restore_backup(jsonb,jsonb,jsonb,jsonb) from public;
grant execute on function public.xb_restore_backup(jsonb,jsonb,jsonb,jsonb) to authenticated;


-- Fonte: supabase/migrations/20260918_restrict_critical_rpc_execute_to_authenticated_v8.sql
-- Restringe RPCs críticos a sessões autenticadas.
-- As funções também validam auth.uid(), mas removemos EXECUTE do papel anon por defesa em profundidade.

revoke execute on function public.xb_next_delivery_code() from public, anon;
revoke execute on function public.xb_finalize_day(date, boolean) from public, anon;
revoke execute on function public.xb_reopen_day(date) from public, anon;
revoke execute on function public.xb_clear_operational_data() from public, anon;
revoke execute on function public.xb_import_closing(date,timestamptz,jsonb,jsonb) from public, anon;
revoke execute on function public.xb_restore_backup(jsonb,jsonb,jsonb,jsonb) from public, anon;

grant execute on function public.xb_next_delivery_code() to authenticated;
grant execute on function public.xb_finalize_day(date, boolean) to authenticated;
grant execute on function public.xb_reopen_day(date) to authenticated;
grant execute on function public.xb_clear_operational_data() to authenticated;
grant execute on function public.xb_import_closing(date,timestamptz,jsonb,jsonb) to authenticated;
grant execute on function public.xb_restore_backup(jsonb,jsonb,jsonb,jsonb) to authenticated;


-- Fonte: supabase/migrations/20260921_reopen_2026_09_20_until_explicit_finalization_v9.sql
-- O fechamento de 20/09/2026 foi criado automaticamente após a meia-noite
-- pelo fluxo antigo de recuperação. O usuário não havia finalizado esse dia.
-- Remove apenas esse fechamento para manter 20/09 operacionalmente aberto.
delete from public.daily_closings
where date = date '2026-09-20';


-- Fonte: supabase/migrations/20260921_block_legacy_auto_finalize_and_require_explicit_close_v10.sql
-- Protege a finalização do dia contra clientes antigos que ainda executavam
-- o RPC legado automaticamente após a meia-noite.
alter function public.xb_finalize_day(date, boolean) rename to xb_finalize_day_internal;

create or replace function public.xb_finalize_day(
  p_date date,
  p_allow_pending boolean default false
)
returns jsonb
language plpgsql
set search_path = public
as $$
begin
  raise exception 'Finalização automática/legada bloqueada. Atualize o sistema e finalize o dia pelo botão Finalizar dia.';
end;
$$;

create or replace function public.xb_finalize_day_explicit(
  p_date date,
  p_allow_pending boolean default false
)
returns jsonb
language plpgsql
set search_path = public
as $$
declare
  current_user_id uuid := auth.uid();
begin
  if current_user_id is null then
    raise exception 'Usuário não autenticado';
  end if;
  return public.xb_finalize_day_internal(p_date, p_allow_pending);
end;
$$;

revoke execute on function public.xb_finalize_day(date, boolean) from public, anon, authenticated;
grant execute on function public.xb_finalize_day(date, boolean) to authenticated;

revoke execute on function public.xb_finalize_day_internal(date, boolean) from public, anon;
grant execute on function public.xb_finalize_day_internal(date, boolean) to authenticated;

revoke execute on function public.xb_finalize_day_explicit(date, boolean) from public, anon;
grant execute on function public.xb_finalize_day_explicit(date, boolean) to authenticated;

-- O fechamento criado automaticamente em 21/09/2026 para 20/09 é removido
-- para que o dia permaneça aberto até uma ação explícita do usuário.
delete from public.daily_closings
where date = date '2026-09-20';


-- Fonte: supabase/migrations/20260921_actually_reopen_2026_09_20_authoritative_v12.sql
-- A trigger de escrita autoritativa protege daily_closings e cancela DELETEs
-- sem o sinal interno. Este DELETE usa o mesmo sinal reservado ao fluxo oficial.
select set_config('xburguer.closing_write','1',true);

delete from public.daily_closings
where date = date '2026-09-20';


-- Fonte: supabase/migrations/20260921_hide_internal_finalize_and_secure_explicit_rpc_v13.sql
-- O corpo interno nunca deve ser chamado diretamente pela API.
-- O RPC explícito é o único ponto autorizado e valida auth.uid().
alter function public.xb_finalize_day_explicit(date, boolean)
  security definer
  set search_path = public;

revoke execute on function public.xb_finalize_day_internal(date, boolean) from public, anon, authenticated;


-- Fonte: supabase/migrations/20260926_delivery_delete_tombstones_v9.sql
-- Protege exclusões contra ressurreição por sincronização de outro aparelho.
-- O tombstone permanece mesmo depois da entrega ser fisicamente removida.

create table if not exists public.delivery_tombstones (
  user_id uuid not null references auth.users(id) on delete cascade,
  delivery_id text not null,
  code bigint,
  deleted_at timestamptz not null default now(),
  primary key (user_id, delivery_id)
);

alter table public.delivery_tombstones enable row level security;
revoke all on table public.delivery_tombstones from public, anon, authenticated;
grant select on table public.delivery_tombstones to authenticated;

drop policy if exists delivery_tombstones_owner_select on public.delivery_tombstones;
create policy delivery_tombstones_owner_select
on public.delivery_tombstones for select to authenticated
using ((select auth.uid()) = user_id);

create index if not exists delivery_tombstones_user_deleted_idx
on public.delivery_tombstones(user_id, deleted_at desc);

create or replace function public.xb_record_delivery_delete()
returns trigger
language plpgsql
security definer
set search_path = ''
as $$
begin
  insert into public.delivery_tombstones(user_id, delivery_id, code, deleted_at)
  values (old.user_id, old.id, old.code, pg_catalog.now())
  on conflict (user_id, delivery_id) do update
    set code = excluded.code, deleted_at = excluded.deleted_at;
  return old;
end;
$$;

revoke execute on function public.xb_record_delivery_delete() from public, anon, authenticated;

drop trigger if exists xb_delivery_delete_tombstone on public.deliveries;
create trigger xb_delivery_delete_tombstone
after delete on public.deliveries for each row
execute function public.xb_record_delivery_delete();

create or replace function public.xb_block_deleted_delivery_resurrection()
returns trigger
language plpgsql
set search_path = ''
as $$
begin
  if coalesce(pg_catalog.current_setting('xburguer.restore_write', true), '') = '1' then
    return new;
  end if;
  if exists (
    select 1 from public.delivery_tombstones t
    where t.user_id = new.user_id and t.delivery_id = new.id
  ) then
    return null;
  end if;
  return new;
end;
$$;

revoke execute on function public.xb_block_deleted_delivery_resurrection() from public, anon, authenticated;

drop trigger if exists xb_delivery_block_deleted_resurrection on public.deliveries;
create trigger xb_delivery_block_deleted_resurrection
before insert or update on public.deliveries for each row
execute function public.xb_block_deleted_delivery_resurrection();

create or replace function public.xb_delete_delivery(p_id text)
returns jsonb
language plpgsql
security definer
set search_path = ''
as $$
declare
  current_user_id uuid := auth.uid();
  deleted_code bigint;
  deleted_count integer := 0;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  if nullif(btrim(coalesce(p_id,'')),'') is null then raise exception 'Entrega inválida'; end if;

  perform pg_catalog.pg_advisory_xact_lock(
    pg_catalog.hashtextextended(current_user_id::text || ':delivery-delete:' || p_id, 0)
  );

  select code into deleted_code
  from public.deliveries
  where user_id=current_user_id and id=p_id for update;

  if found then
    delete from public.deliveries where user_id=current_user_id and id=p_id;
    get diagnostics deleted_count = row_count;
  end if;

  if deleted_count=0 then
    select code into deleted_code
    from public.delivery_tombstones
    where user_id=current_user_id and delivery_id=p_id;
  end if;

  return jsonb_build_object('deleted',deleted_count>0,'deliveryId',p_id,'code',deleted_code);
end;
$$;

revoke execute on function public.xb_delete_delivery(text) from public, anon;
grant execute on function public.xb_delete_delivery(text) to authenticated;

-- A restauração é autoritativa e reabre somente os IDs presentes no backup.
create or replace function public.xb_restore_backup(
  p_settings jsonb, p_couriers jsonb, p_deliveries jsonb, p_closings jsonb
)
returns jsonb
language plpgsql
set search_path = ''
as $$
declare
  current_user_id uuid := auth.uid();
  item jsonb; closing_date date; details jsonb; snapshot jsonb; wrong_date_count integer;
  delivery_count integer:=0; courier_count integer:=0; closing_count integer:=0;
  maximum_code bigint:=0; requested_next bigint:=1;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  if p_couriers is null or jsonb_typeof(p_couriers)<>'array'
     or p_deliveries is null or jsonb_typeof(p_deliveries)<>'array'
     or p_closings is null or jsonb_typeof(p_closings)<>'array' then
    raise exception 'Backup possui estrutura inválida';
  end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(current_user_id::text || ':backup-restore',0));
  perform pg_catalog.set_config('xburguer.closing_write','1',true);
  perform pg_catalog.set_config('xburguer.restore_write','1',true);

  delete from public.daily_closings where user_id=current_user_id;
  delete from public.deliveries where user_id=current_user_id;

  delete from public.delivery_tombstones t
  where t.user_id=current_user_id
    and exists(select 1 from jsonb_array_elements(p_deliveries) x where x->>'id'=t.delivery_id);

  for item in select value from jsonb_array_elements(p_couriers) loop
    if btrim(coalesce(item->>'id',''))='' or btrim(coalesce(item->>'name',''))='' then
      raise exception 'Backup possui entregador sem ID ou nome';
    end if;
    insert into public.couriers(user_id,id,name,phone,fee,active,created_at,updated_at)
    values(current_user_id,item->>'id',item->>'name',coalesce(item->>'phone',''),
      coalesce(nullif(item->>'fee','')::numeric,0),coalesce(nullif(item->>'active','')::boolean,true),
      coalesce(nullif(item->>'createdAt','')::timestamptz,now()),
      coalesce(nullif(item->>'updatedAt','')::timestamptz,nullif(item->>'createdAt','')::timestamptz,now()));
    courier_count:=courier_count+1;
  end loop;

  for item in select value from jsonb_array_elements(p_deliveries) loop
    if btrim(coalesce(item->>'id',''))='' then raise exception 'Backup possui entrega sem ID'; end if;
    if nullif(item->>'createdAt','') is null then raise exception 'Backup possui entrega sem data de criação'; end if;
    insert into public.deliveries(
      user_id,id,code,client,phone,address,reference,courier_id,fee,order_value,payment,change_for,
      notes,status,payment_confirmed_at,created_at,updated_at
    ) values(
      current_user_id,item->>'id',(item->>'code')::bigint,coalesce(item->>'client',''),coalesce(item->>'phone',''),
      coalesce(item->>'address',''),coalesce(item->>'reference',''),nullif(item->>'courierId',''),
      coalesce(nullif(item->>'fee','')::numeric,0),coalesce(nullif(item->>'orderValue','')::numeric,0),
      coalesce(nullif(item->>'payment',''),'Dinheiro'),nullif(item->>'changeFor','')::numeric,coalesce(item->>'notes',''),
      case when item->>'status'='Em rota' then 'Aguardando' else coalesce(nullif(item->>'status',''),'Aguardando') end,
      nullif(item->>'paymentConfirmedAt','')::timestamptz,(item->>'createdAt')::timestamptz,
      coalesce(nullif(item->>'updatedAt','')::timestamptz,(item->>'createdAt')::timestamptz));
    delivery_count:=delivery_count+1;
  end loop;

  select coalesce(max(code),0) into maximum_code from public.deliveries where user_id=current_user_id;
  begin
    requested_next:=greatest(1,coalesce(nullif(p_settings->>'nextDeliveryCode','')::bigint,1));
  exception when others then requested_next:=1; end;

  insert into public.app_settings(user_id,store_name,default_fee,next_delivery_code)
  values(current_user_id,coalesce(nullif(btrim(p_settings->>'storeName'),''),'X-Burguer Entregas'),
    greatest(0,coalesce(nullif(p_settings->>'defaultFee','')::numeric,0)),greatest(maximum_code+1,requested_next,1))
  on conflict(user_id) do update set store_name=excluded.store_name,default_fee=excluded.default_fee,
    next_delivery_code=excluded.next_delivery_code,updated_at=now();

  for item in select value from jsonb_array_elements(p_closings) loop
    if nullif(item->>'date','') is null then raise exception 'Backup possui fechamento sem data'; end if;
    closing_date:=(item->>'date')::date; details:=item->'detailsV2'; snapshot:=item->'deliverySnapshotV1';
    if details is null or snapshot is null or jsonb_typeof(snapshot)<>'array' then
      raise exception 'Fechamento % não possui snapshot verificável',closing_date;
    end if;
    if not public.xb_closing_is_consistent(details,snapshot) then
      raise exception 'Fechamento % está inconsistente no backup',closing_date;
    end if;
    begin
      select count(*) into wrong_date_count from jsonb_array_elements(snapshot) x
      where nullif(x->>'createdAt','') is null
         or (((x->>'createdAt')::timestamptz at time zone 'America/Sao_Paulo')::date<>closing_date);
    exception when others then
      raise exception 'Fechamento % possui data inválida no snapshot',closing_date;
    end;
    if wrong_date_count>0 then raise exception 'Fechamento % contém registro de outra data',closing_date; end if;
    insert into public.daily_closings(user_id,date,closed_at,reopened_at,details_v2,delivery_snapshot_v1,legacy_payload)
    values(current_user_id,closing_date,coalesce(nullif(item->>'closedAt','')::timestamptz,now()),null,details,snapshot,item);
    closing_count:=closing_count+1;
  end loop;

  return jsonb_build_object('deliveries',delivery_count,'couriers',courier_count,'closings',closing_count,
    'nextDeliveryCode',greatest(maximum_code+1,requested_next,1));
end;
$$;

revoke execute on function public.xb_restore_backup(jsonb,jsonb,jsonb,jsonb) from public, anon;
grant execute on function public.xb_restore_backup(jsonb,jsonb,jsonb,jsonb) to authenticated;

-- Limpeza continua autoritativa; as exclusões geram tombstones automaticamente.
create or replace function public.xb_clear_operational_data()
returns jsonb language plpgsql set search_path='public'
as $$
declare current_user_id uuid:=auth.uid(); delivery_count integer:=0; closing_count integer:=0;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  perform pg_advisory_xact_lock(hashtextextended(current_user_id::text || ':admin-clear',0));
  perform set_config('xburguer.closing_write','1',true);
  delete from public.daily_closings where user_id=current_user_id; get diagnostics closing_count=row_count;
  delete from public.deliveries where user_id=current_user_id; get diagnostics delivery_count=row_count;
  update public.app_settings set next_delivery_code=1 where user_id=current_user_id;
  return jsonb_build_object('deliveriesDeleted',delivery_count,'closingsDeleted',closing_count);
end;
$$;

revoke execute on function public.xb_clear_operational_data() from public, anon;
grant execute on function public.xb_clear_operational_data() to authenticated;


-- Fonte: supabase/migrations/20260918_stabilize_operational_day_and_delivery_lifecycle_v9.sql
-- Dia comercial persistente e ciclo de vida seguro das entregas.

alter table public.app_settings add column if not exists active_business_date date;
alter table public.deliveries add column if not exists business_date date;
alter table public.delivery_tombstones add column if not exists payload jsonb;

update public.deliveries
set business_date = (created_at at time zone 'America/Sao_Paulo')::date
where business_date is null;

alter table public.deliveries alter column business_date set not null;

create index if not exists deliveries_user_business_date_idx
  on public.deliveries(user_id, business_date, created_at desc);

update public.app_settings s
set active_business_date = coalesce(
  (select min(d.business_date) from public.deliveries d
   where d.user_id=s.user_id and not exists (
     select 1 from public.daily_closings c where c.user_id=d.user_id and c.date=d.business_date
   )),
  greatest(
    (now() at time zone 'America/Sao_Paulo')::date,
    coalesce((select max(c.date)+1 from public.daily_closings c where c.user_id=s.user_id),
             (now() at time zone 'America/Sao_Paulo')::date)
  )
)
where active_business_date is null;

create or replace function public.xb_get_active_business_date()
returns date language plpgsql security invoker set search_path=''
as $$
declare
  current_user_id uuid := auth.uid();
  active_date date;
  open_date date;
  today date := (now() at time zone 'America/Sao_Paulo')::date;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  insert into public.app_settings(user_id,store_name,default_fee,next_delivery_code,active_business_date)
  values(current_user_id,'X-Burguer Entregas',0,1,today)
  on conflict(user_id) do nothing;

  select active_business_date into active_date
  from public.app_settings where user_id=current_user_id for update;

  select min(d.business_date) into open_date
  from public.deliveries d
  where d.user_id=current_user_id
    and not exists (select 1 from public.daily_closings c where c.user_id=d.user_id and c.date=d.business_date);

  if open_date is not null and (active_date is null or open_date < active_date) then active_date := open_date; end if;

  if active_date is null then
    active_date := greatest(today,coalesce((select max(c.date)+1 from public.daily_closings c where c.user_id=current_user_id),today));
  end if;

  if exists (select 1 from public.daily_closings c where c.user_id=current_user_id and c.date=active_date) then
    select min(d.business_date) into open_date
    from public.deliveries d
    where d.user_id=current_user_id
      and not exists (select 1 from public.daily_closings c where c.user_id=d.user_id and c.date=d.business_date);
    active_date := coalesce(open_date,greatest(today,active_date+1));
  end if;

  update public.app_settings set active_business_date=active_date,updated_at=now()
  where user_id=current_user_id;
  return active_date;
end;
$$;

create or replace function public.xb_create_delivery(
  p_id text,p_client text,p_phone text,p_address text,p_reference text,p_courier_id text,
  p_order_value numeric,p_payment text,p_change_for numeric,p_notes text
)
returns jsonb language plpgsql security invoker set search_path=''
as $$
declare
  current_user_id uuid := auth.uid();
  active_date date;
  reserved_code bigint;
  courier_fee numeric(12,2);
  default_fee numeric(12,2);
  existing public.deliveries%rowtype;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  if nullif(btrim(coalesce(p_id,'')),'') is null then raise exception 'Identificador da entrega é obrigatório'; end if;
  if nullif(btrim(coalesce(p_address,'')),'') is null then raise exception 'Endereço da entrega é obrigatório'; end if;
  if round(coalesce(p_order_value,0),2) <= 0 then raise exception 'O valor do pedido deve ser maior que zero'; end if;
  if coalesce(p_payment,'') not in ('Dinheiro','PIX','Cartão','Pago online') then raise exception 'Forma de pagamento inválida'; end if;
  if p_payment='Dinheiro' and p_change_for is not null and round(p_change_for,2) < round(p_order_value,2) then
    raise exception 'O valor para troco não pode ser menor que o valor do pedido';
  end if;
  if p_payment<>'Dinheiro' and p_change_for is not null then raise exception 'Troco só pode ser informado para pagamento em dinheiro'; end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(current_user_id::text || ':delivery-create',0));

  select * into existing from public.deliveries where user_id=current_user_id and id=p_id for update;
  if found then
    return jsonb_build_object(
      'id',existing.id,'code',existing.code,'client',existing.client,'phone',existing.phone,'address',existing.address,
      'reference',existing.reference,'courierId',existing.courier_id,'fee',existing.fee,'orderValue',existing.order_value,
      'payment',existing.payment,'changeFor',existing.change_for,'notes',existing.notes,'status',existing.status,
      'paymentConfirmedAt',existing.payment_confirmed_at,'createdAt',existing.created_at,'updatedAt',existing.updated_at,
      'businessDate',existing.business_date
    );
  end if;

  if p_courier_id is not null then
    select c.fee into courier_fee from public.couriers c
    where c.user_id=current_user_id and c.id=p_courier_id and c.active=true;
    if not found then raise exception 'Entregador selecionado não está disponível'; end if;
  else
    select default_fee into default_fee from public.app_settings where user_id=current_user_id for update;
    courier_fee := coalesce(default_fee,0);
  end if;

  active_date := public.xb_get_active_business_date();

  select greatest(1,coalesce(max(code)+1,1),coalesce((select next_delivery_code from public.app_settings where user_id=current_user_id),1))
    into reserved_code
  from public.deliveries where user_id=current_user_id;

  insert into public.app_settings(user_id,next_delivery_code,active_business_date)
  values(current_user_id,reserved_code+1,active_date)
  on conflict(user_id) do update set
    next_delivery_code=greatest(public.app_settings.next_delivery_code,excluded.next_delivery_code),
    active_business_date=excluded.active_business_date,updated_at=now();

  insert into public.deliveries(
    user_id,id,code,client,phone,address,reference,courier_id,fee,order_value,payment,change_for,notes,
    status,payment_confirmed_at,created_at,updated_at,business_date
  )
  values(
    current_user_id,p_id,reserved_code,btrim(coalesce(p_client,'')),btrim(coalesce(p_phone,'')),btrim(p_address),
    btrim(coalesce(p_reference,'')),nullif(btrim(coalesce(p_courier_id,'')),''),
    round(coalesce(courier_fee,0),2),round(p_order_value,2),p_payment,
    case when p_payment='Dinheiro' then nullif(round(p_change_for,2),0) else null end,
    btrim(coalesce(p_notes,'')),'Aguardando',case when p_payment='Pago online' then now() else null end,
    now(),now(),active_date
  )
  returning * into existing;

  return jsonb_build_object(
    'id',existing.id,'code',existing.code,'client',existing.client,'phone',existing.phone,'address',existing.address,
    'reference',existing.reference,'courierId',existing.courier_id,'fee',existing.fee,'orderValue',existing.order_value,
    'payment',existing.payment,'changeFor',existing.change_for,'notes',existing.notes,'status',existing.status,
    'paymentConfirmedAt',existing.payment_confirmed_at,'createdAt',existing.created_at,'updatedAt',existing.updated_at,
    'businessDate',existing.business_date
  );
end;
$$;

create or replace function public.xb_finalize_day_internal(p_date date,p_allow_pending boolean default false)
returns jsonb language plpgsql set search_path='public'
as $$
declare
  current_user_id uuid := auth.uid();
  business_today date := (now() at time zone 'America/Sao_Paulo')::date;
  pending_count integer:=0; invalid_count integer:=0; final_count integer:=0;
  delivered_count integer:=0; cancelled_count integer:=0;
  total_order_value numeric(12,2):=0; total_fees numeric(12,2):=0; cancelled_fees numeric(12,2):=0;
  payments jsonb:='[]'::jsonb; couriers jsonb:='[]'::jsonb; snapshot jsonb:='[]'::jsonb;
  details jsonb; result jsonb; existing public.daily_closings%rowtype; next_business_date date;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  if p_date is null then raise exception 'Data do fechamento é obrigatória'; end if;
  if p_date > business_today then raise exception 'Não é possível fechar uma data futura'; end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(current_user_id::text || ':closing:' || p_date::text,0));
  select * into existing from public.daily_closings where user_id=current_user_id and date=p_date;

  if found and public.xb_closing_is_consistent(existing.details_v2,existing.delivery_snapshot_v1) then
    return jsonb_build_object('date',existing.date,'closedAt',existing.closed_at,'detailsV2',existing.details_v2,'deliverySnapshotV1',existing.delivery_snapshot_v1);
  end if;

  select count(*) filter(where status='Aguardando'),
         count(*) filter(where status in('Entregue','Cancelada')),
         count(*) filter(where status='Entregue'),
         count(*) filter(where status='Cancelada'),
         coalesce(round(sum(order_value) filter(where status='Entregue'),2),0),
         coalesce(round(sum(fee) filter(where status in('Entregue','Cancelada')),2),0),
         coalesce(round(sum(fee) filter(where status='Cancelada'),2),0),
         count(*) filter(where status='Entregue' and(order_value<=0 or courier_id is null or btrim(coalesce(address,''))=''))
  into pending_count,final_count,delivered_count,cancelled_count,total_order_value,total_fees,cancelled_fees,invalid_count
  from public.deliveries where user_id=current_user_id and business_date=p_date;

  if final_count=0 and pending_count=0 then raise exception 'Nenhuma entrega encontrada para esta data'; end if;
  if pending_count>0 and not p_allow_pending then raise exception 'Existem % entrega(s) pendente(s). Conclua ou cancele antes de fechar o dia.',pending_count; end if;
  if invalid_count>0 then raise exception 'Existem % entrega(s) concluída(s) com dados inválidos. Corrija antes de fechar o dia.',invalid_count; end if;

  select coalesce(jsonb_agg(jsonb_build_object('name',method,'count',item_count,'value',item_value) order by ord),'[]'::jsonb)
  into payments
  from(
    select methods.ord,methods.method,count(d.id)::integer item_count,coalesce(round(sum(d.order_value),2),0)::numeric(12,2) item_value
    from(values(1,'Dinheiro'::text),(2,'PIX'::text),(3,'Cartão'::text),(4,'Pago online'::text))methods(ord,method)
    left join public.deliveries d on d.user_id=current_user_id and d.business_date=p_date and d.status='Entregue' and d.payment=methods.method
    group by methods.ord,methods.method
  )p;

  select coalesce(jsonb_agg(jsonb_build_object('id',courier_key,'name',courier_name,'count',delivered_qty,'cancelled',cancelled_qty,'cancelledFees',cancelled_fee_value,'fees',fee_value) order by courier_name),'[]'::jsonb)
  into couriers
  from(
    select coalesce(d.courier_id,'__without_courier__') courier_key,coalesce(max(c.name),'Sem entregador definido') courier_name,
           count(*) filter(where d.status='Entregue')::integer delivered_qty,count(*) filter(where d.status='Cancelada')::integer cancelled_qty,
           coalesce(round(sum(d.fee) filter(where d.status='Cancelada'),2),0)::numeric(12,2) cancelled_fee_value,
           coalesce(round(sum(d.fee),2),0)::numeric(12,2) fee_value
    from public.deliveries d left join public.couriers c on c.user_id=d.user_id and c.id=d.courier_id
    where d.user_id=current_user_id and d.business_date=p_date and d.status in('Entregue','Cancelada')
    group by coalesce(d.courier_id,'__without_courier__')
  )q;

  select coalesce(jsonb_agg(jsonb_build_object(
    'id',d.id,'code',d.code,'client',d.client,'phone',d.phone,'address',d.address,'reference',d.reference,
    'courierId',d.courier_id,'courierName',coalesce(c.name,'Sem entregador definido'),'fee',d.fee,'orderValue',d.order_value,
    'payment',d.payment,'changeFor',d.change_for,'notes',d.notes,'status',d.status,'createdAt',d.created_at,'updatedAt',d.updated_at,
    'paymentConfirmedAt',d.payment_confirmed_at,'businessDate',d.business_date
  ) order by d.created_at,d.code),'[]'::jsonb)
  into snapshot
  from public.deliveries d left join public.couriers c on c.user_id=d.user_id and c.id=d.courier_id
  where d.user_id=current_user_id and d.business_date=p_date and d.status in('Entregue','Cancelada');

  details:=jsonb_build_object('totalDeliveries',delivered_count,'totalOrderValue',total_order_value,'totalFees',total_fees,
    'cancelledDeliveries',cancelled_count,'cancelledFees',cancelled_fees,'pending',pending_count,'payments',payments,'couriers',couriers);

  perform set_config('xburguer.closing_write','1',true);
  insert into public.daily_closings(user_id,date,closed_at,reopened_at,details_v2,delivery_snapshot_v1,legacy_payload)
  values(current_user_id,p_date,coalesce(existing.closed_at,now()),null,details,snapshot,
    jsonb_build_object('date',p_date,'closedAt',coalesce(existing.closed_at,now()),'detailsV2',details,'deliverySnapshotV1',snapshot))
  on conflict(user_id,date) do update set
    closed_at=coalesce(public.daily_closings.closed_at,excluded.closed_at),reopened_at=null,
    details_v2=excluded.details_v2,delivery_snapshot_v1=excluded.delivery_snapshot_v1,legacy_payload=excluded.legacy_payload
  returning jsonb_build_object('date',date,'closedAt',closed_at,'detailsV2',details_v2,'deliverySnapshotV1',delivery_snapshot_v1) into result;

  select min(d.business_date) into next_business_date
  from public.deliveries d
  where d.user_id=current_user_id and not exists(
    select 1 from public.daily_closings c where c.user_id=d.user_id and c.date=d.business_date
  );
  if next_business_date is null then next_business_date:=greatest(business_today,p_date+1); end if;

  update public.app_settings set active_business_date=next_business_date,updated_at=now()
  where user_id=current_user_id;
  return result;
end;
$$;

create or replace function public.xb_finalize_day_explicit(p_date date,p_allow_pending boolean default false)
returns jsonb language plpgsql security definer set search_path=''
as $$ declare current_user_id uuid:=auth.uid();
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  return public.xb_finalize_day_internal(p_date,p_allow_pending);
end; $$;

create or replace function public.xb_reopen_day(p_date date)
returns boolean language plpgsql set search_path=''
as $$ declare current_user_id uuid:=auth.uid(); deleted_count integer;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  if p_date is null then raise exception 'Data do fechamento é obrigatória'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(current_user_id::text || ':' || p_date::text,0));
  perform set_config('xburguer.closing_write','1',true);
  delete from public.daily_closings where user_id=current_user_id and date=p_date;
  get diagnostics deleted_count=row_count;
  if deleted_count>0 then update public.app_settings set active_business_date=p_date,updated_at=now() where user_id=current_user_id; end if;
  return deleted_count>0;
end; $$;

create or replace function public.xb_delete_delivery(p_id text)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare current_user_id uuid:=auth.uid(); deleted_row public.deliveries%rowtype; deleted_count integer:=0;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  if nullif(btrim(coalesce(p_id,'')),'') is null then raise exception 'Entrega inválida'; end if;
  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(current_user_id::text || ':delivery-delete:' || p_id,0));
  select * into deleted_row from public.deliveries where user_id=current_user_id and id=p_id for update;
  if found then
    insert into public.delivery_tombstones(user_id,delivery_id,code,payload,deleted_at)
    values(current_user_id,deleted_row.id,deleted_row.code,to_jsonb(deleted_row),now())
    on conflict(user_id,delivery_id) do update set code=excluded.code,payload=excluded.payload,deleted_at=excluded.deleted_at;
    delete from public.deliveries where user_id=current_user_id and id=p_id;
    get diagnostics deleted_count=row_count;
  end if;
  return jsonb_build_object('deleted',deleted_count>0,'deliveryId',p_id,'code',deleted_row.code,'recoverable',deleted_count>0);
end; $$;

create or replace function public.xb_list_deleted_deliveries()
returns jsonb language plpgsql security definer set search_path=''
as $$
declare current_user_id uuid:=auth.uid(); result jsonb;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  select coalesce(jsonb_agg(jsonb_build_object(
    'id',t.delivery_id,'code',t.code,'deletedAt',t.deleted_at,'businessDate',t.payload->>'business_date',
    'client',coalesce(t.payload->>'client',''),'address',coalesce(t.payload->>'address',''),
    'orderValue',coalesce((t.payload->>'order_value')::numeric,0),'status',coalesce(t.payload->>'status','')
  ) order by t.deleted_at desc),'[]'::jsonb) into result
  from public.delivery_tombstones t where t.user_id=current_user_id;
  return result;
end; $$;

create or replace function public.xb_restore_deleted_delivery(p_id text)
returns jsonb language plpgsql security definer set search_path=''
as $$
declare current_user_id uuid:=auth.uid(); payload jsonb; target_date date; existing public.deliveries%rowtype;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  select t.payload into payload from public.delivery_tombstones t
  where t.user_id=current_user_id and t.delivery_id=p_id for update;
  if payload is null then raise exception 'Entrega excluída não encontrada na lixeira'; end if;
  target_date:=(payload->>'business_date')::date;
  if exists(select 1 from public.daily_closings c where c.user_id=current_user_id and c.date=target_date) then
    raise exception 'O dia desta entrega está finalizado. Reabra o dia antes de restaurar o pedido.';
  end if;
  insert into public.deliveries(
    user_id,id,code,client,phone,address,reference,courier_id,fee,order_value,payment,change_for,notes,
    status,payment_confirmed_at,created_at,updated_at,business_date
  )
  values(
    current_user_id,p_id,(payload->>'code')::bigint,coalesce(payload->>'client',''),coalesce(payload->>'phone',''),
    coalesce(payload->>'address',''),coalesce(payload->>'reference',''),nullif(payload->>'courier_id',''),
    coalesce((payload->>'fee')::numeric,0),coalesce((payload->>'order_value')::numeric,0),coalesce(payload->>'payment','Dinheiro'),
    nullif(payload->>'change_for','')::numeric,coalesce(payload->>'notes',''),coalesce(payload->>'status','Aguardando'),
    nullif(payload->>'payment_confirmed_at','')::timestamptz,(payload->>'created_at')::timestamptz,
    (payload->>'updated_at')::timestamptz,target_date
  );
  delete from public.delivery_tombstones where user_id=current_user_id and delivery_id=p_id;
  select * into existing from public.deliveries where user_id=current_user_id and id=p_id;
  return jsonb_build_object(
    'id',existing.id,'code',existing.code,'client',existing.client,'phone',existing.phone,'address',existing.address,
    'reference',existing.reference,'courierId',existing.courier_id,'fee',existing.fee,'orderValue',existing.order_value,
    'payment',existing.payment,'changeFor',existing.change_for,'notes',existing.notes,'status',existing.status,
    'paymentConfirmedAt',existing.payment_confirmed_at,'createdAt',existing.created_at,'updatedAt',existing.updated_at,
    'businessDate',existing.business_date
  );
end; $$;

revoke execute on function public.xb_get_active_business_date() from public,anon;
revoke execute on function public.xb_create_delivery(text,text,text,text,text,text,numeric,text,numeric,text) from public,anon;
revoke execute on function public.xb_list_deleted_deliveries() from public,anon;
revoke execute on function public.xb_restore_deleted_delivery(text) from public,anon;
revoke execute on function public.xb_delete_delivery(text) from public,anon;
revoke execute on function public.xb_finalize_day_explicit(date,boolean) from public,anon;
revoke execute on function public.xb_reopen_day(date) from public,anon;

grant execute on function public.xb_get_active_business_date() to authenticated;
grant execute on function public.xb_create_delivery(text,text,text,text,text,text,numeric,text,numeric,text) to authenticated;
grant execute on function public.xb_list_deleted_deliveries() to authenticated;
grant execute on function public.xb_restore_deleted_delivery(text) to authenticated;
grant execute on function public.xb_delete_delivery(text) to authenticated;
grant execute on function public.xb_finalize_day_explicit(date,boolean) to authenticated;
grant execute on function public.xb_reopen_day(date) to authenticated;


-- Fonte: supabase/migrations/20260918_protect_closed_delivery_days_v10.sql
-- Impede alterar ou apagar uma entrega de dia já finalizado.
-- O fechamento passa a ser uma fronteira de integridade: para corrigir, primeiro reabra o dia.

create or replace function public.xb_guard_delivery_closed_day()
returns trigger
language plpgsql
set search_path=''
as $$
declare
  allow_internal text := coalesce(current_setting('xburguer.closing_write', true),'');
  current_user_id uuid := auth.uid();
  target_date date;
begin
  if allow_internal = '1' then
    if tg_op='INSERT' then return new; end if;
    if tg_op='DELETE' then return old; end if;
    return new;
  end if;

  if tg_op='INSERT' then
    if new.user_id is null then raise exception 'Usuário da entrega é obrigatório'; end if;
    if new.business_date is null then new.business_date := public.xb_get_active_business_date(); end if;
    target_date := new.business_date;
  else
    target_date := old.business_date;
    if tg_op='UPDATE' and new.business_date is distinct from old.business_date then
      raise exception 'O dia comercial da entrega não pode ser alterado. Reabra o dia e use o fluxo de correção.';
    end if;
  end if;

  if exists(
    select 1 from public.daily_closings c
    where c.user_id=coalesce(old.user_id,new.user_id) and c.date=target_date
  ) then
    raise exception 'O dia % já foi finalizado. Reabra o dia antes de alterar esta entrega.',target_date;
  end if;

  if current_user_id is not null and coalesce(old.user_id,new.user_id) <> current_user_id then
    raise exception 'A entrega pertence a outro usuário.';
  end if;

  if tg_op='DELETE' then return old; end if;
  return new;
end;
$$;

drop trigger if exists xb_guard_delivery_closed_day_trg on public.deliveries;
create trigger xb_guard_delivery_closed_day_trg
before insert or update or delete on public.deliveries
for each row execute function public.xb_guard_delivery_closed_day();

revoke execute on function public.xb_guard_delivery_closed_day() from public,anon,authenticated;


-- Fonte: supabase/migrations/20260918_align_backup_and_closing_validation_with_business_date_v11.sql
-- Alinha importação/restauração de backup ao dia comercial persistente.
-- Snapshots antigos continuam compatíveis: businessDate é usado quando existe e
-- createdAt é usado como fallback.

create or replace function public.xb_import_closing(
  p_date date,p_closed_at timestamptz,p_details jsonb,p_snapshot jsonb
)
returns boolean language plpgsql set search_path='public'
as $$
declare current_user_id uuid:=auth.uid(); wrong_date_count integer:=0;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  if p_date is null then raise exception 'Data do fechamento é obrigatória'; end if;
  if p_details is null or p_snapshot is null then raise exception 'Dados do fechamento são obrigatórios'; end if;
  if not public.xb_closing_is_consistent(p_details,p_snapshot) then raise exception 'Fechamento importado está inconsistente'; end if;

  begin
    select count(*) into wrong_date_count
    from jsonb_array_elements(p_snapshot) x
    where coalesce(nullif(x->>'businessDate',''),nullif(x->>'business_date','')) is not null
      and coalesce(nullif(x->>'businessDate',''),nullif(x->>'business_date',''))::date <> p_date;
  exception when others then
    raise exception 'Snapshot do fechamento possui data comercial inválida';
  end;

  if wrong_date_count>0 then raise exception 'Snapshot do fechamento contém registro de outra data'; end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(current_user_id::text || ':' || p_date::text,0));
  perform set_config('xburguer.closing_write','1',true);

  insert into public.daily_closings(user_id,date,closed_at,reopened_at,details_v2,delivery_snapshot_v1,legacy_payload)
  values(current_user_id,p_date,coalesce(p_closed_at,now()),null,p_details,p_snapshot,
    jsonb_build_object('date',p_date,'closedAt',coalesce(p_closed_at,now()),'detailsV2',p_details,'deliverySnapshotV1',p_snapshot))
  on conflict(user_id,date) do update set
    closed_at=excluded.closed_at,reopened_at=null,details_v2=excluded.details_v2,
    delivery_snapshot_v1=excluded.delivery_snapshot_v1,legacy_payload=excluded.legacy_payload;
  return true;
end;
$$;

create or replace function public.xb_restore_backup(
  p_settings jsonb,p_couriers jsonb,p_deliveries jsonb,p_closings jsonb
)
returns jsonb language plpgsql set search_path='public'
as $$
declare
  current_user_id uuid:=auth.uid(); item jsonb; closing_date date; details jsonb; snapshot jsonb;
  wrong_date_count integer; delivery_count integer:=0; courier_count integer:=0; closing_count integer:=0;
  maximum_code bigint:=0; requested_next bigint:=1; active_date date;
  today date:=(now() at time zone 'America/Sao_Paulo')::date;
begin
  if current_user_id is null then raise exception 'Usuário não autenticado'; end if;
  if p_couriers is null or jsonb_typeof(p_couriers)<>'array'
     or p_deliveries is null or jsonb_typeof(p_deliveries)<>'array'
     or p_closings is null or jsonb_typeof(p_closings)<>'array'
  then raise exception 'Backup possui estrutura inválida'; end if;

  perform pg_catalog.pg_advisory_xact_lock(pg_catalog.hashtextextended(current_user_id::text || ':backup-restore',0));
  perform set_config('xburguer.closing_write','1',true);
  delete from public.daily_closings where user_id=current_user_id;
  delete from public.deliveries where user_id=current_user_id;
  delete from public.couriers where user_id=current_user_id;

  for item in select value from jsonb_array_elements(p_couriers) loop
    if btrim(coalesce(item->>'id',''))='' or btrim(coalesce(item->>'name',''))='' then raise exception 'Backup possui entregador sem ID ou nome'; end if;
    insert into public.couriers(user_id,id,name,phone,fee,active,created_at,updated_at)
    values(current_user_id,item->>'id',item->>'name',coalesce(item->>'phone',''),
      coalesce(nullif(item->>'fee','')::numeric,0),coalesce(nullif(item->>'active','')::boolean,true),
      coalesce(nullif(item->>'createdAt','')::timestamptz,now()),
      coalesce(nullif(item->>'updatedAt','')::timestamptz,nullif(item->>'createdAt','')::timestamptz,now()));
    courier_count:=courier_count+1;
  end loop;

  for item in select value from jsonb_array_elements(p_deliveries) loop
    if btrim(coalesce(item->>'id',''))='' then raise exception 'Backup possui entrega sem ID'; end if;
    if nullif(item->>'createdAt','') is null then raise exception 'Backup possui entrega sem data de criação'; end if;
    insert into public.deliveries(
      user_id,id,code,client,phone,address,reference,courier_id,fee,order_value,payment,change_for,notes,
      status,payment_confirmed_at,created_at,updated_at,business_date
    )
    values(current_user_id,item->>'id',(item->>'code')::bigint,coalesce(item->>'client',''),coalesce(item->>'phone',''),
      coalesce(item->>'address',''),coalesce(item->>'reference',''),nullif(item->>'courierId',''),
      coalesce(nullif(item->>'fee','')::numeric,0),coalesce(nullif(item->>'orderValue','')::numeric,0),
      coalesce(nullif(item->>'payment',''),'Dinheiro'),nullif(item->>'changeFor','')::numeric,coalesce(item->>'notes',''),
      case when item->>'status'='Em rota' then 'Aguardando' else coalesce(nullif(item->>'status',''),'Aguardando') end,
      nullif(item->>'paymentConfirmedAt','')::timestamptz,(item->>'createdAt')::timestamptz,
      coalesce(nullif(item->>'updatedAt','')::timestamptz,(item->>'createdAt')::timestamptz),
      coalesce(nullif(item->>'businessDate','')::date,(item->>'createdAt')::timestamptz at time zone 'America/Sao_Paulo')::date);
    delivery_count:=delivery_count+1;
  end loop;

  select coalesce(max(code),0) into maximum_code from public.deliveries where user_id=current_user_id;
  begin requested_next:=greatest(1,coalesce(nullif(p_settings->>'nextDeliveryCode','')::bigint,1)); exception when others then requested_next:=1; end;

  insert into public.app_settings(user_id,store_name,default_fee,next_delivery_code,active_business_date)
  values(current_user_id,coalesce(nullif(btrim(p_settings->>'storeName'),''),'X-Burguer Entregas'),
    greatest(0,coalesce(nullif(p_settings->>'defaultFee','')::numeric,0)),
    greatest(maximum_code+1,requested_next,1),today)
  on conflict(user_id) do update set
    store_name=excluded.store_name,default_fee=excluded.default_fee,next_delivery_code=excluded.next_delivery_code,updated_at=now();

  for item in select value from jsonb_array_elements(p_closings) loop
    if nullif(item->>'date','') is null then raise exception 'Backup possui fechamento sem data'; end if;
    closing_date:=(item->>'date')::date; details:=item->'detailsV2'; snapshot:=item->'deliverySnapshotV1';
    if details is null or snapshot is null or jsonb_typeof(snapshot)<>'array' then
      perform public.xb_finalize_day(closing_date,false); closing_count:=closing_count+1; continue;
    end if;
    if not public.xb_closing_is_consistent(details,snapshot) then raise exception 'Fechamento % está inconsistente no backup',closing_date; end if;
    begin
      select count(*) into wrong_date_count
      from jsonb_array_elements(snapshot) x
      where coalesce(nullif(x->>'businessDate',''),nullif(x->>'business_date','')) is not null
        and coalesce(nullif(x->>'businessDate',''),nullif(x->>'business_date',''))::date <> closing_date;
    exception when others then raise exception 'Fechamento % possui data comercial inválida no snapshot',closing_date; end;
    if wrong_date_count>0 then raise exception 'Fechamento % contém registro de outra data',closing_date; end if;

    insert into public.daily_closings(user_id,date,closed_at,reopened_at,details_v2,delivery_snapshot_v1,legacy_payload)
    values(current_user_id,closing_date,coalesce(nullif(item->>'closedAt','')::timestamptz,now()),null,details,snapshot,item);
    closing_count:=closing_count+1;
  end loop;

  select min(d.business_date) into active_date
  from public.deliveries d
  where d.user_id=current_user_id and not exists(
    select 1 from public.daily_closings c where c.user_id=d.user_id and c.date=d.business_date);
  active_date:=coalesce(active_date,greatest(today,coalesce((select max(c.date)+1 from public.daily_closings c where c.user_id=current_user_id),today)));
  update public.app_settings set active_business_date=active_date,updated_at=now() where user_id=current_user_id;

  return jsonb_build_object('deliveries',delivery_count,'couriers',courier_count,'closings',closing_count,
    'nextDeliveryCode',greatest(maximum_code+1,requested_next,1),'activeBusinessDate',active_date);
end;
$$;

revoke execute on function public.xb_import_closing(date,timestamptz,jsonb,jsonb) from public,anon;
grant execute on function public.xb_import_closing(date,timestamptz,jsonb,jsonb) to authenticated;
revoke execute on function public.xb_restore_backup(jsonb,jsonb,jsonb,jsonb) from public,anon;
grant execute on function public.xb_restore_backup(jsonb,jsonb,jsonb,jsonb) to authenticated;


-- Fonte: supabase/migrations/20261204_add_lightweight_sync_revision_v1.sql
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


-- Fonte: supabase/migrations/20261204_batch_sync_revision_updates.sql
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


-- Fonte: supabase/migrations/20261204_incremental_sync_changes.sql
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
