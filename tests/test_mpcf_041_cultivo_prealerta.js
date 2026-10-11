const { test, assert, PGlite, setup, plantingPayload, U, rid, fs, path, migrationsDir } = require('./helpers_cultivo_db');

const skip = PGlite ? false : 'PGlite no instalado (pruebas de comportamiento SQL omitidas)';
const sql041 = fs.readFileSync(path.join(migrationsDir, 'MPCF-041_CULTIVO_PREALERTA_V1.sql'), 'utf8');

const harvest = (plantingId, extra = {}) => ({
  request_id: rid(), planting_id: plantingId, harvest_date: '2025-12-01', biomass_type: 'FRESCA',
  plants_harvested: 400, post_establishment_loss: 0, declared_weight_kg: 600, planned_big_bag_count: 3,
  ...extra
});

async function prepare() {
  const env = await setup();
  const p = await env.call(U.eco, 'cultivo_create_planting', plantingPayload(env));
  const h = await env.call(U.eco, 'cultivo_register_harvest', harvest(p.id));
  return { env, p, h };
}

async function realReception(env, weights) {
  const org = (await env.db.query(`select organization_id o from profiles where id=$1`, [U.recv])).rows[0].o;
  const rec = (await env.db.query(`insert into biomass_receptions(organization_id, reception_code, status) values ($1,'REC-T-'||substr(gen_random_uuid()::text,1,6),'RECIBIDA') returning id`, [org])).rows[0].id;
  const bags = [];
  for (const [i, w] of weights.entries()) {
    bags.push((await env.db.query(`insert into big_bags(reception_id, big_bag_code, declared_weight_kg, verified_weight_kg) values ($1,$2,200,$3) returning id`, [rec, `BB-${i}`, w])).rows[0].id);
  }
  return { rec, bags };
}

test('MPCF-041 contrato estatico: no toca recepciones/inventario ni register_biomass_reception', () => {
  const body = sql041.replace(/^\s*--.*$/gm, '');
  assert.doesNotMatch(body, /insert into public\.(biomass_receptions|big_bags|material_availability|material_movements)/i);
  assert.doesNotMatch(body, /update public\.(biomass_receptions|big_bags|material_availability)/i);
  assert.doesNotMatch(body, /register_biomass_reception/);
});

test('MPCF-041 prealerta: no crea inventario ni recepcion y es idempotente', { skip }, async () => {
  const { env, h } = await prepare();
  const counts = async () => (await env.db.query(`select (select count(*) from biomass_receptions)::int r, (select count(*) from big_bags)::int b, (select count(*) from material_availability)::int m`)).rows[0];
  const before = await counts();
  const payload = { request_id: rid(), harvest_id: h.id, unit_weights: [200, 200, 200] };
  const a = await env.call(U.eco, 'cultivo_send_prealert', payload);
  const b = await env.call(U.eco, 'cultivo_send_prealert', { ...payload, request_id: rid() });
  assert.equal(a.id, b.id);
  assert.equal(b.idempotent_replay, true);
  assert.deepEqual(await counts(), before);
  assert.equal(a.status, 'ENVIADA');
  assert.match(a.prealert_code, /^PRE-\d{5}$/);
  assert.equal(a.units.length, 3);
  assert.equal(a.units.every((u) => u.inventory_confirmed === false && u.linked === false), true);
  assert.equal((await env.db.query('select count(*)::int n from cultivo_prealerts')).rows[0].n, 1);
});

test('MPCF-041 prealerta: validaciones de pesos y datos de la cosecha', { skip }, async () => {
  const { env, p, h } = await prepare();
  await env.fails(U.eco, /exactly 3 entries/, 'cultivo_send_prealert', { request_id: rid(), harvest_id: h.id, unit_weights: [300, 300] });
  await env.fails(U.eco, /do not add up/, 'cultivo_send_prealert', { request_id: rid(), harvest_id: h.id, unit_weights: [200, 200, 100] });
  const noBags = await env.call(U.eco, 'cultivo_register_harvest', harvest(p.id, { planned_big_bag_count: null, plants_harvested: 10 }));
  await env.fails(U.eco, /no planned_big_bag_count/, 'cultivo_send_prealert', { request_id: rid(), harvest_id: noBags.id });
  const noWeights = await env.call(U.eco, 'cultivo_send_prealert', { request_id: rid(), harvest_id: (await env.call(U.eco, 'cultivo_register_harvest', harvest(p.id, { plants_harvested: 10 }))).id });
  assert.equal(noWeights.units.every((u) => u.declared_weight_kg === null), true);
  assert.equal((await env.db.query('select count(*)::int n from cultivo_prealerts')).rows[0].n, 1);
});

test('MPCF-041 vinculo: recepcion parcial, completa, diferencia y peso declarado intacto', { skip }, async () => {
  const { env, h } = await prepare();
  const pre = await env.call(U.eco, 'cultivo_send_prealert', { request_id: rid(), harvest_id: h.id, unit_weights: [200, 200, 200] });
  const { rec, bags } = await realReception(env, [195, 210]);
  const links = [{ unit_id: pre.units[0].unit_id, big_bag_id: bags[0] }, { unit_id: pre.units[1].unit_id, big_bag_id: bags[1] }];
  const partial = await env.call(U.recv, 'cultivo_link_prealert_reception', { prealert_id: pre.id, reception_id: rec, links });
  assert.equal(partial.status, 'PARCIAL');
  assert.equal(Number(partial.units[0].difference_kg), -5);
  assert.equal(Number(partial.units[1].difference_kg), 10);
  assert.equal(Number(partial.units[0].declared_weight_kg), 200);
  assert.equal(partial.units[2].linked, false);
  const again = await env.call(U.recv, 'cultivo_link_prealert_reception', { prealert_id: pre.id, reception_id: rec, links });
  assert.equal(again.status, 'PARCIAL');
  assert.equal((await env.db.query('select count(*)::int n from cultivo_prealert_receipts')).rows[0].n, 2);
  const second = await realReception(env, [205]);
  const done = await env.call(U.recv, 'cultivo_link_prealert_reception', { prealert_id: pre.id, reception_id: second.rec, links: [{ unit_id: pre.units[2].unit_id, big_bag_id: second.bags[0] }] });
  assert.equal(done.status, 'RECIBIDA');
  const bagWeight = (await env.db.query('select verified_weight_kg v from big_bags where id=$1', [bags[0]])).rows[0].v;
  assert.equal(Number(bagWeight), 195);
  await env.fails(U.eco, /PREALERT_LINKED|PREALERT_FINAL_STATE/, 'cultivo_cancel_prealert', pre.id, 'x');
});

test('MPCF-041 vinculo: rechaza duplicados, Big Bags ajenos, organizacion y permisos', { skip }, async () => {
  const { env, h } = await prepare();
  const pre = await env.call(U.eco, 'cultivo_send_prealert', { request_id: rid(), harvest_id: h.id });
  const one = await realReception(env, [200, 200]);
  const two = await realReception(env, [200]);
  await env.call(U.recv, 'cultivo_link_prealert_reception', { prealert_id: pre.id, reception_id: one.rec, links: [{ unit_id: pre.units[0].unit_id, big_bag_id: one.bags[0] }] });
  await env.fails(U.recv, /unit already linked/, 'cultivo_link_prealert_reception', { prealert_id: pre.id, reception_id: one.rec, links: [{ unit_id: pre.units[0].unit_id, big_bag_id: one.bags[1] }] });
  await env.fails(U.recv, /Big Bag already linked/, 'cultivo_link_prealert_reception', { prealert_id: pre.id, reception_id: one.rec, links: [{ unit_id: pre.units[1].unit_id, big_bag_id: one.bags[0] }] });
  await env.fails(U.recv, /does not belong to the reception/, 'cultivo_link_prealert_reception', { prealert_id: pre.id, reception_id: one.rec, links: [{ unit_id: pre.units[1].unit_id, big_bag_id: two.bags[0] }] });
  await env.fails(U.recv, /unit does not belong/, 'cultivo_link_prealert_reception', { prealert_id: pre.id, reception_id: one.rec, links: [{ unit_id: rid(), big_bag_id: one.bags[1] }] });
  await env.fails(U.noperm, /PERMISSION_DENIED: reception\.write/, 'cultivo_link_prealert_reception', { prealert_id: pre.id, reception_id: one.rec, links: [] });
  await env.fails(U.other, /PERMISSION_DENIED|ORGANIZATION_NOT_ALLOWED/, 'cultivo_get_prealerts');
  assert.equal((await env.call(U.recv, 'cultivo_get_prealerts')).length, 1);
});

test('MPCF-041 cancelacion y anulacion de cosecha liberan saldo con auditoria', { skip }, async () => {
  const { env, p, h } = await prepare();
  const pre = await env.call(U.eco, 'cultivo_send_prealert', { request_id: rid(), harvest_id: h.id });
  await env.fails(U.eco, /PREALERT_ACTIVE/, 'cultivo_void_harvest', h.id, 'error');
  const c = await env.call(U.eco, 'cultivo_cancel_prealert', pre.id, 'Cosecha pospuesta');
  assert.equal(c.status, 'CANCELADA');
  await env.fails(U.eco, /reason is required/, 'cultivo_void_harvest', h.id, ' ');
  const v = await env.call(U.eco, 'cultivo_void_harvest', h.id, 'Digitacion erronea');
  assert.equal(v.status, 'ANULADA');
  const planting = (await env.call(U.eco, 'cultivo_get_plantings'))[0];
  assert.equal(planting.plants_pending, 900);
  assert.equal((await env.db.query(`select count(*)::int n from cultivo_audit_log where entity_type in ('HARVEST','PREALERT')`)).rows[0].n, 4);
  await assert.rejects(() => env.db.query('delete from cultivo_prealerts'), /PREALERT_DELETE_FORBIDDEN/);
  assert.ok(p.id);
});

test('MPCF-041 genealogia: siembra -> cosecha -> prealerta -> recepcion -> Big Bag consultable', { skip }, async () => {
  const { env, p, h } = await prepare();
  const pre = await env.call(U.eco, 'cultivo_send_prealert', { request_id: rid(), harvest_id: h.id });
  const { rec, bags } = await realReception(env, [190]);
  const linked = await env.call(U.recv, 'cultivo_link_prealert_reception', { prealert_id: pre.id, reception_id: rec, links: [{ unit_id: pre.units[0].unit_id, big_bag_id: bags[0] }] });
  assert.equal(linked.planting_code, p.planting_code);
  assert.equal(linked.units[0].big_bag_id, bags[0]);
  assert.equal(linked.units[0].reception_id, rec);
  assert.equal(linked.units[0].inventory_confirmed, false);
  await env.db.query(`insert into material_availability(reception_id, quantity_available_kg) values ($1, 190)`, [rec]);
  const after = (await env.call(U.recv, 'cultivo_get_prealerts'))[0];
  assert.equal(after.units[0].inventory_confirmed, true);
});
