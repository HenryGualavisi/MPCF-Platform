-- ============================================================
-- MPCF-041 - CULTIVO / PREALERTA DE MATERIA PRIMA V1
-- TRAZIX HG / MPCF Platform
--
-- Estado: PREPARADO (SQL versionado). Ejecucion NO CONFIRMADA.
-- Requiere: MPCF-038, MPCF-039, MPCF-040 y MPCF-021/024 (Materia Prima).
--
-- Principios:
-- - Una PREALERTA es un aviso previo de una cosecha: NO es una recepcion y
--   NO crea inventario. Ninguna funcion de esta migracion inserta en
--   biomass_receptions, big_bags ni material_availability.
-- - register_biomass_reception (MPCF-021) NO se modifica: la recepcion real
--   sigue creando inventario por el puente MPCF-024.
-- - Se vincula la recepcion real con la prealerta (cultivo_prealert_receipts)
--   para conservar genealogia siembra -> cosecha -> prealerta -> recepcion -> Big Bag.
-- - Peso declarado en origen (unidad de prealerta) y peso verificado
--   (big_bags.verified_weight_kg) son datos distintos; la diferencia se calcula
--   al consultar y nunca sobrescribe el declarado.
-- - Decision pendiente: recepcion entre organizaciones distintas. Esta version
--   exige que quien vincula pertenezca a la misma organizacion de la prealerta.
-- ============================================================

create sequence if not exists public.cultivo_prealert_code_seq;
revoke all on sequence public.cultivo_prealert_code_seq from public, anon, authenticated;

create table public.cultivo_prealerts (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null,
  prealert_code text not null,
  harvest_id uuid not null references public.cultivo_harvest_events(id),
  planting_id uuid not null references public.cultivo_plantings(id),
  request_id uuid not null,
  expected_date date,
  biomass_type text not null,
  big_bag_count integer not null,
  declared_weight_kg numeric,
  status text not null default 'ENVIADA',
  observations text,
  created_by uuid not null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  cancelled_by uuid,
  cancelled_at timestamptz,
  cancel_reason text,
  constraint cultivo_prealerts_harvest_uk unique (harvest_id),
  constraint cultivo_prealerts_code_uk unique (organization_id, prealert_code),
  constraint cultivo_prealerts_request_uk unique (organization_id, request_id),
  constraint cultivo_prealerts_status_check check (status in ('ENVIADA', 'PARCIAL', 'RECIBIDA', 'CANCELADA')),
  constraint cultivo_prealerts_check check (big_bag_count >= 1 and (declared_weight_kg is null or declared_weight_kg > 0)),
  constraint cultivo_prealerts_cancel_check check (
    (status = 'CANCELADA' and cancelled_at is not null and cancelled_by is not null and cancel_reason is not null)
    or (status <> 'CANCELADA' and cancelled_at is null)
  )
);

create table public.cultivo_prealert_units (
  id uuid primary key default gen_random_uuid(),
  prealert_id uuid not null references public.cultivo_prealerts(id),
  unit_no integer not null,
  declared_weight_kg numeric,
  constraint cultivo_prealert_units_uk unique (prealert_id, unit_no),
  constraint cultivo_prealert_units_check check (unit_no >= 1 and (declared_weight_kg is null or declared_weight_kg > 0))
);

create table public.cultivo_prealert_receipts (
  id uuid primary key default gen_random_uuid(),
  prealert_id uuid not null references public.cultivo_prealerts(id),
  unit_id uuid not null references public.cultivo_prealert_units(id),
  reception_id uuid not null references public.biomass_receptions(id),
  big_bag_id uuid not null references public.big_bags(id),
  linked_by uuid not null,
  linked_at timestamptz not null default now(),
  constraint cultivo_prealert_receipts_unit_uk unique (unit_id),
  constraint cultivo_prealert_receipts_bag_uk unique (big_bag_id)
);
create index cultivo_prealert_receipts_prealert_idx on public.cultivo_prealert_receipts(prealert_id);

alter table public.cultivo_prealerts enable row level security;
alter table public.cultivo_prealert_units enable row level security;
alter table public.cultivo_prealert_receipts enable row level security;
revoke all on public.cultivo_prealerts from public, anon, authenticated;
revoke all on public.cultivo_prealert_units from public, anon, authenticated;
revoke all on public.cultivo_prealert_receipts from public, anon, authenticated;

create or replace function private.cultivo_prealert_guard()
returns trigger
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
begin
  if tg_op = 'DELETE' then raise exception 'PREALERT_DELETE_FORBIDDEN: use cancelacion con motivo'; end if;
  if tg_table_name <> 'cultivo_prealerts' then
    raise exception 'PREALERT_IMMUTABLE: units and receipts are append-only';
  end if;
  if (to_jsonb(new) - 'status' - 'updated_at' - 'cancelled_by' - 'cancelled_at' - 'cancel_reason')
     is distinct from
     (to_jsonb(old) - 'status' - 'updated_at' - 'cancelled_by' - 'cancelled_at' - 'cancel_reason') then
    raise exception 'PREALERT_IMMUTABLE: declared data cannot be edited';
  end if;
  if old.status in ('CANCELADA', 'RECIBIDA') and new.status is distinct from old.status then
    raise exception 'PREALERT_FINAL_STATE: % cannot change', old.status;
  end if;
  new.updated_at := now();
  return new;
end;
$$;
revoke all on function private.cultivo_prealert_guard() from public, anon, authenticated;

create trigger cultivo_prealerts_guard before update or delete on public.cultivo_prealerts
  for each row execute function private.cultivo_prealert_guard();
create trigger cultivo_prealert_units_guard before update or delete on public.cultivo_prealert_units
  for each row execute function private.cultivo_prealert_guard();
create trigger cultivo_prealert_receipts_guard before update or delete on public.cultivo_prealert_receipts
  for each row execute function private.cultivo_prealert_guard();

-- Acceso de lectura: Cultivo (cultivo.read) o Materia Prima (reception.write).
create or replace function private.cultivo_prealert_access(p_write_reception boolean default false)
returns uuid
language plpgsql
stable
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_user uuid := auth.uid();
  v_org uuid;
begin
  if v_user is null then raise exception 'AUTH_REQUIRED'; end if;
  if p_write_reception then
    if not private.current_user_has_permission('reception.write') then
      raise exception 'PERMISSION_DENIED: reception.write';
    end if;
  elsif not (private.current_user_has_permission('cultivo.read')
             or private.current_user_has_permission('reception.write')) then
    raise exception 'PERMISSION_DENIED: cultivo.read or reception.write';
  end if;
  select organization_id into v_org from public.profiles where id = v_user;
  if v_org is null then raise exception 'ORGANIZATION_REQUIRED'; end if;
  if not private.cultivo_allowed_organization(v_org) then
    raise exception 'ORGANIZATION_NOT_ALLOWED: Cultivo is restricted to ECUACANNABIS';
  end if;
  return v_org;
end;
$$;
revoke all on function private.cultivo_prealert_access(boolean) from public, anon, authenticated;

create or replace function private.cultivo_prealert_json(r public.cultivo_prealerts)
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
    'harvest_date', h.harvest_date,
    'traceability_reference', h.traceability_reference,
    'inventory_note', 'La prealerta no genera inventario; el inventario nace al confirmar la recepcion en Materia Prima.',
    'units', coalesce((
      select jsonb_agg(jsonb_build_object(
        'unit_id', u.id,
        'unit_no', u.unit_no,
        'declared_weight_kg', u.declared_weight_kg,
        'linked', rc.id is not null,
        'reception_id', rc.reception_id,
        'reception_code', br.reception_code,
        'big_bag_id', rc.big_bag_id,
        'big_bag_code', bb.big_bag_code,
        'verified_weight_kg', bb.verified_weight_kg,
        'difference_kg', case when bb.verified_weight_kg is not null and u.declared_weight_kg is not null
                              then bb.verified_weight_kg - u.declared_weight_kg end,
        'inventory_confirmed', exists (
          select 1 from public.material_availability ma where ma.reception_id = rc.reception_id)
      ) order by u.unit_no)
      from public.cultivo_prealert_units u
      left join public.cultivo_prealert_receipts rc on rc.unit_id = u.id
      left join public.big_bags bb on bb.id = rc.big_bag_id
      left join public.biomass_receptions br on br.id = rc.reception_id
      where u.prealert_id = r.id
    ), '[]'::jsonb)
  )
  from public.cultivo_plantings p, public.cultivo_harvest_events h
  where p.id = r.planting_id and h.id = r.harvest_id;
$$;
revoke all on function private.cultivo_prealert_json(public.cultivo_prealerts) from public, anon, authenticated;

create or replace function public.cultivo_send_prealert(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_org uuid;
  v_request uuid;
  v_harvest public.cultivo_harvest_events%rowtype;
  v_existing public.cultivo_prealerts%rowtype;
  v_row public.cultivo_prealerts%rowtype;
  v_weights jsonb;
  v_sum numeric := 0;
  v_i integer;
  v_w numeric;
begin
  v_org := private.cultivo_require_access('cultivo.write');
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'VALIDATION: payload must be an object';
  end if;
  v_request := private.cultivo_uuid(p_payload, 'request_id', true);

  select * into v_harvest from public.cultivo_harvest_events
  where id = private.cultivo_uuid(p_payload, 'harvest_id', true) and organization_id = v_org for update;
  if not found then raise exception 'NOT_FOUND: harvest'; end if;

  -- Idempotencia: una cosecha tiene a lo sumo una prealerta.
  select * into v_existing from public.cultivo_prealerts where harvest_id = v_harvest.id;
  if found then
    return private.cultivo_prealert_json(v_existing) || jsonb_build_object('idempotent_replay', true);
  end if;

  if v_harvest.status <> 'REGISTRADA' then raise exception 'VALIDATION: harvest is void'; end if;
  if v_harvest.planned_big_bag_count is null then
    raise exception 'VALIDATION: harvest has no planned_big_bag_count';
  end if;

  insert into public.cultivo_prealerts(
    organization_id, prealert_code, harvest_id, planting_id, request_id, expected_date,
    biomass_type, big_bag_count, declared_weight_kg, observations, created_by
  ) values (
    v_org, 'PRE-' || lpad(nextval('public.cultivo_prealert_code_seq')::text, 5, '0'),
    v_harvest.id, v_harvest.planting_id, v_request,
    coalesce(private.cultivo_date(p_payload, 'expected_date'), v_harvest.expected_delivery_date),
    v_harvest.biomass_type, v_harvest.planned_big_bag_count, v_harvest.declared_weight_kg,
    private.cultivo_text(p_payload, 'observations'), auth.uid()
  ) returning * into v_row;

  -- Pesos por unidad opcionales; si no se informan, quedan nulos (no se reparte ni se inventa).
  v_weights := p_payload -> 'unit_weights';
  if v_weights is not null and jsonb_typeof(v_weights) <> 'null' then
    if jsonb_typeof(v_weights) <> 'array' or jsonb_array_length(v_weights) <> v_row.big_bag_count then
      raise exception 'VALIDATION: unit_weights must have exactly % entries', v_row.big_bag_count;
    end if;
  else
    v_weights := null;
  end if;
  for v_i in 1..v_row.big_bag_count loop
    v_w := case when v_weights is null then null
                else private.cultivo_numeric(jsonb_build_object('w', v_weights -> (v_i - 1)), 'w', false, true, 0) end;
    if v_w is not null and v_w <= 0 then raise exception 'VALIDATION: unit weight must be > 0'; end if;
    v_sum := v_sum + coalesce(v_w, 0);
    insert into public.cultivo_prealert_units(prealert_id, unit_no, declared_weight_kg)
    values (v_row.id, v_i, v_w);
  end loop;
  if v_weights is not null and v_row.declared_weight_kg is not null
     and abs(v_sum - v_row.declared_weight_kg) > 0.001 then
    raise exception 'VALIDATION: unit weights (%) do not add up to the declared total (%)', v_sum, v_row.declared_weight_kg;
  end if;

  perform private.cultivo_audit(v_org, 'PREALERT', v_row.id, 'CREATE', null, null, to_jsonb(v_row) - 'request_id');
  return private.cultivo_prealert_json(v_row) || jsonb_build_object('idempotent_replay', false);
end;
$$;

create or replace function public.cultivo_cancel_prealert(p_prealert_id uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_org uuid := private.cultivo_require_access('cultivo.write');
  v_old public.cultivo_prealerts%rowtype;
  v_new public.cultivo_prealerts%rowtype;
begin
  if nullif(trim(coalesce(p_reason, '')), '') is null then raise exception 'VALIDATION: reason is required'; end if;
  select * into v_old from public.cultivo_prealerts where id = p_prealert_id and organization_id = v_org for update;
  if not found then raise exception 'NOT_FOUND: prealert'; end if;
  if v_old.status = 'CANCELADA' then raise exception 'PREALERT_FINAL_STATE: already cancelled'; end if;
  if exists (select 1 from public.cultivo_prealert_receipts where prealert_id = v_old.id) then
    raise exception 'PREALERT_LINKED: prealert already has linked receptions';
  end if;
  update public.cultivo_prealerts
  set status = 'CANCELADA', cancelled_by = auth.uid(), cancelled_at = now(), cancel_reason = trim(p_reason)
  where id = v_old.id returning * into v_new;
  perform private.cultivo_audit(v_org, 'PREALERT', v_new.id, 'CANCEL', trim(p_reason),
    jsonb_build_object('status', v_old.status), jsonb_build_object('status', v_new.status));
  return private.cultivo_prealert_json(v_new);
end;
$$;

create or replace function public.cultivo_get_prealerts(p_status text default null)
returns jsonb
language plpgsql
stable
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_org uuid := private.cultivo_prealert_access(false);
begin
  return coalesce((
    select jsonb_agg(private.cultivo_prealert_json(a) order by a.created_at desc)
    from public.cultivo_prealerts a
    where a.organization_id = v_org and (p_status is null or a.status = upper(p_status))
  ), '[]'::jsonb);
end;
$$;

-- Anular una cosecha exige que no tenga prealerta vigente (cancelarla primero).
create or replace function public.cultivo_void_harvest(p_harvest_id uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_org uuid := private.cultivo_require_access('cultivo.write');
  v_old public.cultivo_harvest_events%rowtype;
  v_new public.cultivo_harvest_events%rowtype;
begin
  if nullif(trim(coalesce(p_reason, '')), '') is null then raise exception 'VALIDATION: reason is required'; end if;
  select * into v_old from public.cultivo_harvest_events
  where id = p_harvest_id and organization_id = v_org for update;
  if not found then raise exception 'NOT_FOUND: harvest'; end if;
  if v_old.status = 'ANULADA' then raise exception 'HARVEST_ALREADY_VOID'; end if;
  if exists (select 1 from public.cultivo_prealerts where harvest_id = v_old.id and status <> 'CANCELADA') then
    raise exception 'PREALERT_ACTIVE: cancel the prealert before voiding the harvest';
  end if;
  if exists (select 1 from public.cultivo_plantings where id = v_old.planting_id and status = 'CERRADO') then
    raise exception 'PLANTING_CLOSED: cannot void harvest of a closed planting';
  end if;
  update public.cultivo_harvest_events
  set status = 'ANULADA', voided_by = auth.uid(), voided_at = now(), void_reason = trim(p_reason)
  where id = v_old.id returning * into v_new;
  perform private.cultivo_audit(v_org, 'HARVEST', v_new.id, 'VOID', trim(p_reason),
    to_jsonb(v_old) - 'request_id', to_jsonb(v_new) - 'request_id');
  return private.cultivo_harvest_json(v_new);
end;
$$;

-- Vincula Big Bags de una recepcion REAL (ya registrada) con unidades de prealerta.
create or replace function public.cultivo_link_prealert_reception(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_org uuid;
  v_prealert public.cultivo_prealerts%rowtype;
  v_reception_org uuid;
  v_link jsonb;
  v_unit uuid;
  v_bag uuid;
  v_linked integer;
  v_status text;
  v_before text;
begin
  v_org := private.cultivo_prealert_access(true);
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'VALIDATION: payload must be an object';
  end if;
  select * into v_prealert from public.cultivo_prealerts
  where id = private.cultivo_uuid(p_payload, 'prealert_id', true) and organization_id = v_org for update;
  if not found then raise exception 'NOT_FOUND: prealert'; end if;
  if v_prealert.status = 'CANCELADA' then raise exception 'PREALERT_FINAL_STATE: cancelled'; end if;
  v_before := v_prealert.status;

  select organization_id into v_reception_org from public.biomass_receptions
  where id = private.cultivo_uuid(p_payload, 'reception_id', true);
  if v_reception_org is null then raise exception 'NOT_FOUND: reception'; end if;
  if v_reception_org <> v_org then
    raise exception 'ORGANIZATION_MISMATCH: reception belongs to another organization (cross-organization receiving is a pending decision)';
  end if;
  if jsonb_typeof(p_payload -> 'links') <> 'array' or jsonb_array_length(p_payload -> 'links') = 0 then
    raise exception 'VALIDATION: links must contain at least one unit/Big Bag pair';
  end if;

  for v_link in select * from jsonb_array_elements(p_payload -> 'links') loop
    v_unit := private.cultivo_uuid(v_link, 'unit_id', true);
    v_bag := private.cultivo_uuid(v_link, 'big_bag_id', true);
    if not exists (select 1 from public.cultivo_prealert_units where id = v_unit and prealert_id = v_prealert.id) then
      raise exception 'VALIDATION: unit does not belong to the prealert';
    end if;
    if not exists (select 1 from public.big_bags
                   where id = v_bag and reception_id = (p_payload ->> 'reception_id')::uuid) then
      raise exception 'VALIDATION: Big Bag does not belong to the reception';
    end if;
    if exists (select 1 from public.cultivo_prealert_receipts where unit_id = v_unit and big_bag_id = v_bag) then
      continue; -- reintento idempotente
    end if;
    if exists (select 1 from public.cultivo_prealert_receipts where unit_id = v_unit) then
      raise exception 'DUPLICATE: unit already linked to another Big Bag';
    end if;
    if exists (select 1 from public.cultivo_prealert_receipts where big_bag_id = v_bag) then
      raise exception 'DUPLICATE: Big Bag already linked to a prealert unit';
    end if;
    insert into public.cultivo_prealert_receipts(prealert_id, unit_id, reception_id, big_bag_id, linked_by)
    values (v_prealert.id, v_unit, (p_payload ->> 'reception_id')::uuid, v_bag, auth.uid());
  end loop;

  select count(*) into v_linked from public.cultivo_prealert_receipts where prealert_id = v_prealert.id;
  v_status := case when v_linked >= v_prealert.big_bag_count then 'RECIBIDA' else 'PARCIAL' end;
  if v_status is distinct from v_before then
    update public.cultivo_prealerts set status = v_status where id = v_prealert.id returning * into v_prealert;
    perform private.cultivo_audit(v_org, 'PREALERT', v_prealert.id, 'LINK_RECEPTION', null,
      jsonb_build_object('status', v_before), jsonb_build_object('status', v_status, 'linked_units', v_linked));
  end if;
  return private.cultivo_prealert_json(v_prealert);
end;
$$;

revoke all on function public.cultivo_send_prealert(jsonb) from public, anon;
revoke all on function public.cultivo_cancel_prealert(uuid, text) from public, anon;
revoke all on function public.cultivo_get_prealerts(text) from public, anon;
revoke all on function public.cultivo_void_harvest(uuid, text) from public, anon;
revoke all on function public.cultivo_link_prealert_reception(jsonb) from public, anon;
grant execute on function public.cultivo_send_prealert(jsonb) to authenticated;
grant execute on function public.cultivo_cancel_prealert(uuid, text) to authenticated;
grant execute on function public.cultivo_get_prealerts(text) to authenticated;
grant execute on function public.cultivo_void_harvest(uuid, text) to authenticated;
grant execute on function public.cultivo_link_prealert_reception(jsonb) to authenticated;

insert into public.schema_migrations (migration_code, migration_name, executed_by, notes)
select 'MPCF-041', 'CULTIVO_PREALERTA_V1', auth.uid(),
  'Prealerta de biomasa sin inventario y vinculo con recepcion real (Big Bags).'
where not exists (select 1 from public.schema_migrations where migration_code = 'MPCF-041');

select 'MPCF-041 CULTIVO PREALERTA V1 PREPARED - NOT EXECUTED' as result;

-- Rollback (solo con autorizacion explicita; destruye datos de prealerta):
-- drop function public.cultivo_link_prealert_reception(jsonb);
-- drop function public.cultivo_void_harvest(uuid, text);
-- drop function public.cultivo_get_prealerts(text);
-- drop function public.cultivo_cancel_prealert(uuid, text);
-- drop function public.cultivo_send_prealert(jsonb);
-- drop table public.cultivo_prealert_receipts;
-- drop table public.cultivo_prealert_units;
-- drop table public.cultivo_prealerts;
