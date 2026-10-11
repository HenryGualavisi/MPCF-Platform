const { test, assert, PGlite, setup, plantingPayload, U, rid } = require('./helpers_cultivo_db');

const skip = PGlite ? false : 'PGlite no instalado (pruebas de comportamiento SQL omitidas)';

const fert = (plantingId, extra = {}) => ({
  request_id: rid(), planting_id: plantingId, application_date: '2025-10-01', phase: 'VEGETATIVA',
  items: [
    { product_label: 'RAIZAL', dose: 2, dose_unit: 'kg', application_count: 1, input_supplier_name: 'Agro SA', unit_cost: 3.5 },
    { product_label: 'nitrato de potasio', dose: 5, dose_unit: 'g/L' }
  ],
  ...extra
});
const harvest = (plantingId, extra = {}) => ({
  request_id: rid(), planting_id: plantingId, harvest_date: '2025-12-01', biomass_type: 'FRESCA',
  plants_harvested: 400, post_establishment_loss: 50, declared_weight_kg: 626, planned_big_bag_count: 3,
  traceability_reference: ' REF-ext 01 ', ...extra
});

test('MPCF-039 fertilizacion: multiples aplicaciones y productos, idempotencia, sin duplicados', { skip }, async () => {
  const env = await setup();
  const p = await env.call(U.eco, 'cultivo_create_planting', plantingPayload(env));
  const payload = fert(p.id);
  const a = await env.call(U.eco, 'cultivo_register_fertilization', payload);
  const b = await env.call(U.eco, 'cultivo_register_fertilization', payload);
  assert.equal(a.id, b.id);
  assert.equal(b.idempotent_replay, true);
  assert.equal(a.items.length, 2);
  assert.equal(a.items[0].product_label, 'RAIZAL');
  assert.equal(a.items[1].unit_cost, null);
  await env.call(U.eco, 'cultivo_register_fertilization', fert(p.id, { application_date: '2025-10-15' }));
  const list = await env.call(U.eco, 'cultivo_get_fertilizations', p.id);
  assert.equal(list.length, 2);
  assert.equal((await env.db.query('select count(*)::int n from cultivo_fertilization_items')).rows[0].n, 4);
});

test('MPCF-039 fertilizacion: validaciones, anulacion con motivo y auditoria', { skip }, async () => {
  const env = await setup();
  const p = await env.call(U.eco, 'cultivo_create_planting', plantingPayload(env));
  await env.fails(U.eco, /items must contain/, 'cultivo_register_fertilization', fert(p.id, { items: [] }));
  await env.fails(U.eco, /dose must be >= 0|dose/, 'cultivo_register_fertilization', fert(p.id, { items: [{ product_label: 'X', dose: 0, dose_unit: 'kg' }] }));
  await env.fails(U.eco, /dose_unit is required/, 'cultivo_register_fertilization', fert(p.id, { items: [{ product_label: 'X', dose: 1 }] }));
  await env.fails(U.eco, /precede planting_date/, 'cultivo_register_fertilization', fert(p.id, { application_date: '2025-01-01' }));
  await env.fails(U.eco, /in the future/, 'cultivo_register_fertilization', fert(p.id, { application_date: '2999-01-01' }));
  await env.fails(U.eco, /NOT_FOUND/, 'cultivo_register_fertilization', fert(rid()));
  assert.equal((await env.db.query('select count(*)::int n from cultivo_fertilization_applications')).rows[0].n, 0);
  const a = await env.call(U.eco, 'cultivo_register_fertilization', fert(p.id));
  await env.fails(U.eco, /reason is required/, 'cultivo_void_fertilization', a.id, '');
  const v = await env.call(U.eco, 'cultivo_void_fertilization', a.id, 'Registro duplicado');
  assert.equal(v.status, 'ANULADA');
  await env.fails(U.eco, /FERT_ALREADY_VOID/, 'cultivo_void_fertilization', a.id, 'otra vez');
  await assert.rejects(() => env.db.query('delete from cultivo_fertilization_applications'), /FERT_DELETE_FORBIDDEN/);
  await assert.rejects(() => env.db.query(`update cultivo_fertilization_items set dose=9`), /FERT_ITEMS_IMMUTABLE/);
  assert.equal((await env.db.query(`select count(*)::int n from cultivo_audit_log where entity_type='FERTILIZATION'`)).rows[0].n, 2);
});

test('MPCF-039 fertilizacion: permisos y organizacion', { skip }, async () => {
  const env = await setup();
  const p = await env.call(U.eco, 'cultivo_create_planting', plantingPayload(env));
  await env.fails(U.noperm, /PERMISSION_DENIED/, 'cultivo_register_fertilization', fert(p.id));
  await env.fails(U.other, /ORGANIZATION_NOT_ALLOWED/, 'cultivo_register_fertilization', fert(p.id));
  await env.fails(null, /AUTH_REQUIRED/, 'cultivo_get_fertilizations', p.id);
});

test('MPCF-040 cosecha: multiples eventos, herencia y saldo explicito', { skip }, async () => {
  const env = await setup();
  const p = await env.call(U.eco, 'cultivo_create_planting', plantingPayload(env)); // disponible 900
  assert.equal(p.plants_pending, 900);
  const h1 = await env.call(U.eco, 'cultivo_register_harvest', harvest(p.id));
  assert.equal(h1.lot_label, 'L2');
  assert.equal(h1.variety, 'MERLOT');
  assert.equal(h1.traceability_reference, ' REF-ext 01 ');
  const cols = (await env.db.query(`select column_name from information_schema.columns where table_name='cultivo_harvest_events'`)).rows.map((r) => r.column_name);
  for (const inherited of ['lot_label', 'variety', 'planting_date', 'seed_supplier_name_declared']) assert.ok(!cols.includes(inherited));
  await env.call(U.eco, 'cultivo_register_harvest', harvest(p.id, { plants_harvested: 200, post_establishment_loss: 0, harvest_date: '2025-12-10' }));
  const list = (await env.call(U.eco, 'cultivo_get_plantings'))[0];
  assert.equal(list.total_harvested, 600);
  assert.equal(list.total_post_establishment_loss, 50);
  assert.equal(list.plants_pending, 900 - 600 - 50);
  assert.equal((await env.call(U.eco, 'cultivo_get_harvests', p.id)).length, 2);
});

test('MPCF-040 cosecha: idempotencia, saldo no negativo y validaciones', { skip }, async () => {
  const env = await setup();
  const p = await env.call(U.eco, 'cultivo_create_planting', plantingPayload(env));
  const payload = harvest(p.id);
  const a = await env.call(U.eco, 'cultivo_register_harvest', payload);
  const b = await env.call(U.eco, 'cultivo_register_harvest', payload);
  assert.equal(a.id, b.id);
  assert.equal((await env.db.query('select count(*)::int n from cultivo_harvest_events')).rows[0].n, 1);
  await env.fails(U.eco, /BALANCE_EXCEEDED/, 'cultivo_register_harvest', harvest(p.id, { plants_harvested: 451, post_establishment_loss: 0 }));
  await env.fails(U.eco, /precede planting_date/, 'cultivo_register_harvest', harvest(p.id, { harvest_date: '2025-01-01' }));
  await env.fails(U.eco, /in the future/, 'cultivo_register_harvest', harvest(p.id, { harvest_date: '2999-01-01' }));
  await env.fails(U.eco, /biomass_type/, 'cultivo_register_harvest', harvest(p.id, { biomass_type: 'OTRA' }));
  await env.fails(U.eco, /VALIDATION/, 'cultivo_register_harvest', harvest(p.id, { plants_harvested: 0, post_establishment_loss: 0 }));
  await env.fails(U.eco, /VALIDATION/, 'cultivo_register_harvest', harvest(p.id, { declared_weight_kg: 0 }));
  await env.fails(U.eco, /planned_big_bag_count must be >= 1/, 'cultivo_register_harvest', harvest(p.id, { planned_big_bag_count: 0 }));
  await env.fails(U.eco, /plants_harvested must be an integer/, 'cultivo_register_harvest', harvest(p.id, { plants_harvested: 1.5 }));
});

test('MPCF-040 siembra: correcciones no pueden dejar saldo negativo; cierre exige saldo 0', { skip }, async () => {
  const env = await setup();
  const p = await env.call(U.eco, 'cultivo_create_planting', plantingPayload(env));
  await env.call(U.eco, 'cultivo_register_harvest', harvest(p.id, { plants_harvested: 800, post_establishment_loss: 50 }));
  await env.fails(U.eco, /BALANCE_EXCEEDED/, 'cultivo_correct_planting', p.id, { planted_count: 900 }, 'reduccion');
  await env.fails(U.eco, /BALANCE_PENDING/, 'cultivo_close_planting', p.id, 'cierre');
  await env.call(U.eco, 'cultivo_register_harvest', harvest(p.id, { plants_harvested: 50, post_establishment_loss: 0 }));
  const closed = await env.call(U.eco, 'cultivo_close_planting', p.id, 'Ciclo completo');
  assert.equal(closed.status, 'CERRADO');
  assert.equal(closed.plants_pending, 0);
  await env.fails(U.eco, /PLANTING_CLOSED/, 'cultivo_register_harvest', harvest(p.id, { plants_harvested: 1 }));
  await env.fails(U.eco, /PLANTING_CLOSED/, 'cultivo_register_fertilization', fert(p.id));
  await env.fails(U.eco, /closed planting/, 'cultivo_correct_planting', p.id, { planted_count: 2000 }, 'no');
});

test('MPCF-040 saldo: la segunda cosecha que excede el saldo se rechaza (PGlite es de una sola conexion: no prueba concurrencia real)', { skip }, async () => {
  const env = await setup();
  const p = await env.call(U.eco, 'cultivo_create_planting', plantingPayload(env));
  const results = await Promise.allSettled([
    env.call(U.eco, 'cultivo_register_harvest', harvest(p.id, { plants_harvested: 600, post_establishment_loss: 0 })),
    env.call(U.eco, 'cultivo_register_harvest', harvest(p.id, { plants_harvested: 600, post_establishment_loss: 0 }))
  ]);
  assert.equal(results.filter((r) => r.status === 'fulfilled').length, 1);
});
