// ============================================
// Respuestas rápidas compartidas: Firestore y Storage.
//
// Las reglas puras viven en quickResponseCatalogs.ts. Aquí, lo que se escribe y
// en qué orden. Tres reglas que no se rompen:
//
//   1. `sid ∈ catalog.sessionIds ⟺ session.quick_responses_catalog == cid`.
//      Siempre en la misma transacción, y sólo desde aquí.
//   2. Primero el cambio de catálogo, después la copia. Desde la transacción,
//      las reglas niegan escribir en la colección propia de una línea que
//      comparte: lo que alguien edite mientras se copia no se pierde. La copia
//      queda anotada en `pending` y se puede repetir (crea por id y salta los
//      que ya están), así que un reinicio a mitad la termina el barrido.
//   3. Eliminar una línea nunca borra nada de otra línea viva, salvo que el
//      owner lo haya pedido al eliminarla (`mode: 'delete'`).
//
// Ver CLAUDE.md, "🔗 Respuestas rápidas compartidas".
// ============================================
import admin from 'firebase-admin';
import { randomUUID } from 'crypto';
import { ACCOUNTS_COLLECTION } from '../config/env';
import { canAccessSession } from './memberAccess';
import { isSessionGone } from './sessionSupervisor';
import {
  ATTACHMENT_URL_FIELDS,
  CATALOGS_COLLECTION,
  DEVICE_STALE_MS,
  SHARE_ERRORS,
  catalogStoragePrefix,
  copyDestination,
  decideShare,
  downloadUrl,
  isOutdatedAppVersion,
  pendingInOrder,
  planJoin,
  primaryAttachment,
  sessionQuickResponsesPrefix,
  sortForCatalog,
  storagePathFromUrl,
  type JoinSummary,
  type PendingMap,
  type PendingOp,
  type QuickResponseItem,
  type SessionLite,
  type ShareDecision,
  type ShareRejection,
} from './quickResponseCatalogs';

type DocRef = admin.firestore.DocumentReference;
type DocSnap = admin.firestore.DocumentSnapshot;
type Reader = { getAll(...refs: DocRef[]): Promise<DocSnap[]> };

const LOG = '[QR compartidas]';
const RETRY_MS = 30_000;

const db = () => admin.firestore();
const bucket = () => admin.storage().bucket();
const now = () => admin.firestore.Timestamp.now();

function accountRef(accountId: string) {
  return db().collection(ACCOUNTS_COLLECTION).doc(accountId);
}
function catalogRef(accountId: string, catalogId: string) {
  return accountRef(accountId).collection(CATALOGS_COLLECTION).doc(catalogId);
}
function itemsOf(accountId: string, catalogId: string) {
  return catalogRef(accountId, catalogId).collection('items');
}
function sessionRef(accountId: string, sessionId: string) {
  return accountRef(accountId).collection('whatsapp_sessions').doc(sessionId);
}
function ownOf(accountId: string, sessionId: string) {
  return sessionRef(accountId, sessionId).collection('quick_responses');
}

/** `quick_responses_catalog` del doc de sesión, o null si usa la suya. */
export function catalogIdOf(data: Record<string, any> | undefined): string | null {
  const id = data?.quick_responses_catalog;
  return typeof id === 'string' && id !== '' ? id : null;
}

function toLite(snap: DocSnap): SessionLite {
  const data = snap.data();
  return { id: snap.id, exists: snap.exists, deleting: !!data?.deleting_at, catalogId: catalogIdOf(data) };
}

// ---------------------------------------------------------------------------
// Un solo cambio a la vez por cuenta
// ---------------------------------------------------------------------------

// Proceso único (igual que la presencia y el borrado de sesiones). Serializa
// compartir, dejar de compartir, eliminar y el barrido de una misma cuenta, así
// ninguno ve el estado de otro a medias.
const locks = new Map<string, Promise<void>>();

function withAccountLock<T>(accountId: string, fn: () => Promise<T>): Promise<T> {
  const run = (locks.get(accountId) ?? Promise.resolve()).then(fn);
  const tail = run.then(
    () => undefined,
    () => undefined,
  );
  locks.set(accountId, tail);
  void tail.then(() => {
    if (locks.get(accountId) === tail) locks.delete(accountId);
  });
  return run;
}

// ---------------------------------------------------------------------------
// Copias
// ---------------------------------------------------------------------------

async function readItems(collection: admin.firestore.CollectionReference): Promise<QuickResponseItem[]> {
  const snap = await collection.get();
  return snap.docs.map((d) => ({ id: d.id, data: d.data() }));
}

/** El md5 de Storage del adjunto principal, para reconocer la misma foto en dos líneas. */
async function withFingerprints(accountId: string, items: QuickResponseItem[]): Promise<QuickResponseItem[]> {
  const b = bucket();
  return Promise.all(
    items.map(async (item) => {
      const attachment = primaryAttachment(item.data);
      const path = attachment && storagePathFromUrl(attachment.url, b.name, ACCOUNTS_COLLECTION, accountId);
      if (!path) return item;
      try {
        const [meta] = await b.file(path).getMetadata();
        return { ...item, attachmentFingerprint: meta.md5Hash ? `md5:${meta.md5Hash}` : null };
      } catch {
        return item; // archivo perdido: se compara la URL
      }
    }),
  );
}

/**
 * Copia los adjuntos de una respuesta a `destPrefix` (en el servidor, sin bajar
 * los bytes) y devuelve el doc con las URLs nuevas. Cada copia lleva su propio
 * token de descarga. Un archivo que ya no existe se deja con su URL: ya estaba
 * roto y no lo arreglamos copiándolo. Cualquier otro error lanza, y la copia
 * queda pendiente para el siguiente intento.
 */
async function copyAttachments(
  accountId: string,
  data: Record<string, any>,
  itemId: string,
  destPrefix: string,
): Promise<Record<string, any>> {
  const b = bucket();
  const patch: Record<string, string> = {};
  for (const field of ATTACHMENT_URL_FIELDS) {
    const url = data[field];
    if (typeof url !== 'string' || url === '') continue;
    const source = storagePathFromUrl(url, b.name, ACCOUNTS_COLLECTION, accountId);
    if (!source) continue; // URL externa: viaja tal cual
    const dest = copyDestination(source, destPrefix, itemId);
    if (dest === source) continue;
    const token = randomUUID();
    try {
      await b.file(source).copy(b.file(dest));
      await b.file(dest).setMetadata({ metadata: { firebaseStorageDownloadTokens: token } });
    } catch (error: any) {
      if (error?.code === 404) {
        console.warn(`${LOG} ${itemId}: el adjunto ${source} ya no existe; queda con su URL.`);
        continue;
      }
      throw error;
    }
    patch[field] = downloadUrl(b.name, dest, token);
  }
  return { ...data, ...patch };
}

/** `create` y no `set`: si ya existe es una copia anterior, y puede tener ediciones. */
async function createIfMissing(ref: DocRef, data: Record<string, any>): Promise<void> {
  try {
    await ref.create(data);
  } catch (error: any) {
    if (error?.code === 6) return; // ALREADY_EXISTS
    throw error;
  }
}

async function inBatches<T>(items: T[], size: number, fn: (item: T) => Promise<void>): Promise<void> {
  for (let i = 0; i < items.length; i += size) {
    await Promise.all(items.slice(i, i + size).map(fn));
  }
}

/**
 * Una línea que entra al catálogo: sus respuestas se copian (sin duplicados) y
 * después se borran de su colección propia. Los archivos de su carpeta NO se
 * borran: un envío que ya estaba en curso los sigue usando. Se van cuando se
 * elimine la línea.
 */
async function copySessionIntoCatalog(accountId: string, sessionId: string, catalogId: string): Promise<void> {
  const session = await sessionRef(accountId, sessionId).get();
  if (!session.exists || catalogIdOf(session.data()) !== catalogId) {
    console.warn(`${LOG} ${sessionId} ya no está en el catálogo ${catalogId}: no se copia nada.`);
    return;
  }
  const [existing, own] = await Promise.all([
    readItems(itemsOf(accountId, catalogId)).then((items) => withFingerprints(accountId, items)),
    readItems(ownOf(accountId, sessionId)).then((items) => withFingerprints(accountId, items)),
  ]);
  const plan = planJoin(existing, [{ sessionId, items: own }]);
  const prefix = catalogStoragePrefix(ACCOUNTS_COLLECTION, accountId, catalogId);
  await inBatches(plan.toCreate, 4, async (item) => {
    const data = await copyAttachments(accountId, item.data, item.id, prefix);
    await createIfMissing(itemsOf(accountId, catalogId).doc(item.id), data);
  });
  // Recién con todo copiado. Las reglas ya no dejan escribir ahí, así que no
  // hay nada nuevo que se pueda perder.
  await db().recursiveDelete(ownOf(accountId, sessionId));
  const s = plan.perSession[0];
  console.log(
    `${LOG} ${sessionId} → catálogo ${catalogId}: ${plan.toCreate.length} copiada(s), ` +
      `${s?.duplicates ?? 0} repetida(s), ${s?.sameTitle ?? 0} con el mismo título.`,
  );
}

/**
 * Una línea que deja de compartir se lleva una copia de todo el catálogo, con
 * sus adjuntos en su propia carpeta. Escribe en el subárbol de la sesión: nunca
 * sobre una que se está eliminando (dejaría huérfanos que reaparecen al
 * revincular el número).
 */
async function copyCatalogIntoSession(accountId: string, catalogId: string, sessionId: string): Promise<void> {
  if (isSessionGone(accountId, sessionId)) return;
  const session = await sessionRef(accountId, sessionId).get();
  if (!session.exists || session.data()?.deleting_at) return;
  if (catalogIdOf(session.data())) {
    console.warn(`${LOG} ${sessionId} volvió a compartir antes de terminar su copia: no se copia.`);
    return;
  }
  const [items, own] = await Promise.all([
    readItems(itemsOf(accountId, catalogId)),
    readItems(ownOf(accountId, sessionId)),
  ]);
  const ownIds = new Set(own.map((i) => i.id));
  const prefix = sessionQuickResponsesPrefix(ACCOUNTS_COLLECTION, accountId, sessionId);
  const toCopy = sortForCatalog(items).filter((i) => !ownIds.has(i.id));
  await inBatches(toCopy, 4, async (item) => {
    if (isSessionGone(accountId, sessionId)) return;
    const data = await copyAttachments(accountId, item.data, item.id, prefix);
    await createIfMissing(ownOf(accountId, sessionId).doc(item.id), { ...data, id: item.id });
  });
  console.log(`${LOG} ${sessionId} dejó el catálogo ${catalogId} con ${toCopy.length} respuesta(s) propias.`);
}

async function clearPending(accountId: string, catalogId: string, sessionId: string, op: PendingOp): Promise<void> {
  const ref = catalogRef(accountId, catalogId);
  await db().runTransaction(async (tx) => {
    const snap = await tx.get(ref);
    if (!snap.exists) return;
    const pending: PendingMap = { ...(snap.data()?.pending ?? {}) };
    if (pending[sessionId]?.op !== op) return; // la reemplazó otra operación
    delete pending[sessionId];
    tx.update(ref, { pending, updated_at: now() });
  });
}

/** Termina las copias anotadas en `pending`. Se puede repetir sin efecto doble. */
async function completePending(accountId: string, catalogId: string, ops?: PendingOp[]): Promise<void> {
  const snap = await catalogRef(accountId, catalogId).get();
  if (!snap.exists) return;
  for (const [sessionId, op] of pendingInOrder(snap.data()?.pending, ops)) {
    if (op === 'join') await copySessionIntoCatalog(accountId, sessionId, catalogId);
    else await copyCatalogIntoSession(accountId, catalogId, sessionId);
    await clearPending(accountId, catalogId, sessionId, op);
  }
}

const retries = new Map<string, NodeJS.Timeout>();

/** Una copia que falló se reintenta en 30 s; si vuelve a fallar, la retoma el barrido. */
function retrySoon(accountId: string, catalogId: string): void {
  const key = `${accountId}/${catalogId}`;
  if (retries.has(key)) return;
  const timer = setTimeout(() => {
    retries.delete(key);
    withAccountLock(accountId, () => completePending(accountId, catalogId)).catch((error) =>
      console.error(`${LOG} El reintento de ${catalogId} falló; lo retoma el barrido.`, error),
    );
  }, RETRY_MS);
  timer.unref?.();
  retries.set(key, timer);
}

/** Corre las copias pendientes; si fallan, quedan anotadas y se reintentan solas. */
async function settle(accountId: string, catalogId: string): Promise<boolean> {
  try {
    await completePending(accountId, catalogId);
    return true;
  } catch (error) {
    console.error(`${LOG} La copia de ${catalogId} quedó a medias; se reintenta sola.`, error);
    retrySoon(accountId, catalogId);
    return false;
  }
}

// ---------------------------------------------------------------------------
// Compartir
// ---------------------------------------------------------------------------

class ShareConflict extends Error {
  constructor(readonly reason: ShareRejection | 'catalog_missing', readonly sessionId?: string) {
    super(reason);
  }
}

interface ShareState {
  decision: ShareDecision;
  catalogData?: Record<string, any>;
}

/** Lee lo necesario para decidir. Sirve fuera y dentro de una transacción. */
async function loadShareState(reader: Reader, accountId: string, ids: string[]): Promise<ShareState> {
  const snaps = await reader.getAll(...ids.map((id) => sessionRef(accountId, id)));
  const lites = snaps.map(toLite);
  const from = lites[0];
  let catalogData: Record<string, any> | undefined;
  if (from.exists && from.catalogId) {
    const [catalog] = await reader.getAll(catalogRef(accountId, from.catalogId));
    if (!catalog.exists) {
      console.error(`${LOG} ${from.id} apunta al catálogo ${from.catalogId}, que no existe.`);
      throw new ShareConflict('catalog_missing', from.id);
    }
    catalogData = catalog.data();
  }
  const size = Array.isArray(catalogData?.sessionIds) ? catalogData!.sessionIds.length : 0;
  return { decision: decideShare(from, lites.slice(1), size), catalogData };
}

/** Cuenta los dispositivos del equipo con una app que no ve el catálogo. Es un aviso: nunca falla. */
async function countOutdatedDevices(accountId: string, sessionIds: string[]): Promise<number> {
  try {
    const snap = await accountRef(accountId).collection('devices').get();
    let count = 0;
    for (const doc of snap.docs) {
      const d = doc.data();
      const seen = d.last_seen_at?.toMillis?.();
      if (typeof seen === 'number' && Date.now() - seen > DEVICE_STALE_MS) continue;
      if (!isOutdatedAppVersion(d.app_version)) continue;
      const uid = typeof d.uid === 'string' ? d.uid : null;
      if (!uid) {
        count++; // legacy, sin dueño conocido
        continue;
      }
      for (const sid of sessionIds) {
        if (await canAccessSession(accountId, uid, sid)) {
          count++;
          break;
        }
      }
    }
    return count;
  } catch (error) {
    console.warn(`${LOG} No se pudieron contar los dispositivos desactualizados:`, error);
    return 0;
  }
}

export type ShareResult =
  | { ok: false; reason: ShareRejection | 'catalog_missing' | 'not_shared'; sessionId?: string; error: string }
  | {
      ok: true;
      dryRun: boolean;
      catalogId: string | null;
      joining: string[];
      /** Sólo en `dryRun`: el plan que el owner confirma. */
      perSession?: JoinSummary[];
      finalTotal?: number;
      outdatedDevices?: number;
      /** La copia quedó a medias y se completa sola. */
      pending?: boolean;
    };

function rejection(reason: ShareRejection | 'catalog_missing' | 'not_shared', sessionId?: string): ShareResult {
  return { ok: false, reason, sessionId, error: SHARE_ERRORS[reason] };
}

/**
 * Comparte las respuestas de `fromSessionId` con `sessionIds`. Si `from` ya
 * comparte, las otras se unen a su catálogo; si no, se crea uno. Con `dryRun`
 * sólo devuelve el plan (qué se junta, qué se repite) sin escribir nada: es la
 * única implementación del plan, la app no la copia.
 */
export function shareQuickResponses(input: {
  accountId: string;
  fromSessionId: string;
  sessionIds: string[];
  byUid: string;
  dryRun?: boolean;
}): Promise<ShareResult> {
  const { accountId, fromSessionId, byUid } = input;
  const ids = [fromSessionId, ...input.sessionIds.filter((id) => id !== fromSessionId)];
  return withAccountLock(accountId, async () => {
    let state: ShareState;
    try {
      state = await loadShareState(db(), accountId, ids);
    } catch (error) {
      if (error instanceof ShareConflict) return rejection(error.reason, error.sessionId);
      throw error;
    }
    if (!state.decision.ok) return rejection(state.decision.reason, state.decision.sessionId);
    let decision = state.decision;

    if (input.dryRun) {
      // La misma planJoin que la copia, sobre lo que hay hoy.
      const existing = decision.catalogId
        ? await withFingerprints(accountId, await readItems(itemsOf(accountId, decision.catalogId)))
        : [];
      const incoming = await Promise.all(
        decision.joining.map(async (sid) => ({
          sessionId: sid,
          items: await withFingerprints(accountId, await readItems(ownOf(accountId, sid))),
        })),
      );
      const plan = planJoin(existing, incoming);
      const involved = [...new Set([...ids, ...((state.catalogData?.sessionIds as string[]) ?? [])])];
      return {
        ok: true,
        dryRun: true,
        catalogId: decision.catalogId,
        joining: decision.joining,
        perSession: plan.perSession,
        finalTotal: plan.finalTotal,
        outdatedDevices: await countOutdatedDevices(accountId, involved),
      };
    }

    // Un catálogo con copias a medias (un reinicio) se termina antes de sumar a nadie.
    if (decision.catalogId) await completePending(accountId, decision.catalogId);

    const newId = accountRef(accountId).collection(CATALOGS_COLLECTION).doc().id;
    let catalogId: string;
    try {
      catalogId = await db().runTransaction(async (tx) => {
        const fresh = await loadShareState(tx, accountId, ids);
        if (!fresh.decision.ok) throw new ShareConflict(fresh.decision.reason, fresh.decision.sessionId);
        decision = fresh.decision;
        const ref = catalogRef(accountId, decision.catalogId ?? newId);
        const pending: PendingMap = { ...(fresh.catalogData?.pending ?? {}) };
        const baseRank = Object.values(pending).reduce((max, p) => Math.max(max, Number(p.rank) || 0), -1) + 1;
        decision.joining.forEach((sid, i) => {
          pending[sid] = { op: 'join', rank: baseRank + i };
        });
        const ts = now();
        if (decision.catalogId) {
          tx.update(ref, {
            sessionIds: admin.firestore.FieldValue.arrayUnion(...decision.joining),
            pending,
            updated_at: ts,
          });
        } else {
          tx.create(ref, { sessionIds: decision.joining, pending, created_at: ts, created_by: byUid, updated_at: ts });
        }
        for (const sid of decision.joining) {
          tx.update(sessionRef(accountId, sid), { quick_responses_catalog: ref.id });
        }
        return ref.id;
      });
    } catch (error) {
      if (error instanceof ShareConflict) return rejection(error.reason, error.sessionId);
      throw error;
    }

    console.log(`${LOG} ${decision.joining.join(', ')} → catálogo ${catalogId} (cuenta ${accountId}, por ${byUid}).`);
    const done = await settle(accountId, catalogId);
    return { ok: true, dryRun: false, catalogId, joining: decision.joining, pending: !done };
  });
}

// ---------------------------------------------------------------------------
// Dejar de compartir
// ---------------------------------------------------------------------------

/**
 * La línea sale del catálogo y se lleva una copia. El catálogo sigue para las
 * demás. Sólo si compartía de verdad (un catálogo de una sola línea es "sin
 * compartir" para la app).
 */
export function unshareQuickResponses(input: {
  accountId: string;
  sessionId: string;
  byUid: string;
}): Promise<ShareResult> {
  const { accountId, sessionId, byUid } = input;
  return withAccountLock(accountId, async () => {
    const session = await sessionRef(accountId, sessionId).get();
    if (!session.exists) return rejection('not_found', sessionId);
    if (session.data()?.deleting_at) return rejection('deleting', sessionId);
    const catalogId = catalogIdOf(session.data());
    if (!catalogId) return rejection('not_shared', sessionId);

    await completePending(accountId, catalogId);

    try {
      await db().runTransaction(async (tx) => {
        const [s, c] = await tx.getAll(sessionRef(accountId, sessionId), catalogRef(accountId, catalogId));
        if (!s.exists) throw new ShareConflict('not_found', sessionId);
        if (s.data()?.deleting_at) throw new ShareConflict('deleting', sessionId);
        if (catalogIdOf(s.data()) !== catalogId) throw new ShareConflict('already_shared', sessionId);
        if (!c.exists) throw new ShareConflict('catalog_missing', sessionId);
        const members: string[] = c.data()?.sessionIds ?? [];
        if (members.filter((id) => id !== sessionId).length === 0) throw new ShareConflict('too_few', sessionId);
        const pending: PendingMap = { ...(c.data()?.pending ?? {}) };
        pending[sessionId] = { op: 'leave', rank: 0 };
        tx.update(c.ref, {
          sessionIds: admin.firestore.FieldValue.arrayRemove(sessionId),
          pending,
          updated_at: now(),
        });
        tx.update(s.ref, { quick_responses_catalog: admin.firestore.FieldValue.delete() });
      });
    } catch (error) {
      if (error instanceof ShareConflict) {
        return rejection(error.reason === 'too_few' || error.reason === 'already_shared' ? 'not_shared' : error.reason, sessionId);
      }
      throw error;
    }

    console.log(`${LOG} ${sessionId} deja el catálogo ${catalogId} (cuenta ${accountId}, por ${byUid}).`);
    const done = await settle(accountId, catalogId);
    return { ok: true, dryRun: false, catalogId, joining: [], pending: !done };
  });
}

// ---------------------------------------------------------------------------
// Eliminar una línea (y el doc vacío del cambio de número)
// ---------------------------------------------------------------------------

/** Saca a una línea del catálogo, sin tocar a las demás. */
async function removeMember(accountId: string, catalogId: string, sessionId: string): Promise<void> {
  const cRef = catalogRef(accountId, catalogId);
  const sRef = sessionRef(accountId, sessionId);
  await db().runTransaction(async (tx) => {
    const [c, s] = await tx.getAll(cRef, sRef);
    if (c.exists) {
      const pending: PendingMap = { ...(c.data()?.pending ?? {}) };
      delete pending[sessionId];
      tx.update(cRef, {
        sessionIds: admin.firestore.FieldValue.arrayRemove(sessionId),
        pending,
        updated_at: now(),
      });
    }
    if (s.exists && catalogIdOf(s.data()) === catalogId) {
      tx.update(sRef, { quick_responses_catalog: admin.firestore.FieldValue.delete() });
    }
  });
}

/**
 * El owner pidió borrarlas también de las otras líneas: el catálogo se queda
 * sin líneas y se purga. Las que lo usaban vuelven a su colección propia, que
 * está vacía. Las que se estaban yendo terminan antes su copia: esa ya es suya.
 */
async function dissolveCatalog(accountId: string, catalogId: string): Promise<void> {
  await completePending(accountId, catalogId, ['leave']);
  const cRef = catalogRef(accountId, catalogId);
  const members = await db().runTransaction(async (tx) => {
    const c = await tx.get(cRef);
    if (!c.exists) return [] as string[];
    const ids: string[] = c.data()?.sessionIds ?? [];
    const snaps = ids.length > 0 ? await tx.getAll(...ids.map((id) => sessionRef(accountId, id))) : [];
    for (const s of snaps) {
      if (s.exists && catalogIdOf(s.data()) === catalogId) {
        tx.update(s.ref, { quick_responses_catalog: admin.firestore.FieldValue.delete() });
      }
    }
    tx.update(cRef, { sessionIds: [], pending: {}, updated_at: now() });
    return ids;
  });
  console.log(`${LOG} Catálogo ${catalogId} borrado de ${members.length} línea(s), a pedido del owner.`);
}

/**
 * Un catálogo sin líneas se purga: archivos, items y al final el doc. Nunca
 * `recursiveDelete` sobre el doc: borraría el padre aunque fallen los hijos.
 * Las reglas ya no dejan escribir items en un catálogo sin líneas.
 */
async function purgeIfEmpty(accountId: string, catalogId: string): Promise<void> {
  const ref = catalogRef(accountId, catalogId);
  const snap = await ref.get();
  if (!snap.exists || (snap.data()?.sessionIds ?? []).length > 0) return;
  // Quien se estaba yendo necesita los items para su copia.
  if (pendingInOrder(snap.data()?.pending, ['leave']).length > 0) await completePending(accountId, catalogId, ['leave']);

  const prefix = catalogStoragePrefix(ACCOUNTS_COLLECTION, accountId, catalogId);
  await bucket()
    .deleteFiles({ prefix, force: true })
    .catch((errors) => console.warn(`${LOG} ${catalogId}: Storage dejó errores:`, errors));
  await db().recursiveDelete(itemsOf(accountId, catalogId));
  const [[leftFiles], leftItems] = await Promise.all([
    bucket().getFiles({ prefix, maxResults: 1, autoPaginate: false }),
    itemsOf(accountId, catalogId).limit(1).get(),
  ]);
  if (leftFiles.length > 0 || !leftItems.empty) throw new Error(`${LOG} ${catalogId}: quedan restos; se reintenta en el barrido.`);
  await db().runTransaction(async (tx) => {
    const fresh = await tx.get(ref);
    if (fresh.exists && (fresh.data()?.sessionIds ?? []).length === 0) tx.delete(ref);
  });
  console.log(`${LOG} Catálogo ${catalogId} (cuenta ${accountId}) purgado.`);
}

/**
 * Antes de borrar el doc de una línea. `keep`: las demás líneas conservan el
 * catálogo (si era la última, se purga). `delete`: se borra para todas.
 * Se puede repetir: el job de eliminación lo reintenta si algo falla.
 */
export function detachSessionFromCatalog(
  accountId: string,
  sessionId: string,
  mode: 'keep' | 'delete',
): Promise<void> {
  return withAccountLock(accountId, async () => {
    // Por el puntero y por la lista: si un intento anterior ya quitó uno de
    // los dos, el otro sigue diciendo de qué catálogo era.
    const [found, session] = await Promise.all([
      accountRef(accountId).collection(CATALOGS_COLLECTION).where('sessionIds', 'array-contains', sessionId).get(),
      sessionRef(accountId, sessionId).get(),
    ]);
    const catalogIds = new Set(found.docs.map((d) => d.id));
    const pointer = catalogIdOf(session.data());
    if (pointer) catalogIds.add(pointer);

    for (const catalogId of catalogIds) {
      if (mode === 'delete') await dissolveCatalog(accountId, catalogId);
      else await removeMember(accountId, catalogId, sessionId);
      await purgeIfEmpty(accountId, catalogId);
    }
  });
}

// ---------------------------------------------------------------------------
// Retomar tras un reinicio
// ---------------------------------------------------------------------------

/**
 * Una línea que el catálogo lista pero que ya no apunta a él (o cuyo doc no
 * existe) rompe la invariante. No debería pasar nunca; si pasa, manda el
 * puntero, que es lo que la app usa.
 */
async function reconcileMembers(accountId: string, catalogId: string): Promise<void> {
  const cRef = catalogRef(accountId, catalogId);
  const snap = await cRef.get();
  const ids: string[] = snap.data()?.sessionIds ?? [];
  if (ids.length === 0) return;
  const sessions = await db().getAll(...ids.map((id) => sessionRef(accountId, id)));
  const stray = sessions.filter((s) => !s.exists || catalogIdOf(s.data()) !== catalogId).map((s) => s.id);
  if (stray.length === 0) return;
  console.error(`${LOG} Catálogo ${catalogId}: ${stray.join(', ')} no apunta(n) a él; se saca(n) de la lista.`);
  await cRef.update({ sessionIds: admin.firestore.FieldValue.arrayRemove(...stray), updated_at: now() });
}

/** Al arrancar y en cada barrido: termina copias a medias y purga catálogos sin líneas. */
export async function resumeQuickResponseCatalogs(): Promise<void> {
  for (const account of await db().collection(ACCOUNTS_COLLECTION).listDocuments()) {
    let catalogs: admin.firestore.QuerySnapshot;
    try {
      catalogs = await account.collection(CATALOGS_COLLECTION).get();
    } catch (error) {
      console.error(`${LOG} No se pudieron leer los catálogos de la cuenta ${account.id}:`, error);
      continue;
    }
    if (catalogs.empty) continue;
    await withAccountLock(account.id, async () => {
      for (const doc of catalogs.docs) {
        try {
          await reconcileMembers(account.id, doc.id);
          await completePending(account.id, doc.id);
          await purgeIfEmpty(account.id, doc.id);
        } catch (error) {
          console.error(`${LOG} No se pudo retomar el catálogo ${doc.id} (cuenta ${account.id}):`, error);
        }
      }
    });
  }
}
