const test = require('node:test');
const assert = require('node:assert/strict');
const fs = require('node:fs');
const path = require('node:path');

const html = fs.readFileSync(path.join(__dirname, '..', 'index.html'), 'utf8');

function count(re) { return (html.match(re) || []).length; }

test('Cultivo frontend: funciones y globales no estan duplicados', () => {
  for (const name of ['cultivo', 'nuevoLote', 'guardarLote', 'nuevaCosecha', 'guardarCosecha', 'cvAbrir', 'cvGuardarFert', 'cvEnviarPrealerta', 'cvVincularRecepcion', 'cvGuardarVinculo']) {
    assert.equal(count(new RegExp(`(?:async\\s+)?function ${name}\\(`, 'g')), 1, `${name} debe definirse una sola vez`);
  }
  assert.equal(count(/const CULTIVO_STATE=/g), 1);
});

test('Cultivo frontend: usa solo RPC conocidas de MPCF-038..041', () => {
  const used = new Set([...html.matchAll(/'(cultivo_[a-z_]+)'/g)].map((m) => m[1]));
  const sql = ['038_CULTIVO_SIEMBRA', '039_CULTIVO_FERTILIZACION', '040_CULTIVO_COSECHA', '041_CULTIVO_PREALERTA']
    .map((n) => fs.readFileSync(path.join(__dirname, '..', 'database', 'migrations', `MPCF-${n}_V1.sql`), 'utf8')).join('\n');
  assert.ok(used.size >= 10, 'debe usar las RPC de Cultivo');
  for (const fn of used) assert.match(sql, new RegExp(`create or replace function public\\.${fn}\\(`), `${fn} debe existir en las migraciones`);
});

test('Cultivo frontend: no usa localStorage/DB demo ni claves secretas para datos reales de Cultivo', () => {
  const start = html.indexOf('const CULTIVO_STATE=');
  const end = html.indexOf('const RECEPTION_STATE');
  const block = html.slice(start, end);
  assert.ok(start > 0 && end > start);
  assert.doesNotMatch(block, /DB\.cultivo|DB\.cosechas|localStorage|save\(\)/);
  assert.doesNotMatch(html, /service_role|SERVICE_ROLE/);
});

test('Cultivo frontend: porcentajes y saldo son solo lectura; idempotencia por request_id', () => {
  assert.doesNotMatch(html, /id="s_(germ_pct|mort_pct|pct|available|pending)"/);
  assert.match(html, /request_id:CULTIVO_STATE\.requestId/);
  assert.match(html, /crypto\.randomUUID/);
});

test('Materia Prima: la prealerta no usa register_biomass_reception ni escribe inventario', () => {
  const start = html.indexOf('async function materia()');
  const end = html.indexOf('async function nuevaRecepcion()');
  const block = html.slice(start, end);
  assert.match(block, /cultivo_get_prealerts/);
  assert.match(block, /cultivo_link_prealert_reception/);
  assert.doesNotMatch(block, /register_biomass_reception|material_availability|\.insert\(|\.update\(/);
});

test('Modulos compartidos conservados: DB/SEED/save y RPC de recepcion intactos', () => {
  assert.match(html, /register_biomass_reception/);
  assert.match(html, /function save\(/);
  assert.match(html, /function buscarTraza\(|buscarTraza/);
});
