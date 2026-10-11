const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

// Pruebas de comportamiento de MPCF-038..041 sobre PostgreSQL embebido (PGlite).
// Usan stubs minimos de auth/permisos/Materia Prima; NO tocan Supabase.
// Requieren `@electric-sql/pglite` (no es dependencia del repo); si falta, se omiten.
let PGlite = null;
try { ({ PGlite } = require('@electric-sql/pglite')); } catch (_) { /* opcional */ }

const migrationsDir = path.join(__dirname, '..', 'database', 'migrations');
const MIGRATIONS = [
  'MPCF-038_CULTIVO_SIEMBRA_V1.sql',
  'MPCF-039_CULTIVO_FERTILIZACION_V1.sql',
  'MPCF-040_CULTIVO_COSECHA_V1.sql',
  'MPCF-041_CULTIVO_PREALERTA_V1.sql'
];

const STUBS = `
create schema private; create schema auth;
create role anon; create role authenticated;
create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('test.uid', true), '')::uuid $$;
create table public.organizations(id uuid primary key default gen_random_uuid(), name text not null, code text unique, organization_type text, is_active boolean not null default true);
create table public.profiles(id uuid primary key, full_name text, organization_id uuid);
create table public.permissions(code text primary key, resource text, action text, description text);
create table public.user_perms(user_id uuid, code text);
create function private.current_user_has_permission(p text) returns boolean language sql stable as $$ select exists(select 1 from public.user_perms where user_id = auth.uid() and code = p) $$;
create table public.schema_migrations(migration_code text, migration_name text, executed_by uuid, notes text);
create table public.agricultural_lots(id uuid primary key default gen_random_uuid());
create table public.biomass_receptions(id uuid primary key default gen_random_uuid(), organization_id uuid, reception_code text unique, reception_datetime timestamptz default now(), status text);
create table public.big_bags(id uuid primary key default gen_random_uuid(), reception_id uuid references public.biomass_receptions(id), big_bag_code text, declared_weight_kg numeric, verified_weight_kg numeric);
create table public.material_availability(id uuid primary key default gen_random_uuid(), reception_id uuid, quantity_available_kg numeric);
`;

const U = {
  eco: '00000000-0000-0000-0000-0000000000a1',
  noperm: '00000000-0000-0000-0000-0000000000a2',
  other: '00000000-0000-0000-0000-0000000000a3',
  recv: '00000000-0000-0000-0000-0000000000a4'
};
const rid = () => crypto.randomUUID();

async function setup() {
  const db = new PGlite();
  await db.exec(STUBS);
  const ecuaOrg = (await db.query(`insert into organizations(name, code, organization_type) values ('ECUACANNABIS','ECUACANNABIS','EXTERNO') returning id`)).rows[0].id;
  const otherOrg = (await db.query(`insert into organizations(name, code, organization_type) values ('TRAZIX HG','TRAZIX','INTERNO') returning id`)).rows[0].id;
  const pilvicsa = (await db.query(`insert into organizations(name, code, organization_type) values ('PILVICSA','PILVICSA','EXTERNO') returning id`)).rows[0].id;
  await db.query(`insert into profiles values ($1,'Eco Admin',$2),($3,'Sin permiso',$2),($4,'Otra org',$5),($6,'Receptor',$2)`, [U.eco, ecuaOrg, U.noperm, U.other, otherOrg, U.recv]);
  await db.query(`insert into user_perms values ($1,'cultivo.read'),($1,'cultivo.write'),($1,'reception.write'),($2,'cultivo.read'),($2,'cultivo.write'),($3,'reception.write'),($3,'cultivo.read')`, [U.eco, U.other, U.recv]);
  for (const file of MIGRATIONS) {
    const full = path.join(migrationsDir, file);
    if (fs.existsSync(full)) await db.exec(fs.readFileSync(full, 'utf8'));
  }
  const as = async (uid) => { await db.query(`select set_config('test.uid', $1, false)`, [uid || '']); };
  const call = async (uid, fn, ...args) => {
    await as(uid);
    const placeholders = args.map((_, i) => `$${i + 1}`).join(',');
    const params = args.map((a) => (a !== null && typeof a === 'object' ? JSON.stringify(a) : a));
    const res = await db.query(`select public.${fn}(${placeholders}) as r`, params);
    return typeof res.rows[0].r === 'string' ? JSON.parse(res.rows[0].r) : res.rows[0].r;
  };
  const fails = async (uid, pattern, fn, ...args) => {
    await assert.rejects(() => call(uid, fn, ...args), (e) => pattern.test(e.message), `${fn} should fail with ${pattern}`);
  };
  return { db, ecuaOrg, otherOrg, pilvicsa, as, call, fails };
}

function plantingPayload(env, extra = {}) {
  return {
    request_id: rid(), lot_label: 'L2', valve_number: '6', beds_per_valve: 22,
    seed_supplier_organization_id: env.pilvicsa, seeds_sent: 2333, seeds_germinated: 1966,
    planted_count: 1000, initial_dead_count: 100, variety: 'MERLOT', planting_date: '2025-09-05',
    cycle: '1', ...extra
  };
}

module.exports = { test, assert, PGlite, setup, plantingPayload, U, rid, MIGRATIONS, migrationsDir, fs, path };
