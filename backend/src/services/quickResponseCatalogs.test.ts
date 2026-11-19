import { test } from 'node:test';
import assert from 'node:assert/strict';
import {
  MAX_CATALOG_SESSIONS,
  catalogStoragePrefix,
  copyDestination,
  decideShare,
  dedupeKey,
  downloadUrl,
  fold,
  isOutdatedAppVersion,
  pendingInOrder,
  planJoin,
  primaryAttachment,
  sessionQuickResponsesPrefix,
  storagePathFromUrl,
  type QuickResponseItem,
  type SessionLite,
} from './quickResponseCatalogs';

const ACC = 'owner-uid';
const BUCKET = 'whathero.firebasestorage.app';
const live = (id: string, catalogId: string | null = null): SessionLite => ({ id, exists: true, deleting: false, catalogId });
const qr = (id: string, data: Record<string, any>, attachmentFingerprint?: string): QuickResponseItem => ({
  id,
  data: { title: '', text: '', ...data },
  attachmentFingerprint,
});

// --- Quién se une a qué ---

test('sin catálogo: se crea uno y la línea desde la que se comparte va primera', () => {
  const d = decideShare(live('A'), [live('B'), live('C')], 0);
  assert.deepEqual(d, { ok: true, catalogId: null, joining: ['A', 'B', 'C'] });
});

test('con catálogo: las otras se unen al suyo, y la que ya estaba no se vuelve a unir', () => {
  const d = decideShare(live('A', 'cat1'), [live('B'), live('C', 'cat1')], 2);
  assert.deepEqual(d, { ok: true, catalogId: 'cat1', joining: ['B'] });
});

test('una línea que comparte con otro grupo no se cambia de grupo sola', () => {
  const d = decideShare(live('A'), [live('B', 'otro')], 0);
  assert.deepEqual(d, { ok: false, reason: 'in_other_catalog', sessionId: 'B' });
});

test('una lápida o una línea que no existe no entran, ni como origen ni como destino', () => {
  assert.deepEqual(decideShare({ ...live('A'), deleting: true }, [live('B')], 0), { ok: false, reason: 'deleting', sessionId: 'A' });
  assert.deepEqual(decideShare(live('A'), [{ ...live('B'), deleting: true }], 0), { ok: false, reason: 'deleting', sessionId: 'B' });
  assert.deepEqual(decideShare(live('A'), [{ ...live('B'), exists: false }], 0), { ok: false, reason: 'not_found', sessionId: 'B' });
});

test('compartir consigo misma o con nadie no es compartir', () => {
  assert.deepEqual(decideShare(live('A'), [], 0), { ok: false, reason: 'too_few' });
  assert.deepEqual(decideShare(live('A'), [live('A')], 0), { ok: false, reason: 'too_few' });
  assert.deepEqual(decideShare(live('A', 'cat1'), [live('B', 'cat1')], 2), { ok: false, reason: 'already_shared' });
});

test(`un grupo tiene ${MAX_CATALOG_SESSIONS} líneas como máximo, contando las que ya estaban`, () => {
  const others = Array.from({ length: 5 }, (_, i) => live(`S${i}`));
  assert.equal(decideShare(live('A', 'cat1'), others, MAX_CATALOG_SESSIONS - 4).ok, false);
  assert.equal(decideShare(live('A', 'cat1'), others, MAX_CATALOG_SESSIONS - 5).ok, true);
});

// --- Juntar sin duplicados ---

test('plegar ignora mayúsculas, acentos, la ñ y los espacios de más', () => {
  assert.equal(fold('  Años   de  GARANTÍA '), 'anos de garantia');
  assert.equal(fold(undefined), '');
});

test('el adjunto que cuenta es el que se envía: documento > video > imagen', () => {
  assert.deepEqual(primaryAttachment({ imageUrl: 'i', documentUrl: 'd' }), { kind: 'document', url: 'd' });
  assert.deepEqual(primaryAttachment({ imageUrl: 'i', videoUrl: '' }), { kind: 'image', url: 'i' });
  assert.equal(primaryAttachment({ imageUrl: '', videoUrl: '  ' }), null);
});

test('la misma foto en dos líneas (URLs distintas, mismo md5) es la misma respuesta', () => {
  const a = qr('a', { title: 'Promo', text: 'Hoy', imageUrl: 'https://x/a.jpg' }, 'md5-1');
  const b = qr('b', { title: 'promo', text: 'hoy ', imageUrl: 'https://x/b.jpg' }, 'md5-1');
  const c = qr('c', { title: 'Promo', text: 'Hoy', imageUrl: 'https://x/c.jpg' }, 'md5-2');
  assert.equal(dedupeKey(a), dedupeKey(b));
  assert.notEqual(dedupeKey(a), dedupeKey(c));
});

test('sin md5 (URL externa o archivo perdido) se compara la URL', () => {
  const a = qr('a', { title: 'Menú', imageUrl: 'https://cdn/menu.jpg' });
  const b = qr('b', { title: 'Menú', imageUrl: 'https://cdn/menu.jpg' });
  assert.equal(dedupeKey(a), dedupeKey(b));
});

test('juntar: las idénticas no se copian, las de mismo título y otro texto sí, y se cuentan', () => {
  const existing = [
    qr('a1', { title: 'Precios', text: 'Desde $200', order: 0 }),
    qr('a2', { title: 'Horario', text: '9 a 6', order: 1 }),
  ];
  const incoming = [
    {
      sessionId: 'B',
      items: [
        qr('b1', { title: 'precios', text: 'desde  $200', order: 0 }), // idéntica
        qr('b2', { title: 'Horario', text: '10 a 7', order: 1 }), // mismo título
        qr('b3', { title: 'Ubicación', text: 'Calle 1', order: 2 }),
      ],
    },
  ];
  const plan = planJoin(existing, incoming);
  assert.deepEqual(plan.toCreate.map((i) => i.id), ['b2', 'b3']);
  assert.deepEqual(plan.perSession, [{ sessionId: 'B', total: 3, duplicates: 1, sameTitle: 1 }]);
  assert.equal(plan.finalTotal, 4);
});

test('lo que entra va después de lo que ya hay, en el orden en que la línea lo veía', () => {
  const existing = [qr('a1', { title: 'A', order: 7 }), qr('a2', { title: 'B', order: 3 })];
  const incoming = [
    {
      sessionId: 'B',
      items: [
        // Hay docs con el mismo `order`: a igual order va primero el más viejo
        // (b2 no tiene createdAt, cuenta como 0).
        qr('b1', { title: 'X', order: 2, createdAt: { toMillis: () => 1 } }),
        qr('b2', { title: 'Y', order: 2 }),
        qr('b3', { title: 'Z' }), // sin order: al final
      ],
    },
    { sessionId: 'C', items: [qr('c1', { title: 'W', order: 0 })] },
  ];
  const plan = planJoin(existing, incoming);
  assert.deepEqual(plan.toCreate.map((i) => [i.id, i.data.order]), [['b2', 8], ['b1', 9], ['b3', 10], ['c1', 11]]);
});

test('una línea que se une a sí misma dos veces no duplica: el segundo paso no encuentra nada nuevo', () => {
  const items = [qr('b1', { title: 'X', text: '1' }), qr('b2', { title: 'Y', text: '2' })];
  const first = planJoin([], [{ sessionId: 'B', items }]);
  const already = first.toCreate.map((i) => qr(i.id, i.data));
  const again = planJoin(already, [{ sessionId: 'B', items }]);
  assert.equal(again.toCreate.length, 0);
  // Los ids que ya están no cuentan como duplicados: son la misma respuesta.
  assert.deepEqual(again.perSession, [{ sessionId: 'B', total: 0, duplicates: 0, sameTitle: 0 }]);
});

test('retomar no pisa lo editado: un id que ya existe se salta aunque su contenido cambió', () => {
  const edited = [qr('b1', { title: 'X editada', text: 'nuevo', order: 0 })];
  const plan = planJoin(edited, [{ sessionId: 'B', items: [qr('b1', { title: 'X', text: 'viejo' })] }]);
  assert.equal(plan.toCreate.length, 0);
});

test('dos líneas nuevas con la misma respuesta: entra la de la primera', () => {
  const plan = planJoin([], [
    { sessionId: 'A', items: [qr('a1', { title: 'Hola', text: 'Bienvenido' })] },
    { sessionId: 'B', items: [qr('b1', { title: 'hola', text: 'bienvenido' })] },
  ]);
  assert.deepEqual(plan.toCreate.map((i) => i.id), ['a1']);
  assert.equal(plan.perSession[1].duplicates, 1);
});

// --- Storage ---

test('los prefijos terminan en "/" y no abarcan a un catálogo o una línea cuyo id empieza igual', () => {
  const cat = catalogStoragePrefix('accounts', ACC, 'abc');
  assert.equal(cat, `accounts/${ACC}/quick_response_catalogs/abc/`);
  assert.equal(`accounts/${ACC}/quick_response_catalogs/abcd/x.jpg`.startsWith(cat), false);
  const own = sessionQuickResponsesPrefix('accounts', ACC, '52155');
  assert.equal(own, `accounts/${ACC}/whatsapp_sessions/52155/quick_responses/`);
});

test('el catálogo vive fuera del prefijo que se borra al eliminar una línea', () => {
  const cat = catalogStoragePrefix('accounts', ACC, 'abc');
  assert.equal(cat.startsWith(`accounts/${ACC}/whatsapp_sessions/`), false);
});

test('sólo se copian archivos de nuestro bucket y de esta cuenta', () => {
  const path = `accounts/${ACC}/whatsapp_sessions/52155/quick_responses/q1-1.jpg`;
  const url = downloadUrl(BUCKET, path, 'tok');
  assert.equal(storagePathFromUrl(url, BUCKET, 'accounts', ACC), path);
  assert.equal(storagePathFromUrl(url, 'otro-bucket', 'accounts', ACC), null);
  assert.equal(storagePathFromUrl(url, BUCKET, 'accounts', 'otra-cuenta'), null);
  assert.equal(storagePathFromUrl(url, BUCKET, 'accounts_dev', ACC), null);
  assert.equal(storagePathFromUrl('https://cdn.example.com/menu.jpg', BUCKET, 'accounts', ACC), null);
  const sneaky = downloadUrl(BUCKET, `accounts/${ACC}/../otra/x.jpg`, 'tok');
  assert.equal(storagePathFromUrl(sneaky, BUCKET, 'accounts', ACC), null);
});

test('la copia lleva el id de la respuesta y repetirla cae en el mismo lugar', () => {
  const dest = `accounts/${ACC}/quick_response_catalogs/c1/`;
  assert.equal(copyDestination(`x/quick_responses/q1-123.jpg`, dest, 'q1'), `${dest}q1-123.jpg`);
  assert.equal(copyDestination(`x/media/wamid.jpg`, dest, 'q1'), `${dest}q1-wamid.jpg`);
  assert.equal(copyDestination(`x/media/wamid.jpg`, dest, 'q1'), copyDestination(`x/media/wamid.jpg`, dest, 'q1'));
});

// --- Apps viejas ---

test('una app sin app_version o con build menor no conoce el catálogo; "unknown" no se cuenta', () => {
  assert.equal(isOutdatedAppVersion(undefined, 23), true);
  assert.equal(isOutdatedAppVersion('1.3.5+22', 23), true);
  assert.equal(isOutdatedAppVersion('1.3.6+23', 23), false);
  assert.equal(isOutdatedAppVersion('unknown', 23), false);
});

// --- Pendientes ---

test('los pendientes se procesan por rank, y se puede pedir sólo un tipo', () => {
  const pending = { B: { op: 'join', rank: 1 }, A: { op: 'join', rank: 0 }, C: { op: 'leave', rank: 0 } };
  assert.deepEqual(pendingInOrder(pending), [['A', 'join'], ['C', 'leave'], ['B', 'join']]);
  assert.deepEqual(pendingInOrder(pending, ['leave']), [['C', 'leave']]);
  assert.deepEqual(pendingInOrder(undefined), []);
});
