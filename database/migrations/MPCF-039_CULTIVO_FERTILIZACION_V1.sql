-- ============================================================
-- MPCF-039 - CULTIVO / FERTILIZACION V1
-- TRAZIX HG / MPCF Platform
--
-- Estado: PREPARADO (SQL versionado). Ejecucion NO CONFIRMADA.
-- Requiere: MPCF-038.
--
-- Modelo: una APLICACION (cabecera, por ciclo de siembra) con N PRODUCTOS
-- (items). Cada item conserva su rotulo original de producto.
--
-- Decisiones:
-- - No existe catalogo de productos verificado: product_label es texto libre
--   conservado tal como se recibe (catalogo = decision de negocio pendiente).
-- - total_cost_declared es un dato declarado; NO se calcula con una formula
--   inventada (la relacion dosis/unidad/aplicaciones/costo esta pendiente).
-- - input_supplier_name es el proveedor del INSUMO (no el de semilla).
-- - Sin acceso directo a tablas; las anulaciones requieren motivo y se auditan.
-- ============================================================

create table public.cultivo_fertilization_applications (
  id uuid primary key default gen_random_uuid(),
  organization_id uuid not null,
  planting_id uuid not null references public.cultivo_plantings(id),
  request_id uuid not null,
  application_date date not null,
  phase text not null,
  observations text,
  status text not null default 'ACTIVA',
  created_by uuid not null,
  created_at timestamptz not null default now(),
  voided_by uuid,
  voided_at timestamptz,
  void_reason text,
  constraint cultivo_fert_app_status_check check (status in ('ACTIVA', 'ANULADA')),
  constraint cultivo_fert_app_void_check check (
    (status = 'ANULADA' and voided_at is not null and voided_by is not null and void_reason is not null)
    or (status = 'ACTIVA' and voided_at is null and voided_by is null and void_reason is null)
  )
);
create unique index cultivo_fert_app_org_request_uidx
  on public.cultivo_fertilization_applications(organization_id, request_id);
create index cultivo_fert_app_planting_idx
  on public.cultivo_fertilization_applications(planting_id, application_date);

create table public.cultivo_fertilization_items (
  id uuid primary key default gen_random_uuid(),
  application_id uuid not null references public.cultivo_fertilization_applications(id),
  line_no integer not null,
  product_label text not null,
  dose numeric not null,
  dose_unit text not null,
  application_count integer,
  input_supplier_name text,
  unit_cost numeric,
  unit_cost_basis text,
  total_cost_declared numeric,
  constraint cultivo_fert_item_line_uk unique (application_id, line_no),
  constraint cultivo_fert_item_check check (
    dose > 0 and (application_count is null or application_count >= 1)
    and (unit_cost is null or unit_cost >= 0)
    and (total_cost_declared is null or total_cost_declared >= 0)
  )
);

alter table public.cultivo_fertilization_applications enable row level security;
alter table public.cultivo_fertilization_items enable row level security;
revoke all on public.cultivo_fertilization_applications from public, anon, authenticated;
revoke all on public.cultivo_fertilization_items from public, anon, authenticated;

-- Solo se permite cambiar el estado de anulacion; el resto es inmutable.
create or replace function private.cultivo_fert_guard()
returns trigger
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
begin
  if tg_table_name = 'cultivo_fertilization_items' then
    raise exception 'FERT_ITEMS_IMMUTABLE: anule la aplicacion y registre una nueva';
  end if;
  if tg_op = 'DELETE' then raise exception 'FERT_DELETE_FORBIDDEN: use anulacion con motivo'; end if;
  if (to_jsonb(new) - 'status' - 'voided_by' - 'voided_at' - 'void_reason')
     is distinct from (to_jsonb(old) - 'status' - 'voided_by' - 'voided_at' - 'void_reason') then
    raise exception 'FERT_IMMUTABLE: only voiding is allowed';
  end if;
  if old.status = 'ANULADA' then raise exception 'FERT_ALREADY_VOID'; end if;
  return new;
end;
$$;
revoke all on function private.cultivo_fert_guard() from public, anon, authenticated;

create trigger cultivo_fert_app_guard
  before update or delete on public.cultivo_fertilization_applications
  for each row execute function private.cultivo_fert_guard();
create trigger cultivo_fert_items_guard
  before update or delete on public.cultivo_fertilization_items
  for each row execute function private.cultivo_fert_guard();

create or replace function private.cultivo_fertilization_json(r public.cultivo_fertilization_applications)
returns jsonb
language sql
stable
security definer
set search_path = public, private, pg_catalog
as $$
  select (to_jsonb(r) - 'request_id') || jsonb_build_object(
    'items', coalesce((
      select jsonb_agg(to_jsonb(i) - 'application_id' order by i.line_no)
      from public.cultivo_fertilization_items i where i.application_id = r.id
    ), '[]'::jsonb)
  );
$$;
revoke all on function private.cultivo_fertilization_json(public.cultivo_fertilization_applications) from public, anon, authenticated;

create or replace function public.cultivo_register_fertilization(p_payload jsonb)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_org uuid;
  v_request uuid;
  v_planting public.cultivo_plantings%rowtype;
  v_existing public.cultivo_fertilization_applications%rowtype;
  v_app public.cultivo_fertilization_applications%rowtype;
  v_item jsonb;
  v_line integer := 0;
  v_date date;
begin
  v_org := private.cultivo_require_access('cultivo.write');
  if p_payload is null or jsonb_typeof(p_payload) <> 'object' then
    raise exception 'VALIDATION: payload must be an object';
  end if;
  v_request := private.cultivo_uuid(p_payload, 'request_id', true);
  select * into v_existing from public.cultivo_fertilization_applications
  where organization_id = v_org and request_id = v_request;
  if found then
    return private.cultivo_fertilization_json(v_existing) || jsonb_build_object('idempotent_replay', true);
  end if;

  select * into v_planting from public.cultivo_plantings
  where id = private.cultivo_uuid(p_payload, 'planting_id', true) and organization_id = v_org
  for update;
  if not found then raise exception 'NOT_FOUND: planting'; end if;
  if v_planting.status <> 'ACTIVO' then raise exception 'PLANTING_CLOSED: cannot register fertilization'; end if;

  v_date := private.cultivo_date(p_payload, 'application_date', true);
  if v_date > current_date then raise exception 'VALIDATION: application_date cannot be in the future'; end if;
  if v_date < v_planting.planting_date then
    raise exception 'VALIDATION: application_date cannot precede planting_date';
  end if;
  if jsonb_typeof(p_payload -> 'items') <> 'array' or jsonb_array_length(p_payload -> 'items') = 0 then
    raise exception 'VALIDATION: items must contain at least one product';
  end if;

  v_app.id := gen_random_uuid();
  insert into public.cultivo_fertilization_applications(
    id, organization_id, planting_id, request_id, application_date, phase, observations, created_by
  ) values (
    v_app.id, v_org, v_planting.id, v_request, v_date,
    private.cultivo_text(p_payload, 'phase', true),
    private.cultivo_text(p_payload, 'observations'), auth.uid()
  );

  for v_item in select * from jsonb_array_elements(p_payload -> 'items') loop
    v_line := v_line + 1;
    if jsonb_typeof(v_item) <> 'object' then raise exception 'VALIDATION: item % must be an object', v_line; end if;
    if private.cultivo_numeric(v_item, 'dose', false, true, 0) <= 0 then
      raise exception 'VALIDATION: dose must be greater than 0 (item %)', v_line;
    end if;
    insert into public.cultivo_fertilization_items(
      application_id, line_no, product_label, dose, dose_unit, application_count,
      input_supplier_name, unit_cost, unit_cost_basis, total_cost_declared
    ) values (
      v_app.id, v_line,
      private.cultivo_text(v_item, 'product_label', true),
      private.cultivo_numeric(v_item, 'dose', false, true, 0),
      private.cultivo_text(v_item, 'dose_unit', true),
      private.cultivo_numeric(v_item, 'application_count', true, false, 1)::integer,
      private.cultivo_text(v_item, 'input_supplier_name'),
      private.cultivo_numeric(v_item, 'unit_cost'),
      private.cultivo_text(v_item, 'unit_cost_basis'),
      private.cultivo_numeric(v_item, 'total_cost_declared')
    );
  end loop;

  select * into v_app from public.cultivo_fertilization_applications where id = v_app.id;
  perform private.cultivo_audit(v_org, 'FERTILIZATION', v_app.id, 'CREATE', null, null,
    private.cultivo_fertilization_json(v_app));
  return private.cultivo_fertilization_json(v_app) || jsonb_build_object('idempotent_replay', false);
end;
$$;

create or replace function public.cultivo_get_fertilizations(p_planting_id uuid)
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
    select jsonb_agg(private.cultivo_fertilization_json(a) order by a.application_date, a.created_at)
    from public.cultivo_fertilization_applications a
    where a.organization_id = v_org and a.planting_id = p_planting_id
  ), '[]'::jsonb);
end;
$$;

create or replace function public.cultivo_void_fertilization(p_application_id uuid, p_reason text)
returns jsonb
language plpgsql
security definer
set search_path = public, private, pg_catalog
as $$
declare
  v_org uuid := private.cultivo_require_access('cultivo.write');
  v_old public.cultivo_fertilization_applications%rowtype;
  v_new public.cultivo_fertilization_applications%rowtype;
begin
  if nullif(trim(coalesce(p_reason, '')), '') is null then raise exception 'VALIDATION: reason is required'; end if;
  select * into v_old from public.cultivo_fertilization_applications
  where id = p_application_id and organization_id = v_org for update;
  if not found then raise exception 'NOT_FOUND: fertilization'; end if;
  if v_old.status = 'ANULADA' then raise exception 'FERT_ALREADY_VOID'; end if;
  update public.cultivo_fertilization_applications
  set status = 'ANULADA', voided_by = auth.uid(), voided_at = now(), void_reason = trim(p_reason)
  where id = v_old.id returning * into v_new;
  perform private.cultivo_audit(v_org, 'FERTILIZATION', v_new.id, 'VOID', trim(p_reason),
    private.cultivo_fertilization_json(v_old), private.cultivo_fertilization_json(v_new));
  return private.cultivo_fertilization_json(v_new);
end;
$$;

revoke all on function public.cultivo_register_fertilization(jsonb) from public, anon;
revoke all on function public.cultivo_get_fertilizations(uuid) from public, anon;
revoke all on function public.cultivo_void_fertilization(uuid, text) from public, anon;
grant execute on function public.cultivo_register_fertilization(jsonb) to authenticated;
grant execute on function public.cultivo_get_fertilizations(uuid) to authenticated;
grant execute on function public.cultivo_void_fertilization(uuid, text) to authenticated;

insert into public.schema_migrations (migration_code, migration_name, executed_by, notes)
select 'MPCF-039', 'CULTIVO_FERTILIZACION_V1', auth.uid(),
  'Aplicaciones de fertilizacion multi-producto por siembra. Sin catalogo ni formula de costo.'
where not exists (select 1 from public.schema_migrations where migration_code = 'MPCF-039');

select 'MPCF-039 CULTIVO FERTILIZACION V1 PREPARED - NOT EXECUTED' as result;

-- Rollback (solo con autorizacion explicita; destruye datos de fertilizacion):
-- drop function public.cultivo_void_fertilization(uuid, text);
-- drop function public.cultivo_get_fertilizations(uuid);
-- drop function public.cultivo_register_fertilization(jsonb);
-- drop table public.cultivo_fertilization_items;
-- drop table public.cultivo_fertilization_applications;
