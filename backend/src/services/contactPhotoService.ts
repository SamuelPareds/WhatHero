// ============================================
// Fotos de perfil de los contactos: Baileys, Storage y Firestore.
//
// Las reglas puras (cuándo revisar, qué significa cada error, el ritmo) viven
// en contactPhotos.ts. Aquí se juntan:
//
//   disparadores → actividad en el chat (noteChatActivity), un operador que lo
//                  abre (noteChatViewed, desde la presencia), el aviso de
//                  WhatsApp de que cambió o la quitó (notePhotoEvent) y, al
//                  conectar, los 50 chats más recientes (backfill).
//   una revisión → preview → misma huella: sólo se anota la fecha
//                         → otra huella: también el tamaño completo, se suben
//                           los dos y se anota el token nuevo
//                         → sin foto visible: se borra nuestra copia.
//
// Reglas que no se pueden romper:
//   - Sólo `update` sobre el doc del chat, nunca `set(merge)`: un chat borrado
//     mientras se revisaba no puede renacer.
//   - Sólo se pregunta por chats que existen, de una en una, espaciadas y con
//     tope diario: consultar en masa es lo que WhatsApp castiga.
//   - Si el contacto oculta o quita su foto, dejamos de mostrarla.
//
// Ver CLAUDE.md, "🖼️ Fotos de perfil de los contactos".
// ============================================
import admin from 'firebase-admin';
import { randomUUID } from 'crypto';
import type { SessionData } from '../types';
import { ACCOUNTS_COLLECTION } from '../config/env';
import { isSessionGone } from './sessionSupervisor';
import { saveWithToken } from '../utils/storageUrl';
import {
  ChatPhotoFields,
  classifyPhotoError,
  needsPhotoCheck,
  photoFieldsFromDoc,
  photoHash,
  PhotoJob,
  PhotoQueue,
  profilePhotoPaths,
  PHOTO_RETRY_BACKOFF_MS,
  PHOTO_THROTTLE_PAUSE_MS,
} from './contactPhotos';

const FIRESTORE_NOT_FOUND = 5;
/** Lo que espera una consulta a WhatsApp antes de rendirse. */
const LOOKUP_TIMEOUT_MS = 10_000;
/** Bajar la foto del CDN de WhatsApp. */
const DOWNLOAD_TIMEOUT_MS = 10_000;
const MAX_PHOTO_BYTES = 1024 * 1024;
/** El backfill espera a que pase el backlog del arranque. */
const BACKFILL_DELAY_MS = 60_000;
const BACKFILL_CHATS = 50;
/** Un chat que no existe no se vuelve a leer en este rato. */
const MISSING_CHAT_MEMO_MS = 60 * 60_000;
const MAX_CACHED_CHATS = 5_000;
const CACHE_CONTROL = 'private, max-age=31536000';

interface ChatPhotoState extends ChatPhotoFields {
  exists: boolean;
  loadedAtMs: number;
  /** Tras un fallo de red o de WhatsApp, no se reintenta antes de esto. */
  retryAfterMs?: number;
}

interface SessionPhotos {
  queue: PhotoQueue;
  /** Lo que sabemos de cada chat. Orden de inserción = el más viejo sale primero. */
  chats: Map<string, ChatPhotoState>;
  /**
   * Contador por chat que sube cuando el chat se borra o se mueve. Una revisión
   * que lo ve cambiar a mitad no escribe, y borra lo que alcanzó a subir.
   */
  generations: Map<string, number>;
  draining: boolean;
  backfillScheduled: boolean;
  capLoggedDay?: string;
}

let deps: { sessions: Map<string, SessionData> } | null = null;
const bySession = new Map<string, SessionPhotos>();

export function initContactPhotos(d: { sessions: Map<string, SessionData> }): void {
  deps = d;
}

function stateFor(accountId: string, sessionId: string): SessionPhotos {
  const key = `${accountId}/${sessionId}`;
  let sp = bySession.get(key);
  if (!sp) {
    sp = {
      queue: new PhotoQueue(),
      chats: new Map(),
      generations: new Map(),
      draining: false,
      backfillScheduled: false,
    };
    bySession.set(key, sp);
  }
  return sp;
}

/** El socket principal vivo de ese doc (la clave de sesión cambia al re-vincular). */
function livePrimary(accountId: string, sessionId: string): SessionData | null {
  if (!deps) return null;
  for (const session of deps.sessions.values()) {
    if (session.accountId === accountId && session.sessionId === sessionId && session.role === 'primary') {
      return session;
    }
  }
  return null;
}

/** Cloud API no deja ver la foto de los clientes: esas sesiones se quedan con la inicial. */
function isCloudApi(session: SessionData): boolean {
  return session.provider === 'cloud_api' || !!session.sock?.isCloudApi;
}

function canLookup(session: SessionData | null): session is SessionData {
  return !!session
    && !isCloudApi(session)
    && session.isReady
    && typeof session.sock?.profilePictureUrl === 'function';
}

function chatRef(accountId: string, sessionId: string, chatId: string) {
  return admin.firestore()
    .collection(ACCOUNTS_COLLECTION).doc(accountId)
    .collection('whatsapp_sessions').doc(sessionId)
    .collection('chats').doc(chatId);
}

function remember(sp: SessionPhotos, chatId: string, state: ChatPhotoState): void {
  sp.chats.delete(chatId);
  sp.chats.set(chatId, state);
  if (sp.chats.size > MAX_CACHED_CHATS) {
    const oldest = sp.chats.keys().next().value;
    if (oldest !== undefined) sp.chats.delete(oldest);
  }
}

function enqueue(accountId: string, sessionId: string, chatId: string, force: boolean): void {
  const sp = stateFor(accountId, sessionId);
  const known = sp.chats.get(chatId);
  // Atajo sin lectura: ya sabemos que no le toca.
  if (!force && known?.exists && !needsPhotoCheck({ checkedAtMs: known.checkedAtMs, hasPhoto: !!known.token }, Date.now())) {
    return;
  }
  sp.queue.enqueue(chatId, force);
  void drain(accountId, sessionId);
}

// ---------------------------------------------------------------------------
// Disparadores
// ---------------------------------------------------------------------------

/**
 * Se guardó un mensaje (entrante o saliente) en este chat. Síncrona y nunca
 * lanza: vive en el camino de cada mensaje.
 */
export function noteChatActivity(args: {
  accountId: string;
  sessionId: string;
  chatId: string;
  remoteJid?: string;
  session: SessionData;
}): void {
  try {
    const { accountId, sessionId, chatId, remoteJid, session } = args;
    if (session.role !== 'primary' || isCloudApi(session)) return;
    const sp = stateFor(accountId, sessionId);
    const known = sp.chats.get(chatId);
    if (known && !known.exists) {
      // Lo recordábamos como inexistente y el mensaje lo acaba de crear.
      sp.chats.delete(chatId);
    } else if (known && remoteJid) {
      known.remoteJid = remoteJid;
    }
    enqueue(accountId, sessionId, chatId, false);
  } catch (error) {
    console.warn('[FotoPerfil] No se pudo anotar la actividad:', error);
  }
}

/** Un operador abrió el chat (presencia del equipo): si es viejo, trae su foto. */
export function noteChatViewed(accountId: string, sessionId: string, chatId: string): void {
  try {
    const session = livePrimary(accountId, sessionId);
    if (!session || isCloudApi(session)) return;
    enqueue(accountId, sessionId, chatId, false);
  } catch (error) {
    console.warn('[FotoPerfil] No se pudo anotar el chat abierto:', error);
  }
}

/**
 * WhatsApp avisó que el contacto cambió su foto o la quitó. "Quitó" no
 * necesita preguntar nada: se borra nuestra copia.
 */
export async function notePhotoEvent(
  accountId: string,
  sessionId: string,
  chatId: string,
  kind: 'changed' | 'removed',
): Promise<void> {
  if (kind === 'changed') {
    enqueue(accountId, sessionId, chatId, true);
    return;
  }
  if (isSessionGone(accountId, sessionId)) return;
  const sp = stateFor(accountId, sessionId);
  const generation = sp.generations.get(chatId) ?? 0;
  const state = await loadState(accountId, sessionId, sp, chatId);
  if (!state?.exists || !state.token) return;
  if ((sp.generations.get(chatId) ?? 0) !== generation) return;
  await markNoPhoto(accountId, sessionId, sp, chatId, state);
  console.log(`[FotoPerfil] ${chatId} quitó su foto; se borró la copia.`);
}

/**
 * La sesión llegó a `open`: retoma lo que quedó en cola y, una vez por proceso,
 * revisa los chats más recientes para que la parte de arriba de la lista tenga
 * foto desde el primer momento. El resto llega con la actividad.
 */
export function scheduleContactPhotoBackfill(accountId: string, sessionId: string): void {
  const session = livePrimary(accountId, sessionId);
  if (!session || isCloudApi(session)) return;
  const sp = stateFor(accountId, sessionId);
  void drain(accountId, sessionId);
  if (sp.backfillScheduled) return;
  sp.backfillScheduled = true;
  setTimeout(() => {
    backfill(accountId, sessionId, sp).catch((error) => {
      sp.backfillScheduled = false;
      console.error('[FotoPerfil] Error revisando los chats recientes:', error);
    });
  }, BACKFILL_DELAY_MS);
}

/**
 * El chat se borra o se mueve (`/delete-chat`, consolidación de LID): olvidar lo
 * que sabíamos y hacer que una revisión en vuelo no escriba.
 */
export function forgetContactPhoto(accountId: string, sessionId: string, chatId: string): void {
  const sp = stateFor(accountId, sessionId);
  sp.generations.set(chatId, (sp.generations.get(chatId) ?? 0) + 1);
  sp.chats.delete(chatId);
  sp.queue.remove(chatId);
}

/** Borra los dos archivos de la foto de un chat. Sólo esos: nunca la carpeta del chat. */
export async function deleteContactPhotoFiles(accountId: string, sessionId: string, chatId: string): Promise<void> {
  const bucket = admin.storage().bucket();
  const paths = profilePhotoPaths(ACCOUNTS_COLLECTION, accountId, sessionId, chatId);
  await Promise.all([
    bucket.file(paths.thumb).delete({ ignoreNotFound: true }),
    bucket.file(paths.full).delete({ ignoreNotFound: true }),
  ]);
}

// ---------------------------------------------------------------------------
// La cola
// ---------------------------------------------------------------------------

async function drain(accountId: string, sessionId: string): Promise<void> {
  const sp = stateFor(accountId, sessionId);
  if (sp.draining) return;
  sp.draining = true;
  try {
    while (sp.queue.size > 0) {
      if (isSessionGone(accountId, sessionId)) {
        sp.queue.clear();
        return;
      }
      // Sesión caída: lo pendiente espera al próximo `open`.
      if (!canLookup(livePrimary(accountId, sessionId))) return;
      if (sp.queue.isPaused(Date.now())) {
        sp.queue.clear();
        return;
      }
      const job = sp.queue.take();
      if (!job) return;
      try {
        await runCheck(accountId, sessionId, sp, job);
      } catch (error) {
        console.error(`[FotoPerfil] Error revisando ${job.chatId}:`, error);
      }
    }
  } finally {
    sp.draining = false;
  }
}

async function loadState(
  accountId: string,
  sessionId: string,
  sp: SessionPhotos,
  chatId: string,
): Promise<ChatPhotoState> {
  const now = Date.now();
  const cached = sp.chats.get(chatId);
  if (cached && (cached.exists || now - cached.loadedAtMs < MISSING_CHAT_MEMO_MS)) return cached;
  const snap = await chatRef(accountId, sessionId, chatId).get();
  const state: ChatPhotoState = snap.exists
    ? { exists: true, loadedAtMs: now, ...photoFieldsFromDoc(snap.data()) }
    : { exists: false, loadedAtMs: now };
  remember(sp, chatId, state);
  return state;
}

async function backfill(accountId: string, sessionId: string, sp: SessionPhotos): Promise<void> {
  if (isSessionGone(accountId, sessionId)) return;
  if (!canLookup(livePrimary(accountId, sessionId))) {
    // Se cayó antes de empezar: lo intenta el próximo `open`.
    sp.backfillScheduled = false;
    return;
  }
  const snap = await admin.firestore()
    .collection(ACCOUNTS_COLLECTION).doc(accountId)
    .collection('whatsapp_sessions').doc(sessionId)
    .collection('chats')
    .orderBy('lastMessageTimestamp', 'desc')
    .limit(BACKFILL_CHATS)
    .get();
  const now = Date.now();
  let queued = 0;
  for (const doc of snap.docs) {
    const state: ChatPhotoState = { exists: true, loadedAtMs: now, ...photoFieldsFromDoc(doc.data()) };
    // Lo leído llena el cache: estos chats no se vuelven a leer en este proceso.
    remember(sp, doc.id, state);
    if (needsPhotoCheck({ checkedAtMs: state.checkedAtMs, hasPhoto: !!state.token }, now)) {
      if (sp.queue.enqueue(doc.id)) queued++;
    }
  }
  console.log(`[FotoPerfil] ${sessionId}: ${queued} de los ${snap.size} chats más recientes por revisar.`);
  void drain(accountId, sessionId);
}

// ---------------------------------------------------------------------------
// Una revisión
// ---------------------------------------------------------------------------

const sleep = (ms: number) => new Promise((resolve) => setTimeout(resolve, ms));

/** Espera el ritmo y consulta. null si la sesión se cayó mientras tanto. */
async function lookup(
  accountId: string,
  sessionId: string,
  sp: SessionPhotos,
  jid: string,
  type: 'preview' | 'image',
): Promise<{ url: string | undefined } | null> {
  await sleep(sp.queue.msUntilNextLookup(Date.now()));
  const session = livePrimary(accountId, sessionId);
  if (!canLookup(session) || isSessionGone(accountId, sessionId)) return null;
  sp.queue.noteLookup(Date.now(), { newCheck: type === 'preview' });
  const url = await session.sock.profilePictureUrl(jid, type, LOOKUP_TIMEOUT_MS);
  return { url: typeof url === 'string' && url ? url : undefined };
}

async function downloadPhoto(url: string): Promise<Buffer> {
  const res = await fetch(url, { signal: AbortSignal.timeout(DOWNLOAD_TIMEOUT_MS) });
  if (!res.ok) throw new Error(`HTTP ${res.status} al bajar la foto`);
  const type = res.headers.get('content-type') ?? '';
  if (!type.startsWith('image/')) throw new Error(`La foto llegó como "${type}"`);
  const declared = Number(res.headers.get('content-length'));
  if (declared > MAX_PHOTO_BYTES) throw new Error(`Foto demasiado grande (${declared} B)`);
  const bytes = Buffer.from(await res.arrayBuffer());
  if (bytes.length === 0 || bytes.length > MAX_PHOTO_BYTES) throw new Error(`Foto de ${bytes.length} B`);
  return bytes;
}

async function runCheck(accountId: string, sessionId: string, sp: SessionPhotos, job: PhotoJob): Promise<void> {
  const { chatId } = job;
  const generation = sp.generations.get(chatId) ?? 0;
  const moved = () => (sp.generations.get(chatId) ?? 0) !== generation;

  const state = await loadState(accountId, sessionId, sp, chatId);
  if (!state.exists) return;
  const now = Date.now();
  if (state.retryAfterMs && now < state.retryAfterMs) return;
  if (!needsPhotoCheck({ checkedAtMs: state.checkedAtMs, hasPhoto: !!state.token }, now, { force: job.force })) return;
  if (!sp.queue.hasDailyBudget(now)) {
    const day = new Date(now).toISOString().slice(0, 10);
    if (sp.capLoggedDay !== day) {
      sp.capLoggedDay = day;
      console.warn(`[FotoPerfil] ${sessionId}: se llegó al tope diario de revisiones; lo demás espera a mañana.`);
    }
    return;
  }

  const jid = state.remoteJid || `${chatId}@s.whatsapp.net`;
  try {
    const preview = await lookup(accountId, sessionId, sp, jid, 'preview');
    if (!preview) return;
    if (!preview.url) {
      if (!moved()) await markNoPhoto(accountId, sessionId, sp, chatId, state);
      return;
    }
    const thumbBytes = await downloadPhoto(preview.url);
    const hash = photoHash(thumbBytes);

    if (hash === state.hash && state.token) {
      if (moved()) return;
      await chatRef(accountId, sessionId, chatId).update({
        'profilePhoto.checkedAt': admin.firestore.Timestamp.now(),
      });
      state.checkedAtMs = Date.now();
      state.retryAfterMs = undefined;
      console.log(`[FotoPerfil] ${chatId}: sin cambios.`);
      return;
    }

    const full = await lookup(accountId, sessionId, sp, jid, 'image');
    if (!full) return;
    // Sin tamaño completo (raro): la info del contacto muestra el preview.
    const fullBytes = full.url ? await downloadPhoto(full.url) : thumbBytes;

    if (moved() || isSessionGone(accountId, sessionId)) return;
    await savePhoto(accountId, sessionId, sp, chatId, state, { thumbBytes, fullBytes, hash, moved });
  } catch (error) {
    const kind = classifyPhotoError(error);
    if (kind === 'none') {
      if (!moved()) await markNoPhoto(accountId, sessionId, sp, chatId, state);
    } else if (kind === 'throttled') {
      sp.queue.pause(Date.now(), PHOTO_THROTTLE_PAUSE_MS);
      sp.queue.clear();
      console.error(`[FotoPerfil] ⚠️ WhatsApp pidió bajar el ritmo en ${sessionId}: se pausan las fotos 60 min.`);
    } else {
      state.retryAfterMs = Date.now() + PHOTO_RETRY_BACKOFF_MS;
      console.warn(`[FotoPerfil] No se pudo revisar ${chatId}; se reintenta en 30 min:`, (error as Error)?.message ?? error);
    }
  }
}

async function savePhoto(
  accountId: string,
  sessionId: string,
  sp: SessionPhotos,
  chatId: string,
  state: ChatPhotoState,
  photo: { thumbBytes: Buffer; fullBytes: Buffer; hash: string; moved: () => boolean },
): Promise<void> {
  const bucket = admin.storage().bucket();
  const paths = profilePhotoPaths(ACCOUNTS_COLLECTION, accountId, sessionId, chatId);
  // El mismo token en los dos archivos: la app arma ambas URLs con él. Subir
  // reemplaza el token viejo, así que la URL cambia y ningún caché sirve la anterior.
  const token = randomUUID();
  const opts = { contentType: 'image/jpeg', token, cacheControl: CACHE_CONTROL };
  await Promise.all([
    saveWithToken(bucket, paths.thumb, photo.thumbBytes, opts),
    saveWithToken(bucket, paths.full, photo.fullBytes, opts),
  ]);

  try {
    await chatRef(accountId, sessionId, chatId).update({
      profilePhoto: { token, hash: photo.hash, checkedAt: admin.firestore.Timestamp.now() },
    });
  } catch (error: any) {
    if (error?.code === FIRESTORE_NOT_FOUND) {
      // El chat se borró mientras subíamos.
      state.exists = false;
      state.loadedAtMs = Date.now();
      await deleteContactPhotoFiles(accountId, sessionId, chatId).catch(() => { /* best-effort */ });
      return;
    }
    // El token del doc ya no sirve (lo reemplazamos al subir): la app muestra la
    // inicial hasta el reintento.
    state.token = undefined;
    state.checkedAtMs = undefined;
    throw error;
  }

  if (photo.moved()) {
    // `/delete-chat` empezó mientras escribíamos: lo nuestro no se queda.
    await deleteContactPhotoFiles(accountId, sessionId, chatId).catch(() => { /* best-effort */ });
    return;
  }
  const hadPhoto = !!state.token;
  state.token = token;
  state.hash = photo.hash;
  state.checkedAtMs = Date.now();
  state.retryAfterMs = undefined;
  console.log(`[FotoPerfil] ${chatId}: foto ${hadPhoto ? 'actualizada' : 'guardada'}.`);
}

/** No hay foto visible para nosotros: se anota y, si teníamos copia, se borra. */
async function markNoPhoto(
  accountId: string,
  sessionId: string,
  sp: SessionPhotos,
  chatId: string,
  state: ChatPhotoState,
): Promise<void> {
  try {
    await chatRef(accountId, sessionId, chatId).update({
      profilePhoto: { checkedAt: admin.firestore.Timestamp.now() },
    });
  } catch (error: any) {
    if (error?.code !== FIRESTORE_NOT_FOUND) throw error;
    state.exists = false;
    state.loadedAtMs = Date.now();
    return;
  }
  const hadPhoto = !!state.token;
  state.token = undefined;
  state.hash = undefined;
  state.checkedAtMs = Date.now();
  state.retryAfterMs = undefined;
  remember(sp, chatId, state);
  if (hadPhoto) {
    await deleteContactPhotoFiles(accountId, sessionId, chatId).catch((error) => {
      console.warn(`[FotoPerfil] No se pudieron borrar los archivos de ${chatId}:`, error);
    });
  }
}
