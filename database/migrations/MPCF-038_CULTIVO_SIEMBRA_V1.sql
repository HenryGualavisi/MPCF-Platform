-- ============================================================
-- MPCF-038 - CULTIVO / SIEMBRA V1
-- TRAZIX HG / MPCF Platform
--
-- Estado: PREPARADO (SQL versionado). Ejecucion NO CONFIRMADA.
-- Requiere: profiles, organizations, permissions, schema_migrations,
-- agricultural_lots (MPCF-001..015 ejecutadas, SQL no versionado) y
-- private.current_user_has_permission (usada por MPCF-019 en adelante).
--
-- Objetivo:
-- 1) Registro maestro de SIEMBRA (un registro por ciclo de cultivo).
-- 2) Bitacora de auditoria append-only compartida por MPCF-039..041.
-- 3) Permisos cultivo.read / cultivo.write.
-- 4) RPC transaccionales e idempotentes; sin acceso directo a tablas.
--
-- Decisiones de diseno:
-- - No se modifica agricultural_lots (esquema real no versionado). Solo se
--   enlaza opcionalmente por agricultural_lot_id y se conserva el lote
--   operativo original en lot_label.
-- - Porcentajes y plantas disponibles se CALCULAN; no se almacenan.
-- - plantas_disponibles = planted_count - initial_dead_count. El saldo
--   pendiente (con cosechas y merma) se define en MPCF-040.
-- - Los historicos del Excel NO se importan: las definiciones de
--   # PLANTAS SEMBRADAS / MUERTAS / EN CRECIMIENTO / EFECTIVAS no coinciden.
-- - La restriccion a ECUACANNABIS queda aislada en
--   private.cultivo_allowed_organization (decision de negocio pendiente).
-- ============================================================

insert into public.permissions (code, resource, action, description)
values
  ('cultivo.read', 'cultivo', 'read', 'Permite consultar siembras, fertilizaciones, cosechas y prealertas de Cultivo.'),
  ('cultivo.write', 'cultivo', 'write', 'Permite registrar y corregir siembras, fertilizaciones, cosechas y prealertas de Cultivo.')
on conflict (code) do nothing;

create sequence if not exists public.cultivo_planting_code_seq;
revoke all on sequence public.cultivo_planting_code_seq from public, anon, authenticated;

-- ------------------------------------------------------------
-- Auditoria append-only
-- ------------------------------------------------------------
create table public.cultivo_audit_log (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null,
  entity_type text not null,
  entity_id uuid not null,
  action text not null,
  actor_id uuid not null,
  occurred_at timestamptz not null default now(),
  reason text,
  old_values jsonb,
  new_values jsonb
);
create index cultivo_audit_log_entity_idx
  on public.cultivo_audit_log(entity_type, entity_id, occurred_at);

create or replace function private.cultivo_audit_immutable()
returns trigger
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
begin
  raise exception 'AUDIT_IMMUTABLE: cultivo_audit_log is append-only';
end;
$$;
revoke all on function private.cultivo_audit_immutable() from public, anon, authenticated;

create trigger cultivo_audit_log_immutable
before update or delete on public.cultivo_audit_log
for each row execute function private.cultivo_audit_immutable();

-- ------------------------------------------------------------
-- SIEMBRA: registro maestro
-- ------------------------------------------------------------
create table public.cultivo_plantings (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null,
  planting_code text not null,
  request_id uuid not null,
  agricultural_lot_id uuid references public.agricultural_lots(id),
  lot_label text not null,
  valve_number text not null,
  beds_per_valve integer not null,
  seed_supplier_organization_id uuid not null references public.organizations(id),
  seed_supplier_name_declared text not null,
  seeds_sent integer not null,
  seeds_germinated integer not null,
  planted_count integer not null,
  initial_dead_count integer not null,
  variety text not null,
  seed_value numeric,
  planting_date date not null,
  cycle text not null,
  seed_origin text,
  mulch text,
  plant_spacing_cm numeric,
  plants_per_bed integer,
  lights_per_valve integer,
  light_start_date date,
  light_end_date date,
  external_reference text,
  observations text,
  status text not null default 'ACTIVO',
  created_by uuid not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  closed_by uuid,
  closed_at timestamptz,
  constraint cultivo_plantings_code_check check (planting_code ~ '^[A-Z0-9][A-Z0-9._-]{0,39}$'),
  constraint cultivo_plantings_counts_check check (
    beds_per_valve >= 0 and seeds_sent >= 0 and seeds_germinated >= 0
    and planted_count >= 0 and initial_dead_count >= 0
    and (plants_per_bed is null or plants_per_bed >= 0)
    and (lights_per_valve is null or lights_per_valve >= 0)
    and (seed_value is null or seed_value >= 0)
    and (plant_spacing_cm is null or plant_spacing_cm >= 0)
  ),
  constraint cultivo_plantings_germination_check check (seeds_germinated <= seeds_sent),
  constraint cultivo_plantings_mortality_check check (initial_dead_count <= planted_count),
  constraint cultivo_plantings_light_dates_check check (
    light_start_date is null or light_end_date is null or light_end_date >= light_start_date
  ),
  constraint cultivo_plantings_status_check check (status in ('ACTIVO', 'CERRADO')),
  constraint cultivo_plantings_closed_check check (
    (status = 'CERRADO' and closed_at is not null and closed_by is not null)
    or (status = 'ACTIVO' and closed_at is null and closed_by is null)
  )
);
create unique index cultivo_plantings_org_code_uidx
  on public.cultivo_plantings(organization_id, planting_code);
create unique index cultivo_plantings_org_request_uidx
  on public.cultivo_plantings(organization_id, request_id);
create index cultivo_plantings_org_status_idx
  on public.cultivo_plantings(organization_id, status, planting_date desc);

create or replace function private.cultivo_touch_updated_at()
returns trigger
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
begin
  new.updated_at := now();
  return new;
end;
$$;
revoke all on function private.cultivo_touch_updated_at() from public, anon, authenticated;

create trigger cultivo_plantings_updated_at
before update on public.cultivo_plantings
for each row execute function private.cultivo_touch_updated_at();

-- El codigo maestro no se modifica silenciosamente (ni por SQL directo).
create or replace function private.cultivo_planting_code_guard()
returns trigger
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
begin
  if new.planting_code is distinct from old.planting_code
     or new.organization_id is distinct from old.organization_id
     or new.request_id is distinct from old.request_id then
    raise exception 'VALIDATION: planting_code, organization_id and request_id are immutable';
  end if;
  return new;
end;
$$;
revoke all on function private.cultivo_planting_code_guard() from public, anon, authenticated;

create trigger cultivo_plantings_code_guard
before update on public.cultivo_plantings
for each row execute function private.cultivo_planting_code_guard();

alter table public.cultivo_audit_log enable row level security;
alter table public.cultivo_plantings enable row level security;
revoke all on public.cultivo_audit_log from public, anon, authenticated;
revoke all on public.cultivo_plantings from public, anon, authenticated;

-- ------------------------------------------------------------
-- Helpers privados
-- ------------------------------------------------------------
-- Punto unico para la restriccion de organizacion operadora.
create or replace function private.cultivo_allowed_organization(p_organization_id uuid)
returns boolean
language sql
stable
security definer
set search_path = public, private, pg_catalog
as $$
  select exists (
    select 1 from public.organizations o
    where o.id = p_organization_id and o.code = 'ECUACANNABIS'
  );
$$;
revoke all on function private.cultivo_allowed_organization(uuid) from public, anon, authenticated;

create or replace function private.cultivo_require_access(p_permission text)
returns uuid
language plpgsql
stable
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_user uuid := auth.uid();
  v_organization_id uuid;
begin
  if v_user is null then raise exception 'AUTH_REQUIRED'; end if;
  if not private.current_user_has_permission(p_permission) then
    raise exception 'PERMISSION_DENIED: %', p_permission;
  end if;
  select p.organization_id into v_organization_id
  from public.profiles p where p.id = v_user;
  if v_organization_id is null then raise exception 'ORGANIZATION_REQUIRED'; end if;
  if not private.cultivo_allowed_organization(v_organization_id) then
    raise exception 'ORGANIZATION_NOT_ALLOWED: Cultivo is restricted to ECUACANNABIS';
  end if;
  return v_organization_id;
end;
$$;
revoke all on function private.cultivo_require_access(text) from public, anon, authenticated;

create or replace function private.cultivo_audit(
  p_organization_id uuid, p_entity_type text, p_entity_id uuid,
  p_action text, p_reason text, p_old jsonb, p_new jsonb
)
returns void
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
begin
  insert into public.cultivo_audit_log(
    organization_id, entity_type, entity_id, action, actor_id, reason, old_values, new_values
  ) values (
    p_organization_id, p_entity_type, p_entity_id, p_action, auth.uid(), p_reason, p_old, p_new
  );
end;
$$;
revoke all on function private.cultivo_audit(uuid, text, uuid, text, text, jsonb, jsonb) from public, anon, authenticated;

create or replace function private.cultivo_text(p jsonb, k text, p_required boolean default false)
returns text
language plpgsql
immutable
set search_path = public, private, pg_catalog
as $$
declare
  v jsonb := p -> k;
  t text;
begin
  if v is null or jsonb_typeof(v) = 'null' then
    if p_required then raise exception 'VALIDATION: % is required', k; end if;
    return null;
  end if;
  if jsonb_typeof(v) <> 'string' then raise exception 'VALIDATION: % must be text', k; end if;
  t := nullif(trim(v #>> '{}'), '');
  if t is null and p_required then raise exception 'VALIDATION: % is required', k; end if;
  return t;
end;
$$;

create or replace function private.cultivo_numeric(
  p jsonb, k text, p_integer boolean default false,
  p_required boolean default false, p_min numeric default 0
)
returns numeric
language plpgsql
immutable
set search_path = public, private, pg_catalog
as $$
declare
  v jsonb := p -> k;
  n numeric;
begin
  if v is null or jsonb_typeof(v) = 'null'
     or (jsonb_typeof(v) = 'string' and trim(v #>> '{}') = '') then
    if p_required then raise exception 'VALIDATION: % is required', k; end if;
    return null;
  end if;
  if jsonb_typeof(v) not in ('number', 'string') then
    raise exception 'VALIDATION: % must be numeric', k;
  end if;
  begin
    n := trim(v #>> '{}')::numeric;
  exception when others then
    raise exception 'VALIDATION: % must be numeric', k;
  end;
  if n = 'NaN'::numeric then raise exception 'VALIDATION: % must be numeric', k; end if;
  if p_integer and n <> trunc(n) then raise exception 'VALIDATION: % must be an integer', k; end if;
  if p_min is not null and n < p_min then raise exception 'VALIDATION: % must be >= %', k, p_min; end if;
  return n;
end;
$$;

create or replace function private.cultivo_date(p jsonb, k text, p_required boolean default false)
returns date
language plpgsql
immutable
set search_path = public, private, pg_catalog
as $$
declare
  t text := private.cultivo_text(p, k, p_required);
begin
  if t is null then return null; end if;
  begin
    return t::date;
  exception when others then
    raise exception 'VALIDATION: % must be a valid date', k;
  end;
end;
$$;

create or replace function private.cultivo_uuid(p jsonb, k text, p_required boolean default false)
returns uuid
language plpgsql
immutable
set search_path = public, private, pg_catalog
as $$
declare
  t text := private.cultivo_text(p, k, p_required);
begin
  if t is null then return null; end if;
  begin
    return t::uuid;
  exception when others then
    raise exception 'VALIDATION: % must be a valid uuid', k;
  end;
end;
$$;

revoke all on function private.cultivo_text(jsonb, text, boolean) from public, anon, authenticated;
revoke all on function private.cultivo_numeric(jsonb, text, boolean, boolean, numeric) from public, anon, authenticated;
revoke all on function private.cultivo_date(jsonb, text, boolean) from public, anon, authenticated;
revoke all on function private.cultivo_uuid(jsonb, text, boolean) from public, anon, authenticated;

create or replace function private.cultivo_validate_planting(r public.cultivo_plantings)
returns void
language plpgsql
immutable
set search_path = public, private, pg_catalog
as $$
begin
  if r.seeds_germinated > r.seeds_sent then
    raise exception 'VALIDATION: seeds_germinated cannot exceed seeds_sent';
  end if;
  if r.initial_dead_count > r.planted_count then
    raise exception 'VALIDATION: initial_dead_count cannot exceed planted_count';
  end if;
  if r.planting_date > current_date then
    raise exception 'VALIDATION: planting_date cannot be in the future';
  end if;
  if r.light_start_date is not null and r.light_end_date is not null
     and r.light_end_date < r.light_start_date then
    raise exception 'VALIDATION: light_end_date cannot precede light_start_date';
  end if;
end;
$$;
revoke all on function private.cultivo_validate_planting(public.cultivo_plantings) from public, anon, authenticated;

-- Derivados calculados (nunca almacenados). MPCF-040 reemplaza esta funcion
-- para agregar cosechas, merma y saldo pendiente.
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
    'plants_available', r.planted_count - r.initial_dead_count
  );
$$;
revoke all on function private.cultivo_planting_json(public.cultivo_plantings) from public, anon, authenticated;

-- ------------------------------------------------------------
-- RPC publicas
-- ------------------------------------------------------------
create or replace function public.cultivo_create_planting(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_org uuid;
  v_request uuid;
  v_code text;
  v_supplier_id uuid;
  v_supplier_name text;
  v_lot uuid;
  v_ref text;
  v_row public.cultivo_plantings%rowtype;
  v_existing public.cultivo_plantings%rowtype;
begin
  v_org := private.cultivo_require_access('cultivo.write');
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'VALIDATION: payload must be an object';
  end if;

  v_request := private.cultivo_uuid(p_payload, 'request_id', true);
  select * into v_existing from public.cultivo_plantings
  where organization_id = v_org and request_id = v_request;
  if found then
    return private.cultivo_planting_json(v_existing) || jsonb_build_object('idempotent_replay', true);
  end if;

  v_supplier_id := private.cultivo_uuid(p_payload, 'seed_supplier_organization_id', true);
  select o.name into v_supplier_name from public.organizations o
  where o.id = v_supplier_id and o.is_active = true;
  if v_supplier_name is null then
    raise exception 'VALIDATION: seed supplier must be an active organization';
  end if;

  v_lot := private.cultivo_uuid(p_payload, 'agricultural_lot_id', false);
  if v_lot is not null and not exists (select 1 from public.agricultural_lots where id = v_lot) then
    raise exception 'VALIDATION: agricultural lot not found';
  end if;

  v_code := upper(private.cultivo_text(p_payload, 'planting_code', false));
  if v_code is null then
    v_code := 'SIE-' || lpad(nextval('public.cultivo_planting_code_seq')::text, 5, '0');
  elsif v_code !~ '^[A-Z0-9][A-Z0-9._-]{0,39}$' then
    raise exception 'VALIDATION: planting_code has an invalid format';
  end if;

  -- REF-EXT se conserva exactamente como fue recibido.
  v_ref := case when jsonb_typeof(p_payload -> 'external_reference') = 'string'
                 and trim(p_payload ->> 'external_reference') <> ''
                then p_payload ->> 'external_reference' end;

  v_row.id := gen_random_uuid();
  v_row.organization_id := v_org;
  v_row.planting_code := v_code;
  v_row.request_id := v_request;
  v_row.agricultural_lot_id := v_lot;
  v_row.lot_label := private.cultivo_text(p_payload, 'lot_label', true);
  v_row.valve_number := private.cultivo_text(p_payload, 'valve_number', true);
  v_row.beds_per_valve := private.cultivo_numeric(p_payload, 'beds_per_valve', true, true);
  v_row.seed_supplier_organization_id := v_supplier_id;
  v_row.seed_supplier_name_declared := v_supplier_name;
  v_row.seeds_sent := private.cultivo_numeric(p_payload, 'seeds_sent', true, true);
  v_row.seeds_germinated := private.cultivo_numeric(p_payload, 'seeds_germinated', true, true);
  v_row.planted_count := private.cultivo_numeric(p_payload, 'planted_count', true, true);
  v_row.initial_dead_count := private.cultivo_numeric(p_payload, 'initial_dead_count', true, true);
  v_row.variety := private.cultivo_text(p_payload, 'variety', true);
  v_row.seed_value := private.cultivo_numeric(p_payload, 'seed_value');
  v_row.planting_date := private.cultivo_date(p_payload, 'planting_date', true);
  v_row.cycle := private.cultivo_text(p_payload, 'cycle', true);
  v_row.seed_origin := private.cultivo_text(p_payload, 'seed_origin');
  v_row.mulch := private.cultivo_text(p_payload, 'mulch');
  v_row.plant_spacing_cm := private.cultivo_numeric(p_payload, 'plant_spacing_cm');
  v_row.plants_per_bed := private.cultivo_numeric(p_payload, 'plants_per_bed', true);
  v_row.lights_per_valve := private.cultivo_numeric(p_payload, 'lights_per_valve', true);
  v_row.light_start_date := private.cultivo_date(p_payload, 'light_start_date');
  v_row.light_end_date := private.cultivo_date(p_payload, 'light_end_date');
  v_row.external_reference := v_ref;
  v_row.observations := private.cultivo_text(p_payload, 'observations');
  v_row.status := 'ACTIVO';
  v_row.created_by := auth.uid();
  perform private.cultivo_validate_planting(v_row);

  begin
    insert into public.cultivo_plantings(
      id, organization_id, planting_code, request_id, agricultural_lot_id, lot_label,
      valve_number, beds_per_valve, seed_supplier_organization_id, seed_supplier_name_declared,
      seeds_sent, seeds_germinated, planted_count, initial_dead_count, variety, seed_value,
      planting_date, cycle, seed_origin, mulch, plant_spacing_cm, plants_per_bed,
      lights_per_valve, light_start_date, light_end_date, external_reference, observations,
      status, created_by
    ) values (
      v_row.id, v_row.organization_id, v_row.planting_code, v_row.request_id, v_row.agricultural_lot_id, v_row.lot_label,
      v_row.valve_number, v_row.beds_per_valve, v_row.seed_supplier_organization_id, v_row.seed_supplier_name_declared,
      v_row.seeds_sent, v_row.seeds_germinated, v_row.planted_count, v_row.initial_dead_count, v_row.variety, v_row.seed_value,
      v_row.planting_date, v_row.cycle, v_row.seed_origin, v_row.mulch, v_row.plant_spacing_cm, v_row.plants_per_bed,
      v_row.lights_per_valve, v_row.light_start_date, v_row.light_end_date, v_row.external_reference, v_row.observations,
      'ACTIVO', v_row.created_by
    ) returning * into v_row;
  exception when unique_violation then
    select * into v_existing from public.cultivo_plantings
    where organization_id = v_org and request_id = v_request;
    if found then
      return private.cultivo_planting_json(v_existing) || jsonb_build_object('idempotent_replay', true);
    end if;
    raise exception 'DUPLICATE: planting_code already exists: %', v_code;
  end;

  perform private.cultivo_audit(v_org, 'PLANTING', v_row.id, 'CREATE', null, null, to_jsonb(v_row) - 'request_id');
  return private.cultivo_planting_json(v_row) || jsonb_build_object('idempotent_replay', false);
end;
$$;

create or replace function public.cultivo_correct_planting(p_planting_id uuid, p_changes jsonb, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_org uuid;
  v_reason text := nullif(trim(p_reason), '');
  v_old public.cultivo_plantings%rowtype;
  v_new public.cultivo_plantings%rowtype;
  v_key text;
  v_allowed text[] := array[
    'lot_label','agricultural_lot_id','valve_number','beds_per_valve','seeds_sent',
    'seeds_germinated','planted_count','initial_dead_count','variety','seed_value',
    'planting_date','cycle','seed_origin','mulch','plant_spacing_cm','plants_per_bed',
    'lights_per_valve','light_start_date','light_end_date','external_reference','observations'
  ];
  v_supplier_name text;
  v_old_json jsonb;
  v_new_json jsonb;
  v_diff_old jsonb;
  v_diff_new jsonb;
begin
  v_org := private.cultivo_require_access('cultivo.write');
  if v_reason is null then raise exception 'VALIDATION: reason is required for a correction'; end if;
  if p_changes is null or jsonb_typeof(p_changes) <> 'object' or p_changes = '{}'::jsonb then
    raise exception 'VALIDATION: changes must be a non-empty object';
  end if;

  for v_key in select jsonb_object_keys(p_changes) loop
    if v_key = 'planting_code' then
      raise exception 'VALIDATION: planting_code cannot be modified';
    end if;
    if v_key <> 'seed_supplier_organization_id' and not (v_key = any(v_allowed)) then
      raise exception 'VALIDATION: field not correctable: %', v_key;
    end if;
  end loop;

  select * into v_old from public.cultivo_plantings
  where id = p_planting_id and organization_id = v_org for update;
  if not found then raise exception 'NOT_FOUND: planting'; end if;
  v_new := v_old;

  if p_changes ? 'lot_label' then v_new.lot_label := private.cultivo_text(p_changes, 'lot_label', true); end if;
  if p_changes ? 'agricultural_lot_id' then
    v_new.agricultural_lot_id := private.cultivo_uuid(p_changes, 'agricultural_lot_id');
    if v_new.agricultural_lot_id is not null
       and not exists (select 1 from public.agricultural_lots where id = v_new.agricultural_lot_id) then
      raise exception 'VALIDATION: agricultural lot not found';
    end if;
  end if;
  if p_changes ? 'seed_supplier_organization_id' then
    v_new.seed_supplier_organization_id := private.cultivo_uuid(p_changes, 'seed_supplier_organization_id', true);
    select o.name into v_supplier_name from public.organizations o
    where o.id = v_new.seed_supplier_organization_id and o.is_active = true;
    if v_supplier_name is null then
      raise exception 'VALIDATION: seed supplier must be an active organization';
    end if;
    v_new.seed_supplier_name_declared := v_supplier_name;
  end if;
  if p_changes ? 'valve_number' then v_new.valve_number := private.cultivo_text(p_changes, 'valve_number', true); end if;
  if p_changes ? 'beds_per_valve' then v_new.beds_per_valve := private.cultivo_numeric(p_changes, 'beds_per_valve', true, true); end if;
  if p_changes ? 'seeds_sent' then v_new.seeds_sent := private.cultivo_numeric(p_changes, 'seeds_sent', true, true); end if;
  if p_changes ? 'seeds_germinated' then v_new.seeds_germinated := private.cultivo_numeric(p_changes, 'seeds_germinated', true, true); end if;
  if p_changes ? 'planted_count' then v_new.planted_count := private.cultivo_numeric(p_changes, 'planted_count', true, true); end if;
  if p_changes ? 'initial_dead_count' then v_new.initial_dead_count := private.cultivo_numeric(p_changes, 'initial_dead_count', true, true); end if;
  if p_changes ? 'variety' then v_new.variety := private.cultivo_text(p_changes, 'variety', true); end if;
  if p_changes ? 'seed_value' then v_new.seed_value := private.cultivo_numeric(p_changes, 'seed_value'); end if;
  if p_changes ? 'planting_date' then v_new.planting_date := private.cultivo_date(p_changes, 'planting_date', true); end if;
  if p_changes ? 'cycle' then v_new.cycle := private.cultivo_text(p_changes, 'cycle', true); end if;
  if p_changes ? 'seed_origin' then v_new.seed_origin := private.cultivo_text(p_changes, 'seed_origin'); end if;
  if p_changes ? 'mulch' then v_new.mulch := private.cultivo_text(p_changes, 'mulch'); end if;
  if p_changes ? 'plant_spacing_cm' then v_new.plant_spacing_cm := private.cultivo_numeric(p_changes, 'plant_spacing_cm'); end if;
  if p_changes ? 'plants_per_bed' then v_new.plants_per_bed := private.cultivo_numeric(p_changes, 'plants_per_bed', true); end if;
  if p_changes ? 'lights_per_valve' then v_new.lights_per_valve := private.cultivo_numeric(p_changes, 'lights_per_valve', true); end if;
  if p_changes ? 'light_start_date' then v_new.light_start_date := private.cultivo_date(p_changes, 'light_start_date'); end if;
  if p_changes ? 'light_end_date' then v_new.light_end_date := private.cultivo_date(p_changes, 'light_end_date'); end if;
  if p_changes ? 'external_reference' then
    v_new.external_reference := case when jsonb_typeof(p_changes -> 'external_reference') = 'string'
                                      and trim(p_changes ->> 'external_reference') <> ''
                                     then p_changes ->> 'external_reference' end;
  end if;
  if p_changes ? 'observations' then v_new.observations := private.cultivo_text(p_changes, 'observations'); end if;

  if v_old.status = 'CERRADO'
     and (v_new.planted_count is distinct from v_old.planted_count
          or v_new.initial_dead_count is distinct from v_old.initial_dead_count) then
    raise exception 'VALIDATION: plant counts cannot be corrected on a closed planting';
  end if;
  perform private.cultivo_validate_planting(v_new);

  v_old_json := to_jsonb(v_old) - 'request_id' - 'updated_at';
  v_new_json := to_jsonb(v_new) - 'request_id' - 'updated_at';
  select jsonb_object_agg(k, v_old_json -> k), jsonb_object_agg(k, v_new_json -> k)
    into v_diff_old, v_diff_new
  from jsonb_object_keys(v_new_json) k
  where (v_old_json -> k) is distinct from (v_new_json -> k);
  if v_diff_new is null then raise exception 'VALIDATION: the correction does not change any value'; end if;

  update public.cultivo_plantings set
    agricultural_lot_id = v_new.agricultural_lot_id,
    lot_label = v_new.lot_label,
    valve_number = v_new.valve_number,
    beds_per_valve = v_new.beds_per_valve,
    seed_supplier_organization_id = v_new.seed_supplier_organization_id,
    seed_supplier_name_declared = v_new.seed_supplier_name_declared,
    seeds_sent = v_new.seeds_sent,
    seeds_germinated = v_new.seeds_germinated,
    planted_count = v_new.planted_count,
    initial_dead_count = v_new.initial_dead_count,
    variety = v_new.variety,
    seed_value = v_new.seed_value,
    planting_date = v_new.planting_date,
    cycle = v_new.cycle,
    seed_origin = v_new.seed_origin,
    mulch = v_new.mulch,
    plant_spacing_cm = v_new.plant_spacing_cm,
    plants_per_bed = v_new.plants_per_bed,
    lights_per_valve = v_new.lights_per_valve,
    light_start_date = v_new.light_start_date,
    light_end_date = v_new.light_end_date,
    external_reference = v_new.external_reference,
    observations = v_new.observations
  where id = v_old.id
  returning * into v_new;

  perform private.cultivo_audit(v_org, 'PLANTING', v_old.id, 'CORRECT', v_reason, v_diff_old, v_diff_new);
  return private.cultivo_planting_json(v_new);
end;
$$;

create or replace function public.cultivo_get_plantings(p_status text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_org uuid;
begin
  v_org := private.cultivo_require_access('cultivo.read');
  if p_status is not null and p_status not in ('ACTIVO', 'CERRADO') then
    raise exception 'VALIDATION: invalid status filter';
  end if;
  return coalesce((
    select jsonb_agg(private.cultivo_planting_json(p) order by p.planting_date desc, p.planting_code)
    from public.cultivo_plantings p
    where p.organization_id = v_org and (p_status is null or p.status = p_status)
  ), '[]'::jsonb);
end;
$$;

revoke all on function public.cultivo_create_planting(jsonb) from public, anon;
revoke all on function public.cultivo_correct_planting(uuid, jsonb, text) from public, anon;
revoke all on function public.cultivo_get_plantings(text) from public, anon;
grant execute on function public.cultivo_create_planting(jsonb) to authenticated;
grant execute on function public.cultivo_correct_planting(uuid, jsonb, text) to authenticated;
grant execute on function public.cultivo_get_plantings(text) to authenticated;

insert into public.schema_migrations
  (migration_code, migration_name, executed_by, notes)
select
  'MPCF-038',
  'CULTIVO_SIEMBRA_V1',
  auth.uid(),
  'Cultivo V1: registro maestro de siembra, auditoria append-only, permisos cultivo.read/write y RPC idempotentes.'
where not exists (
  select 1 from public.schema_migrations where migration_code = 'MPCF-038'
);

-- Reversion (solo si no hay datos reales; requiere autorizacion explicita):
--   drop function public.cultivo_get_plantings(text), public.cultivo_correct_planting(uuid, jsonb, text),
--     public.cultivo_create_planting(jsonb);
--   drop table public.cultivo_plantings; drop table public.cultivo_audit_log;
--   drop sequence public.cultivo_planting_code_seq;

select 'MPCF-038 CULTIVO SIEMBRA V1 PREPARED - NOT EXECUTED' as status;
