const { test, assert, PGlite, setup, plantingPayload, U, rid, fs, path, migrationsDir } = require('./helpers_cultivo_db');

const sqlText = fs.readFileSync(path.join(migrationsDir, 'MPCF-038_CULTIVO_SIEMBRA_V1.sql'), 'utf8').replace(/\r\n/g, '\n');
const skip = PGlite ? false : 'PGlite no instalado (pruebas de comportamiento SQL omitidas)';

test('MPCF-038 contrato estatico: RLS, sin acceso directo y sin tocar tablas existentes', () => {
  assert.match(sqlText, /alter table public\.cultivo_plantings enable row level security/);
  assert.match(sqlText, /revoke all on public\.cultivo_plantings from public, anon, authenticated/);
  assert.match(sqlText, /revoke all on public\.cultivo_audit_log from public, anon, authenticated/);
  assert.doesNotMatch(sqlText, /alter table public\.(agricultural_lots|biomass_receptions|big_bags)/i);
  assert.doesNotMatch(sqlText, /^(?!\s*--).*\b(drop table|truncate)\b/im);
  assert.match(sqlText, /private\.cultivo_require_access\('cultivo\.write'\)/);
  assert.match(sqlText, /grant execute on function public\.cultivo_create_planting\(jsonb\) to authenticated/);
});

test('MPCF-038 siembra: crea con codigo unico, calcula derivados y no los almacena', { skip }, async () => {
  const env = await setup();
  const out = await env.call(U.eco, 'cultivo_create_planting', plantingPayload(env));
  assert.match(out.planting_code, /^SIE-\d{5}$/);
  assert.equal(out.idempotent_replay, false);
  assert.equal(Number(out.germination_pct), 84.27);
  assert.equal(Number(out.initial_mortality_pct), 10);
  assert.equal(out.plants_available, 900);
  const cols = (await env.db.query(`select column_name from information_schema.columns where table_name='cultivo_plantings'`)).rows.map((r) => r.column_name);
  for (const derived of ['germination_pct', 'initial_mortality_pct', 'plants_available', 'plants_growing']) {
    assert.ok(!cols.includes(derived), `${derived} no debe almacenarse`);
  }
});

test('MPCF-038 siembra: reintento con el mismo request_id no duplica; codigo duplicado se rechaza', { skip }, async () => {
  const env = await setup();
  const payload = plantingPayload(env, { planting_code: 'p15' });
  const a = await env.call(U.eco, 'cultivo_create_planting', payload);
  const b = await env.call(U.eco, 'cultivo_create_planting', payload);
  assert.equal(a.id, b.id);
  assert.equal(b.idempotent_replay, true);
  assert.equal(a.planting_code, 'P15');
  await env.fails(U.eco, /DUPLICATE: planting_code/, 'cultivo_create_planting', plantingPayload(env, { planting_code: 'P15' }));
  const n = (await env.db.query('select count(*)::int n from cultivo_plantings')).rows[0].n;
  assert.equal(n, 1);
});

test('MPCF-038 siembra: validaciones bloqueantes y division por cero', { skip }, async () => {
  const env = await setup();
  await env.fails(U.eco, /seeds_germinated cannot exceed seeds_sent/, 'cultivo_create_planting', plantingPayload(env, { seeds_germinated: 3000 }));
  await env.fails(U.eco, /initial_dead_count cannot exceed planted_count/, 'cultivo_create_planting', plantingPayload(env, { initial_dead_count: 1001 }));
  await env.fails(U.eco, /planting_date cannot be in the future/, 'cultivo_create_planting', plantingPayload(env, { planting_date: '2999-01-01' }));
  await env.fails(U.eco, /light_end_date cannot precede/, 'cultivo_create_planting', plantingPayload(env, { light_start_date: '2025-10-15', light_end_date: '2025-10-01' }));
  await env.fails(U.eco, /seeds_sent must be >= 0/, 'cultivo_create_planting', plantingPayload(env, { seeds_sent: -1 }));
  await env.fails(U.eco, /planted_count is required/, 'cultivo_create_planting', plantingPayload(env, { planted_count: '' }));
  const zero = await env.call(U.eco, 'cultivo_create_planting', plantingPayload(env, { seeds_sent: 0, seeds_germinated: 0, planted_count: 0, initial_dead_count: 0 }));
  assert.equal(zero.germination_pct, null);
  assert.equal(zero.initial_mortality_pct, null);
});

test('MPCF-038 siembra: REF-EXT se conserva exactamente y el codigo maestro es inmutable', { skip }, async () => {
  const env = await setup();
  const ref = '  p19 / L2-ñ  ';
  const out = await env.call(U.eco, 'cultivo_create_planting', plantingPayload(env, { external_reference: ref }));
  assert.equal(out.external_reference, ref);
  await env.fails(U.eco, /planting_code cannot be modified/, 'cultivo_correct_planting', out.id, { planting_code: 'X1' }, 'x');
  await assert.rejects(() => env.db.query(`update cultivo_plantings set planting_code='Z9' where id=$1`, [out.id]), /immutable/);
});

test('MPCF-038 correcciones: exigen motivo, se auditan y conservan la historia', { skip }, async () => {
  const env = await setup();
  const out = await env.call(U.eco, 'cultivo_create_planting', plantingPayload(env));
  await env.fails(U.eco, /reason is required/, 'cultivo_correct_planting', out.id, { valve_number: '7' }, '  ');
  await env.fails(U.eco, /does not change any value/, 'cultivo_correct_planting', out.id, { valve_number: '6' }, 'sin cambio');
  const fixed = await env.call(U.eco, 'cultivo_correct_planting', out.id, { valve_number: '7', seeds_sent: 2400 }, 'Error de digitacion');
  assert.equal(fixed.valve_number, '7');
  const audit = (await env.db.query(`select action, reason, old_values, new_values from cultivo_audit_log where entity_id=$1 order by occurred_at, action`, [out.id])).rows;
  assert.deepEqual(audit.map((a) => a.action).sort(), ['CORRECT', 'CREATE']);
  const corr = audit.find((a) => a.action === 'CORRECT');
  assert.equal(corr.old_values.valve_number, '6');
  assert.equal(corr.new_values.valve_number, '7');
  await assert.rejects(() => env.db.query(`delete from cultivo_audit_log`), /AUDIT_IMMUTABLE/);
  await assert.rejects(() => env.db.query(`update cultivo_audit_log set reason='x'`), /AUDIT_IMMUTABLE/);
});

test('MPCF-038 permisos y organizacion: sin permiso, otra organizacion y acceso directo a tablas', { skip }, async () => {
  const env = await setup();
  await env.fails(U.noperm, /PERMISSION_DENIED: cultivo\.write/, 'cultivo_create_planting', plantingPayload(env));
  await env.fails(U.other, /ORGANIZATION_NOT_ALLOWED/, 'cultivo_create_planting', plantingPayload(env));
  await env.fails(null, /AUTH_REQUIRED/, 'cultivo_get_plantings');
  const mine = await env.call(U.eco, 'cultivo_create_planting', plantingPayload(env));
  assert.equal((await env.call(U.eco, 'cultivo_get_plantings')).length, 1);
  await env.fails(U.other, /ORGANIZATION_NOT_ALLOWED/, 'cultivo_get_plantings');
  assert.ok(mine.id);
  await env.db.exec('set role authenticated');
  await assert.rejects(() => env.db.query('select * from public.cultivo_plantings'), /permission denied/);
  await assert.rejects(() => env.db.query('select * from public.cultivo_audit_log'), /permission denied/);
  await env.db.exec('reset role');
});
