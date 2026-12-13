// ============================================
// Agenda del teléfono (sesiones QR): disco, Firestore y Baileys.
//
// Las reglas puras viven en contactBook.ts. Aquí se juntan:
//
//   disco     → `auth_info/{sessionKey}/contacts.json`, junto a las llaves.
//               La agenda es estado del dispositivo vinculado: sobrevive a los
//               redeploys y muere con la vinculación. Antes vivía sólo en RAM y
//               cada reinicio la borraba: los chats nuevos nacían sin nombre.
//   snapshot  → una vez por vinculación le pedimos a WhatsApp la agenda entera
//               (la colección `critical_unblock_low` del app state). Sin esto,
//               las sesiones vinculadas antes de guardar en disco nunca la
//               tendrían completa.
//   Firestore → `contactName` del chat. Pocos cambios: `update` directo a su
//               chat. Muchos (snapshot): un barrido de los chats.
//
// Reglas que no se pueden romper:
//   - Sólo `update` sobre el doc del chat, nunca `set(merge)`: un chat borrado
//     mientras se aplicaba un nombre no puede renacer.
//   - El guardado en disco nunca crea la carpeta: una sesión retirada o
//     eliminada no puede resucitar su `auth_info`.
//   - Sólo el socket principal de una sesión QR. La línea anterior y Cloud API
//     no tienen agenda.
//
// Ver CLAUDE.md, "📇 Nombres de agenda".
// ============================================
import admin from 'firebase-admin';
import { promises as fsp, readFileSync } from 'fs';
import type { SessionData } from '../types';
import { ACCOUNTS_COLLECTION } from '../config/env';
import { getLIDMapping } from '../utils/phone';
import { isSessionGone, wasForgotten } from './sessionSupervisor';
import {
  AGENDA_BULK_THRESHOLD,
  AgendaEntry,
  AgendaFile,
  applyAgendaEntries,
  chatIdsForEntry,
  lidOfRemoteJid,
  lookupAgendaName,
  parseAgendaContact,
  parseAgendaFile,
  serializeAgenda,
} from './contactBook';

const AGENDA_FILE = 'contacts.json';
const SAVE_DELAY_MS = 2_000;
const RECONCILE_DELAY_MS = 3_000;
/** El snapshot espera a que pase el backlog del arranque, como las fotos. */
const SNAPSHOT_DELAY_MS = 60_000;
/** La colección del app state donde WhatsApp guarda los `contactAction`. */
export const AGENDA_APP_STATE_COLLECTION = 'critical_unblock_low';
const RECONCILE_PAGE_SIZE = 200;
const WRITE_CONCURRENCY = 20;
const FIRESTORE_NOT_FOUND = 5;

let deps: { sessions: Map<string, SessionData> } | null = null;

export function initContactBook(d: { sessions: Map<string, SessionData> }): void {
  deps = d;
}

function agendaPath(sessionKey: string): string {
  return `auth_info/${sessionKey}/${AGENDA_FILE}`;
}

function chatsCollection(accountId: string, sessionId: string) {
  return admin
    .firestore()
    .collection(ACCOUNTS_COLLECTION)
    .doc(accountId)
    .collection('whatsapp_sessions')
    .doc(sessionId)
    .collection('chats');
}

function hasAgenda(session: SessionData | undefined): session is SessionData {
  return !!session
    && session.role === 'primary'
    && session.provider !== 'cloud_api'
    && !session.sock?.isCloudApi;
}

// ---------------------------------------------------------------------------
// Disco
// ---------------------------------------------------------------------------

/** La agenda guardada de esa vinculación (vacía si no hay archivo o está corrupto). */
export function loadAgenda(sessionKey: string): AgendaFile {
  let raw: string | null = null;
  try {
    raw = readFileSync(agendaPath(sessionKey), 'utf-8');
  } catch (error: any) {
    if (error?.code !== 'ENOENT') console.warn(`[Agenda] No se pudo leer ${agendaPath(sessionKey)}:`, error);
  }
  const agenda = parseAgendaFile(raw);
  if (agenda.names.size) {
    console.log(`[Agenda] ${sessionKey}: ${agenda.names.size} nombres cargados de disco.`);
  }
  return agenda;
}

const saveTimers = new Map<string, NodeJS.Timeout>();

function saveAgendaSoon(sessionKey: string): void {
  if (saveTimers.has(sessionKey)) return;
  saveTimers.set(
    sessionKey,
    setTimeout(() => {
      saveTimers.delete(sessionKey);
      void writeAgenda(sessionKey);
    }, SAVE_DELAY_MS),
  );
}

async function writeAgenda(sessionKey: string): Promise<void> {
  const session = deps?.sessions.get(sessionKey);
  if (!hasAgenda(session) || wasForgotten(sessionKey)) return;
  const file = agendaPath(sessionKey);
  const tmp = `${file}.tmp`;
  try {
    // writeFile no crea carpetas: si la sesión se retiró, falla con ENOENT.
    await fsp.writeFile(tmp, serializeAgenda(session.contactNames, session.agendaSnapshotAt));
    await fsp.rename(tmp, file);
  } catch (error: any) {
    if (error?.code === 'ENOENT') return;
    console.error(`[Agenda] No se pudo guardar ${file}:`, error);
  }
}

// ---------------------------------------------------------------------------
// Entrada: contacts.upsert / contacts.update
// ---------------------------------------------------------------------------

/** El teléfono de un LID según el store de Baileys (disco, sin red). */
async function pnFromBaileys(lid: string, sock: any): Promise<string | undefined> {
  try {
    const pnJid = await sock?.signalRepository?.lidMapping?.getPNForLID?.(`${lid}@lid`);
    return typeof pnJid === 'string' ? pnJid.split('@')[0].split(':')[0] || undefined : undefined;
  } catch {
    return undefined;
  }
}

// Un ingreso por sesión a la vez: resolver LIDs es async, y un renombre rápido
// (A→B→C) no puede terminar aplicado como B.
const ingestChains = new Map<string, Promise<void>>();

/**
 * Lo que WhatsApp dijo de la agenda (`contacts.upsert` o `contacts.update`). Sólo
 * cuentan las entradas con nombre de agenda; el resto (perfil, foto) se ignora.
 */
export function ingestAgendaContacts(sessionKey: string, contacts: any[]): void {
  if (!Array.isArray(contacts) || !contacts.some((c) => c?.name)) return;
  const previous = ingestChains.get(sessionKey) ?? Promise.resolve();
  const next = previous
    .then(() => ingest(sessionKey, contacts))
    .catch((error) => console.error(`[Agenda] Error aplicando contactos de ${sessionKey}:`, error));
  ingestChains.set(sessionKey, next);
  void next.finally(() => {
    if (ingestChains.get(sessionKey) === next) ingestChains.delete(sessionKey);
  });
}

async function ingest(sessionKey: string, contacts: any[]): Promise<void> {
  const session = deps?.sessions.get(sessionKey);
  if (!hasAgenda(session)) return;

  const entries: AgendaEntry[] = [];
  for (const contact of contacts) {
    const entry = parseAgendaContact(contact, getLIDMapping);
    if (entry) entries.push(entry);
  }
  for (const entry of entries) {
    if (!entry.pn && entry.lid) entry.pn = await pnFromBaileys(entry.lid, session.sock);
  }

  const changed = applyAgendaEntries(session.contactNames, entries);
  if (!changed.length) return;
  saveAgendaSoon(sessionKey);

  // Sin doc todavía (vinculando): cada chat tomará su nombre al nacer.
  if (!session.sessionId) return;
  if (changed.length > AGENDA_BULK_THRESHOLD) {
    console.log(`[Agenda] ${session.sessionId}: ${changed.length} contactos nuevos o cambiados; se revisan los chats.`);
    scheduleAgendaReconcile(sessionKey);
    return;
  }
  await applyToChats(session.accountId, session.sessionId, changed);
}

// ---------------------------------------------------------------------------
// Salida: contactName de los chats
// ---------------------------------------------------------------------------

/** `update` del nombre; un chat que no existe no es un error (aún no le han escrito). */
async function updateChatName(ref: FirebaseFirestore.DocumentReference, name: string): Promise<boolean> {
  try {
    await ref.update({ contactName: name });
    return true;
  } catch (error: any) {
    if (error?.code === FIRESTORE_NOT_FOUND) return false;
    throw error;
  }
}

async function runLimited<T>(items: T[], work: (item: T) => Promise<void>): Promise<void> {
  for (let i = 0; i < items.length; i += WRITE_CONCURRENCY) {
    const results = await Promise.allSettled(items.slice(i, i + WRITE_CONCURRENCY).map(work));
    for (const r of results) {
      if (r.status === 'rejected') console.error('[Agenda] No se pudo escribir un nombre:', r.reason);
    }
  }
}

/** Pocos cambios: directo a los chats de cada contacto, sin barrer la colección. */
async function applyToChats(accountId: string, sessionId: string, entries: AgendaEntry[]): Promise<void> {
  if (isSessionGone(accountId, sessionId)) return;
  const chats = chatsCollection(accountId, sessionId);
  const writes: Array<{ ref: FirebaseFirestore.DocumentReference; name: string }> = [];
  for (const entry of entries) {
    for (const id of chatIdsForEntry(entry)) writes.push({ ref: chats.doc(id), name: entry.name });
    // Un LID sin teléfono conocido: su chat vive bajo el teléfono con ese
    // `remoteJid` (resolveChatIdForJid). Una lectura, como al guardar mensajes.
    if (!entry.pn && entry.lid) {
      const snap = await chats.where('remoteJid', '==', `${entry.lid}@lid`).limit(1).get();
      for (const doc of snap.docs) writes.push({ ref: doc.ref, name: entry.name });
    }
  }
  await runLimited(writes, async ({ ref, name }) => {
    if (await updateChatName(ref, name)) console.log(`[Agenda] ${sessionId}: chat ${ref.id} → "${name}"`);
  });
}

export function scheduleAgendaReconcile(sessionKey: string): void {
  const session = deps?.sessions.get(sessionKey);
  if (!session) return;
  if (session.reconcileTimer) clearTimeout(session.reconcileTimer);
  session.reconcileTimer = setTimeout(() => {
    reconcileAgenda(sessionKey).catch((error) => console.error('[Agenda] Error revisando los chats:', error));
  }, RECONCILE_DELAY_MS);
}

/**
 * Muchos cambios: recorre los chats y escribe el nombre donde falta o cambió.
 * Lee cada chat una vez (sólo `contactName` y `remoteJid`); escribe sólo lo distinto.
 */
export async function reconcileAgenda(sessionKey: string): Promise<void> {
  const session = deps?.sessions.get(sessionKey);
  if (!hasAgenda(session) || !session.sessionId || !session.contactNames.size) return;
  const { accountId, sessionId } = session;
  const book = session.contactNames;
  const chats = chatsCollection(accountId, sessionId);

  let scanned = 0;
  let updated = 0;
  let last: FirebaseFirestore.QueryDocumentSnapshot | null = null;
  while (true) {
    if (isSessionGone(accountId, sessionId)) return;
    let query = chats
      .orderBy(admin.firestore.FieldPath.documentId())
      .select('contactName', 'remoteJid')
      .limit(RECONCILE_PAGE_SIZE);
    if (last) query = query.startAfter(last);
    const snap = await query.get();
    if (snap.empty) break;

    const pending: Array<{ ref: FirebaseFirestore.DocumentReference; name: string }> = [];
    for (const doc of snap.docs) {
      scanned++;
      const name = lookupAgendaName(book, doc.id, [lidOfRemoteJid(doc.get('remoteJid'))]);
      if (name && doc.get('contactName') !== name) pending.push({ ref: doc.ref, name });
    }
    await runLimited(pending, async ({ ref, name }) => {
      if (await updateChatName(ref, name)) updated++;
    });

    if (snap.size < RECONCILE_PAGE_SIZE) break;
    last = snap.docs[snap.docs.length - 1];
  }
  console.log(`[Agenda] ${sessionId}: ${scanned} chats revisados, ${updated} nombres actualizados.`);
}

// ---------------------------------------------------------------------------
// Snapshot: la agenda completa, una vez por vinculación
// ---------------------------------------------------------------------------

const snapshotScheduled = new Set<string>();
// Un intento por proceso: si WhatsApp no la da, se reintenta en el próximo
// arranque, no en un bucle.
const snapshotTried = new Set<string>();

/** Se llama en cada `open` del socket principal. Sólo actúa si la agenda nunca se capturó. */
export function scheduleAgendaSnapshot(sessionKey: string, generation: number): void {
  const session = deps?.sessions.get(sessionKey);
  if (!hasAgenda(session) || session.agendaSnapshotAt) return;
  if (snapshotScheduled.has(sessionKey) || snapshotTried.has(sessionKey)) return;
  snapshotScheduled.add(sessionKey);
  setTimeout(() => {
    snapshotScheduled.delete(sessionKey);
    void runAgendaSnapshot(sessionKey, generation);
  }, SNAPSHOT_DELAY_MS);
}

async function runAgendaSnapshot(sessionKey: string, generation: number): Promise<void> {
  const session = deps?.sessions.get(sessionKey);
  // Otro socket tomó su lugar: su propio `open` lo vuelve a programar.
  if (!hasAgenda(session) || session.generation !== generation || !session.isReady) return;
  if (session.agendaSnapshotAt || snapshotTried.has(sessionKey) || wasForgotten(sessionKey)) return;
  snapshotTried.add(sessionKey);

  const before = session.contactNames.size;
  const result = await captureFullAgenda(session.sock);
  if (result === 'ok') {
    session.agendaSnapshotAt = Date.now();
    saveAgendaSoon(sessionKey);
    console.log(`[Agenda] ${session.sessionId ?? sessionKey}: agenda completa recibida de WhatsApp (antes ${before} nombres en memoria).`);
    // Un barrido siempre, aunque la agenda ya estuviera en memoria: al
    // re-vincular, la agenda inicial llega antes de conocer el doc de la sesión
    // y no se proyectó. Primero se termina de aplicar lo que trajo el snapshot.
    await ingestChains.get(sessionKey);
    scheduleAgendaReconcile(sessionKey);
  } else {
    console.warn(`⚠️ [Agenda] ${session.sessionId ?? sessionKey}: no se pudo traer la agenda de WhatsApp; se reintenta en el próximo arranque.`);
  }
}

/**
 * Pide a WhatsApp la agenda entera: borra la versión local de la colección de
 * contactos y la re-sincroniza, lo que trae un snapshot y emite un
 * `contacts.upsert` con todos. Es lo mismo que Baileys hace solo ante un error
 * de LTHash.
 *
 * Si después la versión sigue vacía (el snapshot falló, p. ej. falta la llave),
 * restaura la anterior: los cambios sueltos de la agenda tienen que seguir llegando.
 */
export async function captureFullAgenda(sock: any): Promise<'ok' | 'failed'> {
  const keys = sock?.authState?.keys;
  if (!keys || typeof sock?.resyncAppState !== 'function') return 'failed';
  const col = AGENDA_APP_STATE_COLLECTION;

  let backup: unknown = null;
  try {
    backup = (await keys.get('app-state-sync-version', [col]))?.[col] ?? null;
    await keys.set({ 'app-state-sync-version': { [col]: null } });
    await sock.resyncAppState([col], true);
  } catch (error) {
    console.warn('[Agenda] Falló la re-sincronización de la agenda:', error);
  }

  try {
    const after = (await keys.get('app-state-sync-version', [col]))?.[col];
    if (after) return 'ok';
    if (backup) await keys.set({ 'app-state-sync-version': { [col]: backup } });
  } catch (error) {
    console.error('[Agenda] No se pudo verificar o restaurar la versión de la agenda:', error);
  }
  return 'failed';
}
