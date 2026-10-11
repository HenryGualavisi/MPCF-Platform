-- ============================================================
-- MPCF-040 - CULTIVO / COSECHA V1
-- TRAZIX HG / MPCF Platform
--
-- Estado: PREPARADO (SQL versionado). Ejecucion NO CONFIRMADA.
-- Requiere: MPCF-038, MPCF-039.
--
-- Modelo: multiples eventos de cosecha por siembra. Lote, proveedor de semilla,
-- variedad y fecha de siembra se HEREDAN de cultivo_plantings (no se duplican).
--
-- Formula de saldo (explicita, plantas muertas contadas una sola vez):
--   plants_available = planted_count - initial_dead_count
--   plants_pending   = plants_available - SUM(plants_harvested) - SUM(post_establishment_loss)
--                      (solo eventos REGISTRADA; los ANULADOS no cuentan)
--   plants_pending >= 0 siempre (trigger con bloqueo de la siembra).
-- Mortalidad de establecimiento (initial_dead_count) y merma posterior
-- (post_establishment_loss) son datos distintos.
-- El peso declarado en origen NUNCA se sobrescribe con el verificado (MPCF-041).
-- ============================================================

create table public.cultivo_harvest_events (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null,
  planting_id uuid not null references public.cultivo_plantings(id),
  request_id uuid not null,
  harvest_date date not null,
  biomass_type text not null,
  plants_harvested integer not null,
  post_establishment_loss integer not null default 0,
  declared_weight_kg numeric,
  planned_big_bag_count integer,
  expected_delivery_date date,
  traceability_reference text,
  observations text,
  status text not null default 'REGISTRADA',
  created_by uuid not null,
  created_at timestamptz not null default now(),
  voided_by uuid,
  voided_at timestamptz,
  void_reason text,
  constraint cultivo_harvest_type_check check (biomass_type in ('FRESCA', 'SECA')),
  constraint cultivo_harvest_counts_check check (
    plants_harvested >= 0 and post_establishment_loss >= 0
    and (plants_harvested + post_establishment_loss) > 0
    and (declared_weight_kg is null or declared_weight_kg > 0)
    and (planned_big_bag_count is null or planned_big_bag_count >= 1)
  ),
  constraint cultivo_harvest_status_check check (status in ('REGISTRADA', 'ANULADA')),
  constraint cultivo_harvest_void_check check (
    (status = 'ANULADA' and voided_at is not null and voided_by is not null and void_reason is not null)
    or (status = 'REGISTRADA' and voided_at is null and voided_by is null and void_reason is null)
  )
);
create unique index cultivo_harvest_org_request_uidx
  on public.cultivo_harvest_events(organization_id, request_id);
create index cultivo_harvest_planting_idx
  on public.cultivo_harvest_events(planting_id, harvest_date);

alter table public.cultivo_harvest_events enable row level security;
revoke all on public.cultivo_harvest_events from public, anon, authenticated;

-- El saldo nunca puede quedar negativo (concurrencia: bloquea la siembra).
create or replace function private.cultivo_harvest_balance_guard()
returns trigger
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_available integer;
  v_used integer;
  v_planting_date date;
begin
  if tg_op = 'DELETE' then raise exception 'HARVEST_DELETE_FORBIDDEN: use anulacion con motivo'; end if;
  if tg_op = 'UPDATE' then
    if (to_jsonb(new) - 'status' - 'voided_by' - 'voided_at' - 'void_reason' - 'planned_big_bag_count' - 'declared_weight_kg' - 'expected_delivery_date' - 'traceability_reference' - 'observations')
       is distinct from
       (to_jsonb(old) - 'status' - 'voided_by' - 'voided_at' - 'void_reason' - 'planned_big_bag_count' - 'declared_weight_kg' - 'expected_delivery_date' - 'traceability_reference' - 'observations') then
      raise exception 'HARVEST_IMMUTABLE: anule el evento y registre uno nuevo';
    end if;
    if old.status = 'ANULADA' then raise exception 'HARVEST_ALREADY_VOID'; end if;
  end if;

  select planted_count - initial_dead_count, planting_date into v_available, v_planting_date
  from public.cultivo_plantings where id = new.planting_id for update;
  if new.harvest_date < v_planting_date then
    raise exception 'VALIDATION: harvest_date cannot precede planting_date';
  end if;
  if new.status = 'REGISTRADA' then
    select coalesce(sum(plants_harvested + post_establishment_loss), 0) into v_used
    from public.cultivo_harvest_events
    where planting_id = new.planting_id and status = 'REGISTRADA' and id <> new.id;
    if v_used + new.plants_harvested + new.post_establishment_loss > v_available then
      raise exception 'BALANCE_EXCEEDED: pending plants %, requested %',
        v_available - v_used, new.plants_harvested + new.post_establishment_loss;
    end if;
  end if;
  return new;
end;
$$;
revoke all on function private.cultivo_harvest_balance_guard() from public, anon, authenticated;

create trigger cultivo_harvest_balance_guard
  before insert or update or delete on public.cultivo_harvest_events
  for each row execute function private.cultivo_harvest_balance_guard();

-- Las correcciones de la siembra no pueden dejar el saldo por debajo de lo ya cosechado.
create or replace function private.cultivo_planting_balance_guard()
returns trigger
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_used integer;
begin
  if new.planted_count is distinct from old.planted_count
     or new.initial_dead_count is distinct from old.initial_dead_count then
    select coalesce(sum(plants_harvested + post_establishment_loss), 0) into v_used
    from public.cultivo_harvest_events where planting_id = new.id and status = 'REGISTRADA';
    if new.planted_count - new.initial_dead_count < v_used then
      raise exception 'BALANCE_EXCEEDED: correction leaves available plants below harvested+loss (%)', v_used;
    end if;
  end if;
  if new.planting_date is distinct from old.planting_date and exists (
    select 1 from public.cultivo_harvest_events
    where planting_id = new.id and status = 'REGISTRADA' and harvest_date < new.planting_date
  ) then
    raise exception 'VALIDATION: planting_date would follow an existing harvest_date';
  end if;
  return new;
end;
$$;
revoke all on function private.cultivo_planting_balance_guard() from public, anon, authenticated;

create trigger cultivo_plantings_balance_guard
  before update on public.cultivo_plantings
  for each row execute function private.cultivo_planting_balance_guard();

-- Reemplaza el JSON derivado de MPCF-038 agregando saldo y totales.
create or replace function private.cultivo_planting_json(r public.cultivo_plantings)
returns jsonb
language sql
stable
security definer
set search_path = public, private, pg_catalog
as $$
  select (to_jsonb(r) - 'request_id') || jsonb_build_object(
    'germination_pct',
      case when r.seeds_sent > 0 then round(r.seeds_germinated * 100.0 / r.seeds_sent, 2) end,
    'initial_mortality_pct',
      case when r.planted_count > 0 then round(r.initial_dead_count * 100.0 / r.planted_count, 2) end,
    'plants_available', r.planted_count - r.initial_dead_count,
    'total_harvested', t.harvested,
    'total_post_establishment_loss', t.loss,
    'plants_pending', r.planted_count - r.initial_dead_count - t.harvested - t.loss
  )
  from (
    select coalesce(sum(e.plants_harvested), 0)::integer as harvested,
           coalesce(sum(e.post_establishment_loss), 0)::integer as loss
    from public.cultivo_harvest_events e
    where e.planting_id = r.id and e.status = 'REGISTRADA'
  ) t;
$$;
revoke all on function private.cultivo_planting_json(public.cultivo_plantings) from public, anon, authenticated;

create or replace function private.cultivo_harvest_json(r public.cultivo_harvest_events)
returns jsonb
language sql
stable
security definer
set search_path = public, private, pg_catalog
as $$
  select (to_jsonb(r) - 'request_id') || jsonb_build_object(
    'planting_code', p.planting_code,
    'lot_label', p.lot_label,
    'variety', p.variety,
    'planting_date', p.planting_date,
    'seed_supplier_name_declared', p.seed_supplier_name_declared
  )
  from public.cultivo_plantings p where p.id = r.planting_id;
$$;
revoke all on function private.cultivo_harvest_json(public.cultivo_harvest_events) from public, anon, authenticated;

create or replace function public.cultivo_register_harvest(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_org uuid;
  v_request uuid;
  v_planting public.cultivo_plantings%rowtype;
  v_existing public.cultivo_harvest_events%rowtype;
  v_row public.cultivo_harvest_events%rowtype;
  v_date date;
  v_type text;
begin
  v_org := private.cultivo_require_access('cultivo.write');
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'VALIDATION: payload must be an object';
  end if;
  v_request := private.cultivo_uuid(p_payload, 'request_id', true);
  select * into v_existing from public.cultivo_harvest_events
  where organization_id = v_org and request_id = v_request;
  if found then
    return private.cultivo_harvest_json(v_existing) || jsonb_build_object('idempotent_replay', true);
  end if;

  select * into v_planting from public.cultivo_plantings
  where id = private.cultivo_uuid(p_payload, 'planting_id', true) and organization_id = v_org for update;
  if not found then raise exception 'NOT_FOUND: planting'; end if;
  if v_planting.status <> 'ACTIVO' then raise exception 'PLANTING_CLOSED: cannot register harvest'; end if;

  v_date := private.cultivo_date(p_payload, 'harvest_date', true);
  if v_date > current_date then raise exception 'VALIDATION: harvest_date cannot be in the future'; end if;
  v_type := upper(private.cultivo_text(p_payload, 'biomass_type', true));
  if v_type not in ('FRESCA', 'SECA') then raise exception 'VALIDATION: biomass_type must be FRESCA or SECA'; end if;

  begin
    insert into public.cultivo_harvest_events(
      organization_id, planting_id, request_id, harvest_date, biomass_type,
      plants_harvested, post_establishment_loss, declared_weight_kg, planned_big_bag_count,
      expected_delivery_date, traceability_reference, observations, created_by
    ) values (
      v_org, v_planting.id, v_request, v_date, v_type,
      private.cultivo_numeric(p_payload, 'plants_harvested', true, true),
      coalesce(private.cultivo_numeric(p_payload, 'post_establishment_loss', true), 0),
      private.cultivo_numeric(p_payload, 'declared_weight_kg'),
      private.cultivo_numeric(p_payload, 'planned_big_bag_count', true, false, 1),
      private.cultivo_date(p_payload, 'expected_delivery_date'),
      case when jsonb_typeof(p_payload -> 'traceability_reference') = 'string'
                and trim(p_payload ->> 'traceability_reference') <> ''
           then p_payload ->> 'traceability_reference' end,
      private.cultivo_text(p_payload, 'observations'), auth.uid()
    ) returning * into v_row;
  exception when check_violation then
    raise exception 'VALIDATION: invalid harvest values (counts must be positive; weight > 0; bags >= 1)';
  end;

  perform private.cultivo_audit(v_org, 'HARVEST', v_row.id, 'CREATE', null, null, to_jsonb(v_row) - 'request_id');
  return private.cultivo_harvest_json(v_row) || jsonb_build_object('idempotent_replay', false);
end;
$$;

create or replace function public.cultivo_get_harvests(p_planting_id uuid)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_org uuid := private.cultivo_require_access('cultivo.read');
begin
  return coalesce((
    select jsonb_agg(private.cultivo_harvest_json(e) order by e.harvest_date, e.created_at)
    from public.cultivo_harvest_events e
    where e.organization_id = v_org and e.planting_id = p_planting_id
  ), '[]'::jsonb);
end;
$$;

create or replace function public.cultivo_close_planting(p_planting_id uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_org uuid := private.cultivo_require_access('cultivo.write');
  v_old public.cultivo_plantings%rowtype;
  v_new public.cultivo_plantings%rowtype;
  v_pending integer;
begin
  if nullif(trim(coalesce(p_reason, '')), '') is null then raise exception 'VALIDATION: reason is required'; end if;
  select * into v_old from public.cultivo_plantings
  where id = p_planting_id and organization_id = v_org for update;
  if not found then raise exception 'NOT_FOUND: planting'; end if;
  if v_old.status = 'CERRADO' then raise exception 'PLANTING_CLOSED: already closed'; end if;
  v_pending := (private.cultivo_planting_json(v_old) ->> 'plants_pending')::integer;
  if v_pending <> 0 then
    raise exception 'BALANCE_PENDING: % plants pending; closure with pending balance is a pending business decision', v_pending;
  end if;
  update public.cultivo_plantings set status = 'CERRADO', closed_by = auth.uid(), closed_at = now()
  where id = v_old.id returning * into v_new;
  perform private.cultivo_audit(v_org, 'PLANTING', v_new.id, 'CLOSE', trim(p_reason),
    jsonb_build_object('status', v_old.status), jsonb_build_object('status', v_new.status));
  return private.cultivo_planting_json(v_new);
end;
$$;

revoke all on function public.cultivo_register_harvest(jsonb) from public, anon;
revoke all on function public.cultivo_get_harvests(uuid) from public, anon;
revoke all on function public.cultivo_close_planting(uuid, text) from public, anon;
grant execute on function public.cultivo_register_harvest(jsonb) to authenticated;
grant execute on function public.cultivo_get_harvests(uuid) to authenticated;
grant execute on function public.cultivo_close_planting(uuid, text) to authenticated;

insert into public.schema_migrations (migration_code, migration_name, executed_by, notes)
select 'MPCF-040', 'CULTIVO_COSECHA_V1', auth.uid(),
  'Eventos de cosecha multiples, saldo de plantas con bloqueo, cierre de siembra.'
where not exists (select 1 from public.schema_migrations where migration_code = 'MPCF-040');

select 'MPCF-040 CULTIVO COSECHA V1 PREPARED - NOT EXECUTED' as result;

-- Rollback (solo con autorizacion explicita; destruye datos de cosecha):
-- drop function public.cultivo_close_planting(uuid, text);
-- drop function public.cultivo_get_harvests(uuid);
-- drop function public.cultivo_register_harvest(jsonb);
-- drop trigger cultivo_plantings_balance_guard on public.cultivo_plantings;
-- drop table public.cultivo_harvest_events;
-- (restaurar private.cultivo_planting_json de MPCF-038)
