import 'dotenv/config';
import express from 'express';
import cors from 'cors';
import { createServer } from 'http';
import { Server } from 'socket.io';
import makeWASocket, {
  DisconnectReason,
  useMultiFileAuthState,
  proto,
  generateMessageIDV2,
  type ConnectionState
} from '@whiskeysockets/baileys';
import { pino } from 'pino';
import admin from 'firebase-admin';
import { rmSync, existsSync, readdirSync, writeFileSync, readFileSync, mkdirSync } from 'fs';
import { randomUUID } from 'crypto';
import cron from 'node-cron';
import { SessionData, SessionRole, SenderInfo } from './src/types';
import { extractPhoneNumber, storeLIDMapping, resolveLIDViaSock, isConversationalJid, waNumberCandidates } from './src/utils/phone';
import { unwrapMessageContent } from './src/utils/message';
import { initializeSession, saveMessageToFirestore, resolveChatIdForJid, getAIConfig, consolidateLIDChat, incrementUnrespondedCount, resetUnrespondedCount, writeMediaIndexEntry, isIndexableMedia, writeMessageIndexEntry } from './src/services/firestoreService';
import { isWithinActiveHours, generateAIResponse, normalizeHistory, processMessageBuffer, emitAiState, getSessionTimezone, AiError, cancelAiCycle, isAiSentMessage, hasAiState, aiStateSnapshot, isAiCycleLive, startAiStateHeartbeat } from './src/services/aiService';
import { AiBuffers } from './src/services/aiBuffer';
import { BaileysReceipts, parseBaileysReceipt, lookupOutgoingChat, logBadAck } from './src/services/baileysReceipts';
import { applyDeliveryStatuses } from './src/services/deliveryStatusService';
import { recordUnseenCustomerEdit } from './src/services/customerEditService';
import { sendDedupe, sendDedupeKey, validTempId } from './src/services/sendDedupe';
import { trackUnreadMessage, markChatAsReadIfEnabled, forgetChatUnread } from './src/services/readReceiptService';
import {
  initSessionSupervisor,
  startSupervisorLoops,
  sweepFirestoreGhosts,
  armConnectDeadline,
  noteSignOfLife,
  armCatchUpWatch,
  noteCatchUpDone,
  clearSessionTimers,
  scheduleReconnect,
  retireSession,
  retireDuplicateSessions,
  teardownSocket,
  logoutAndForget,
  syncSessionStatus,
  writeSessionStatus,
  projectStatus,
  wasForgotten,
  forgetKey,
  isSessionGone,
} from './src/services/sessionSupervisor';
import {
  initSessionDeletion,
  requestSessionDeletion,
  loadTombstones,
  resumeSessionDeletions,
} from './src/services/sessionDeletion';
import {
  shareQuickResponses,
  unshareQuickResponses,
  detachSessionFromCatalog,
  resumeQuickResponseCatalogs,
} from './src/services/quickResponseCatalogService';
import {
  type LinkIntent,
  type RejectReason,
  type TargetDecision,
  decideSessionTarget,
  gatherTargetFacts,
  applyNumberChange,
  NumberChangeError,
  lastNumberChangeMs,
} from './src/services/sessionTarget';

// Mapeo de códigos de AiError → HTTP para el endpoint manual (copiloto). El
// frontend usa el `code` para mostrar un mensaje claro con acción "Reintentar".
const AI_ERROR_HTTP: Record<string, number> = {
  timeout: 504,
  rate_limit: 429,
  auth: 502,
  provider_down: 502,
  provider_error: 502,
  safety_block: 422,
  empty_response: 502,
  empty_history: 422,
  truncated: 502,
};
import { extractMediaInfo, classifyIncomingMedia } from './src/services/mediaService';
import { ReminderService } from './src/services/reminderService';
import { FollowupService } from './src/services/followupService';
import {
  initFollowupCampaigns,
  tickFollowupCampaigns,
  closeOnActivity,
  repointProposal,
  deleteProposalForChat,
  planCampaign,
  createCampaign,
  cancelCampaign,
  decideProposal,
  approveAll,
  setOutboxPaused,
  pauseOutboxForNumberChange,
  findPrimarySession,
  CampaignError,
  DecideAction,
} from './src/services/followupCampaignService';
import { sendHumanAttentionNotification } from './src/services/notificationService';
import { ACCOUNTS_COLLECTION, IS_PRODUCTION } from './src/config/env';
import { resolveWaVersion } from './src/config/waVersion';
import { verifyHttpAuth, verifySocketAuth, invalidateMembershipCache } from './src/middleware/auth';
import { generateTempPassword } from './src/utils/password';
import { probeVideo } from './src/utils/videoProbe';
import { resolveHumanSender, BOT_SENDER, invalidateHumanNameCache } from './src/services/senderResolver';
import { initPresence, registerPresenceHandlers, revalidatePresenceAccess, isComposingIn } from './src/services/presenceService';
import { forgetContactPhoto, initContactPhotos, noteChatViewed, notePhotoEvent, scheduleContactPhotoBackfill } from './src/services/contactPhotoService';
import { isPhotoEventJid } from './src/services/contactPhotos';
import { initContactBook, ingestAgendaContacts, loadAgenda, scheduleAgendaSnapshot } from './src/services/contactBookService';
import { lookupAgendaName } from './src/services/contactBook';
import { canAccessSession, invalidateMemberAccess } from './src/services/memberAccess';
import { parseInternalMessageInput, parseInternalDeleteInput, listTeammates, createInternalMessage, deleteInternalMessage } from './src/services/internalMessages';
import {
  initCloudApiService,
  getMetaWebhookVerifyToken,
  connectCloudApiSession,
  loadCloudApiSessionsOnBoot,
  listMetaTemplates,
  createMetaTemplate,
  deleteMetaTemplate,
  sendMetaTemplate,
  handleMetaWebhookPayload,
  CloudApiError,
} from './src/services/cloudApiService';
import { validateTemplateDraft, describeTemplateApiError } from './src/services/metaTemplates';
import { authenticateApiRequest, listApiKeys, createApiKey, revokeApiKey, ApiKeyAdminError } from './src/services/apiKeys';
import { sendTemplateViaApi, applyApiSendStatus } from './src/services/apiSends';
import { PublicApiError } from './src/services/publicApiErrors';

// Ensure auth_info directory exists
const authInfoDir = 'auth_info';
if (!existsSync(authInfoDir)) {
  mkdirSync(authInfoDir, { recursive: true });
  console.log(`Created ${authInfoDir} directory`);
}

// Initialize Firebase Admin from environment variable or file
let firebaseCredential: admin.ServiceAccount;

if (process.env.FIREBASE_CONFIG) {
  try {
    firebaseCredential = JSON.parse(process.env.FIREBASE_CONFIG);
    console.log('Firebase initialized from FIREBASE_CONFIG environment variable');
  } catch (error) {
    console.error('Failed to parse FIREBASE_CONFIG environment variable:', error);
    process.exit(1);
  }
} else if (existsSync('./serviceAccountKey.json')) {
  try {
    firebaseCredential = JSON.parse(readFileSync('./serviceAccountKey.json', 'utf-8'));
    console.log('Firebase initialized from serviceAccountKey.json file');
  } catch (error) {
    console.error('Failed to read serviceAccountKey.json:', error);
    process.exit(1);
  }
} else {
  console.error('Firebase configuration not found. Set FIREBASE_CONFIG environment variable or provide serviceAccountKey.json');
  process.exit(1);
}

// Bucket de Firebase Storage. Hardcoded por proyecto único; sobreescribible
// vía env si en algún momento desplegamos a otro proyecto Firebase.
const storageBucket = process.env.FIREBASE_STORAGE_BUCKET || 'whathero-73605.firebasestorage.app';

admin.initializeApp({
  credential: admin.credential.cert(firebaseCredential),
  storageBucket,
});

const app = express();

// Enable CORS for Express (web requests)
app.use(cors({
  origin: "*",
  methods: ["GET", "POST", "PUT", "PATCH", "DELETE", "OPTIONS"],
  credentials: true
}));

const httpServer = createServer(app);
const io = new Server(httpServer, {
  cors: {
    origin: "*",
    methods: ["GET", "POST"]
  }
});

const db = admin.firestore();

// Baileys loguea el history sync a nivel info, y un solo `histNotification`
// puede arrastrar ~50 KB de base64 (el payload del bootstrap inicial y los
// handles de media cifrada). En Railway eso ahoga todo lo demás.
//
// Los quitamos por path en vez de subir el nivel a 'warn': la línea sobrevive
// con lo que sirve (syncType, progress, chunkOrder) y pesa ~99% menos. Bajar
// el nivel nos habría costado diagnóstica — durante la caída del 405 de
// jul-2026 el dato que reveló la causa (appVersion) venía en una línea info.
const BAILEYS_NOISY_FIELDS = [
  'histNotification.initialHistBootstrapInlinePayload',
  'histNotification.encHandle',
  'histNotification.directPath',
  'histNotification.mediaKey',
  'histNotification.fileSha256',
  'histNotification.fileEncSha256',
];

const logger = pino(
  {
    level: process.env.LOG_LEVEL || 'info',
    redact: { paths: BAILEYS_NOISY_FIELDS, remove: true },
  },
  pino.destination({ sync: false }),
);

const sessions = new Map<string, SessionData>();

// Espera de la IA por chat ("esperando…"): junta la ráfaga del cliente y
// dispara una respuesta. Ver src/services/aiBuffer.ts.
const aiBuffers = new AiBuffers({
  emitAiState,
  cancelCycle: cancelAiCycle,
  hasState: hasAiState,
  // La IA cede el turno mientras un operador tiene texto escrito en el chat.
  isComposing: ({ accountId, sessionKey, contactPhone }) => {
    const sessionPhone = sessions.get(sessionKey)?.sessionId;
    return !!sessionPhone && isComposingIn(accountId, sessionPhone, contactPhone);
  },
});

// Acuses de entrega y lectura de las sesiones QR (✓✓). Se juntan en una
// ventana de 1 s y se escriben por chat. Ver src/services/baileysReceipts.ts.
const baileysReceipts = new BaileysReceipts({
  apply: (target, updates) => applyDeliveryStatuses(db, { ...target, updates }),
  // Con el socket vivo, no el que recibió el acuse: tras una reconexión ése
  // está muerto (mismo criterio que el disparo de la IA).
  resolveChatId: ({ sessionKey, accountId, sessionId, remoteJid }) =>
    resolveChatIdForJid(accountId, sessionId, remoteJid, sessions.get(sessionKey)?.sock),
  lookupOutgoingChat,
  isSessionGone,
  now: () => Date.now(),
});

// Encola un acuse de Baileys (o, si es un ack con error, sólo lo registra).
function trackBaileysReceipt(
  sessionKey: string,
  accountId: string,
  key: Parameters<typeof parseBaileysReceipt>[0],
  update: Parameters<typeof parseBaileysReceipt>[1],
): void {
  const sessionId = sessions.get(sessionKey)?.sessionId;
  if (!sessionId) return;
  const receipt = parseBaileysReceipt(key, update);
  if (!receipt) return;
  if (receipt.kind === 'error') {
    logBadAck(sessionId, receipt);
    return;
  }
  const { remoteJid, messageId, status } = receipt;
  baileysReceipts.enqueue({ sessionKey, accountId, sessionId, remoteJid, messageId, status });
}

// Cooldown anti-loop para keyword rules con trigger 'outgoing' o 'both'.
// Key = `${sessionKey}::${contactPhone}::${keywordLower}`, valor = timestamp ms del último disparo.
// Necesario porque la respuesta canned saliente vuelve a entrar como `fromMe` en
// `messages.upsert`; si su contenido contuviera la misma keyword se generaría
// un loop infinito. También evita spam si el operador manda varios mensajes
// seguidos con la palabra clave.
const botRuleCooldowns = new Map<string, number>();
const BOT_RULE_COOLDOWN_MS = 30_000;

// Limpieza periódica del Map de cooldowns para que no crezca indefinidamente.
setInterval(() => {
  const now = Date.now();
  for (const [key, ts] of botRuleCooldowns.entries()) {
    if (now - ts > BOT_RULE_COOLDOWN_MS) botRuleCooldowns.delete(key);
  }
}, 10 * 60 * 1000);

// IDs de mensajes entrantes ya procesados. Un mismo id puede llegar dos veces:
// el vaciado del backlog offline se solapa con el tráfico vivo, y un mensaje
// que falló al descifrar vuelve tras el reintento. Reprocesarlo duplicaría el
// contador de pendientes y podría hacer que la IA conteste dos veces.
// TTL holgado: sólo tiene que cubrir la ventana de re-entrega de WhatsApp.
const PROCESSED_ID_TTL_MS = 10 * 60 * 1000;
const processedMessageIds = new Set<string>();

function rememberProcessedMessage(messageId: string): void {
  processedMessageIds.add(messageId);
  setTimeout(() => processedMessageIds.delete(messageId), PROCESSED_ID_TTL_MS);
}

// Ventana en la que un mensaje entrante todavía merece respuesta automática.
// Configurable por si un cliente prefiere que la IA conteste backlogs largos.
const AI_FRESH_WINDOW_MS = Number(process.env.AI_STALE_MESSAGE_MINUTES ?? 15) * 60_000;

// `messageTimestamp` viene en segundos y puede ser un Long de protobufjs.
// null = no vino o no es usable → tratamos el mensaje como fresco (no
// bloqueamos una respuesta por un timestamp raro).
function messageAgeMs(message: any): number | null {
  const raw = message?.messageTimestamp;
  if (raw === undefined || raw === null) return null;
  const seconds = typeof raw === 'number' ? raw : Number(raw.toNumber?.() ?? raw);
  if (!Number.isFinite(seconds) || seconds <= 0) return null;
  return Date.now() - seconds * 1000;
}

// Descarga una URL (Storage o externa) a Buffer para enviarla por Baileys.
async function fetchToBuffer(url: string, label: string): Promise<Buffer> {
  const res = await fetch(url);
  if (!res.ok) throw new Error(`Failed to fetch ${label}: ${res.statusText}`);
  return Buffer.from(await res.arrayBuffer());
}

// Borra (best-effort) el objeto temporal que el composer subió a nuestro bucket
// para transportar un adjunto. Sólo actúa sobre URLs de firebasestorage de
// NUESTRO bucket: el path lo derivamos de la propia URL, nunca lo pasa el
// cliente (evita que se pueda pedir el borrado de rutas arbitrarias). El eco
// de `messages.upsert` ya re-guarda la copia canónica en la carpeta `media/`,
// así que este temporal es desechable una vez enviado. No bloquea el envío.
async function deleteTempStorageObject(url: string): Promise<void> {
  try {
    const prefix = 'https://firebasestorage.googleapis.com/v0/b/';
    if (!url.startsWith(prefix)) return;
    // .../o/<encodedPath>?alt=media&token=...  →  extraemos <encodedPath>.
    const afterO = url.split('/o/')[1];
    if (!afterO) return;
    const encodedPath = afterO.split('?')[0];
    const path = decodeURIComponent(encodedPath);
    // Sólo limpiamos lo que sube el composer (carpeta `outgoing/`); nunca la
    // copia canónica `media/` ni las plantillas de quick responses.
    if (!path.includes('/outgoing/')) return;
    await admin.storage().bucket().file(path).delete();
    console.log(`[deleteTempStorageObject] Temporal eliminado: ${path}`);
  } catch (error) {
    console.warn(`[deleteTempStorageObject] No se pudo borrar temporal:`, (error as any)?.message);
  }
}

// Construye el contenido Baileys de una respuesta automática (keyword rule).
// Prioridad de adjunto: documento > imagen > solo texto. La regla lleva como
// máximo un adjunto (lo garantiza el editor del cliente). El `response` viaja
// como caption del adjunto o como texto suelto. Devuelve null si no hay nada
// que enviar. Las descargas pueden lanzar; el caller decide el fallback.
async function buildRuleMessageContent(rule: any): Promise<any | null> {
  if (rule.documentUrl) {
    const buffer = await fetchToBuffer(rule.documentUrl, 'document');
    return {
      document: buffer,
      mimetype: 'application/pdf',
      fileName: rule.documentName || 'documento.pdf',
      caption: rule.response || undefined,
    };
  }
  if (rule.imageUrl) {
    const buffer = await fetchToBuffer(rule.imageUrl, 'image');
    return { image: buffer, caption: rule.response || undefined };
  }
  if (rule.response) return { text: rule.response };
  return null;
}

// Make io available to aiService via global variable for lazy evaluation
(global as any).__WhatHeroIO = io;
// Presencia del equipo (quién está en qué chat): salas por sesión, en memoria.
// Abrir un chat también le pide a las fotos de perfil revisar la de ese contacto.
initPresence(io, { onChatOpened: noteChatViewed });

// `meta.json` es lo único de una sesión que sobrevive a un reinicio del
// contenedor. Guarda a qué cuenta pertenece y —desde el incidente del
// 03-sep-2026— a qué doc de Firestore le escribe. Sin eso, un arranque en frío
// no sabía dónde escribir el estado (el doc sólo se conocía tras el primer
// `open`), así que una sesión que moría antes de conectar dejaba el doc
// congelado en lo último que dijera.
interface SessionMeta {
  accountId: string;
  // Doc de sesión al que escribe. Se fija en el primer `open` y no cambia más.
  sessionId?: string;
  // Número realmente vinculado. Difiere de `sessionId` tras un cambio de número.
  linkedPhone?: string;
  role?: SessionRole;
  // Lo que pidió quien escaneó el QR (asistente de cambio de número o
  // re-vincular una tarjeta). Vive acá y no en memoria porque `startSession`
  // se re-ejecuta en cada reintento previo al `open`. Se consume al conectar.
  linkIntent?: LinkIntent;
}

function readSessionMeta(sessionKey: string): SessionMeta | null {
  try {
    const raw = JSON.parse(readFileSync(`auth_info/${sessionKey}/meta.json`, 'utf-8'));
    if (!raw?.accountId) return null;
    // Los meta.json escritos antes del 09-oct-2026 guardaban el doc como `phoneNumber`.
    const { phoneNumber, ...meta } = raw;
    return { ...meta, sessionId: meta.sessionId ?? phoneNumber };
  } catch {
    return null;
  }
}

// Merge, nunca overwrite: `startSession` la reescribe en cada reconexión y sin
// el merge borraría el doc aprendido en la conexión anterior. Un campo en
// `undefined` se borra (JSON.stringify lo omite).
function writeSessionMeta(sessionKey: string, patch: Partial<SessionMeta>): void {
  try {
    const current = readSessionMeta(sessionKey) ?? {};
    writeFileSync(`auth_info/${sessionKey}/meta.json`, JSON.stringify({ ...current, ...patch }));
  } catch (error) {
    console.error(`[startSession] No se pudo escribir meta.json de ${sessionKey}:`, error);
  }
}

// --- A qué doc escribe una sesión al conectar (ver services/sessionTarget.ts) ---

interface NumberChangeSummary {
  numberChangedFrom: string;
  pausedAutomations: string[];
  // 'kept' = quedó recibiendo; 'disconnected' = se desconectó; null = no estaba en memoria.
  previousLine: 'kept' | 'disconnected' | null;
}

/**
 * Decide a qué doc escribe una sesión recién conectada y, si es un cambio de
 * número, lo aplica. null = vinculación rechazada: ya se avisó al cliente y la
 * sesión quedó cerrada, sin tocar Firestore.
 */
async function bindSessionDoc(
  sessionKey: string,
  session: SessionData,
  linked: string,
): Promise<{ sessionId: string; change?: NumberChangeSummary } | null> {
  const { accountId } = session;
  const meta = readSessionMeta(sessionKey);
  const intent = meta?.linkIntent;

  let decision: TargetDecision;
  try {
    decision = decideSessionTarget(await gatherTargetFacts(accountId, linked, meta?.sessionId, intent));
  } catch (error) {
    console.error(`[Vincular] No se pudo decidir el doc de ${sessionKey}:`, error);
    // Sin intent, lo de siempre: el doc del número. Con intent no adivinamos:
    // un cambio de número a ciegas podría caer en la sesión equivocada.
    decision = intent
      ? { kind: 'reject', reason: 'error', sessionId: intent.intoSessionId }
      : { kind: 'relink', sessionId: linked };
  }

  let change: NumberChangeSummary | undefined;
  if (decision.kind === 'number_change') {
    try {
      change = await changeSessionNumber(sessionKey, session, decision, linked, !!intent?.keepPrevious);
    } catch (error) {
      const reason: RejectReason = error instanceof NumberChangeError ? error.reason : 'error';
      if (reason === 'error') console.error(`[CambioNúmero] Falló en ${decision.sessionId}:`, error);
      decision = { kind: 'reject', reason, sessionId: decision.sessionId };
    }
  }

  if (decision.kind === 'reject') {
    console.warn(`[Vincular] ${linked} rechazado para ${decision.sessionId ?? '—'} (${decision.reason}); cerrando ${sessionKey}.`);
    io.to(accountId).emit('link_rejected', {
      sessionKey,
      reason: decision.reason,
      phoneNumber: linked,
      sessionId: decision.sessionId,
    });
    await logoutAndForget(sessionKey, `link_rejected_${decision.reason}`);
    return null;
  }

  session.sessionId = decision.sessionId;
  // Fijar el doc es lo que hace que las reconexiones (y el próximo arranque en
  // frío) escriban siempre al mismo, aunque el número no coincida con el id.
  writeSessionMeta(sessionKey, { sessionId: decision.sessionId, linkedPhone: linked, linkIntent: undefined });
  return { sessionId: decision.sessionId, change };
}

/**
 * El número nuevo entra en el doc existente: no se mueve ni un documento. Los
 * sockets del número anterior que sigan en memoria (vivos, o reintentando para
 * siempre como uno bloqueado con 403) se quedan recibiendo o se desconectan,
 * según eligió el owner.
 */
async function changeSessionNumber(
  sessionKey: string,
  session: SessionData,
  decision: Extract<TargetDecision, { kind: 'number_change' }>,
  linked: string,
  keepPrevious: boolean,
): Promise<NumberChangeSummary> {
  const { accountId } = session;
  const { sessionId, fromPhone } = decision;
  const oldLines = [...sessions.entries()].filter(
    ([key, s]) => key !== sessionKey && s.accountId === accountId && s.sessionId === sessionId && s.role === 'primary',
  );
  // Una línea caída hace más de 10 min (p.ej. el número bloqueado, que
  // reintenta para siempre con 403) no es red de seguridad: se desconecta.
  const keepers = new Set(
    keepPrevious ? oldLines.filter(([, s]) => projectStatus(s) !== 'reconnect_failed').map(([key]) => key) : [],
  );
  const keep = keepers.size > 0;

  // La transacción va primero: si falla, no se tocó nada.
  const { pausedAutomations, changedAtMs } = await applyNumberChange(accountId, sessionId, fromPhone, linked, keep);
  session.numberChangedAt = changedAtMs;
  // Los seguimientos ya aprobados saldrían desde un número que el cliente no
  // conoce: el goteo se pausa igual que los automáticos.
  pauseOutboxForNumberChange(accountId, sessionId);
  console.log(
    `[CambioNúmero] ${sessionId}: ${fromPhone} → ${linked}. Línea anterior: ` +
    `${oldLines.length === 0 ? 'no estaba conectada' : keep ? 'sigue recibiendo' : 'se desconecta'}. ` +
    `Automáticos pausados: ${pausedAutomations.join(', ') || 'ninguno'}.`,
  );

  for (const [key, old] of oldLines) {
    if (keepers.has(key)) becomePreviousLine(key, old, fromPhone);
    else await logoutAndForget(key, 'number_changed');
  }

  // Volver a un número que había quedado como línea anterior: esa línea sobra,
  // ahora es la principal.
  for (const [key, s] of [...sessions.entries()]) {
    if (key !== sessionKey && s.accountId === accountId && s.sessionId === sessionId && s.role === 'previous' && s.linkedPhone === linked) {
      await logoutAndForget(key, 'number_back_to_primary');
    }
  }

  if (decision.dropEmptyDocOf) await dropEmptySessionDoc(accountId, decision.dropEmptyDocOf);

  return {
    numberChangedFrom: fromPhone,
    pausedAutomations,
    previousLine: oldLines.length === 0 ? null : keep ? 'kept' : 'disconnected',
  };
}

// El socket del número anterior se queda recibiendo: cambia de rol y desde
// ahora reporta su estado en `previous_lines.{tel}`. El rol viaja en meta.json
// para que un reinicio del backend lo restaure como línea anterior.
function becomePreviousLine(sessionKey: string, session: SessionData, phone: string): void {
  session.role = 'previous';
  session.linkedPhone = session.linkedPhone ?? phone;
  writeSessionMeta(sessionKey, { role: 'previous', linkedPhone: session.linkedPhone });
  session.lastWrittenStatus = undefined; // su estado ahora vive en otro campo
  void syncSessionStatus(sessionKey, session);
}

// El doc vacío que dejó una vinculación anterior del número nuevo ("Agregar
// número" y nunca usado). Sin chats no hay nada que perder, y dejarlo mostraría
// una tarjeta "Desvinculado" de un número que ahora vive en otra sesión. Antes
// se cierran los sockets que le escriben: su próximo `status` lo resucitaría.
async function dropEmptySessionDoc(accountId: string, sessionId: string): Promise<void> {
  for (const [key, s] of [...sessions.entries()]) {
    if (s.accountId === accountId && s.sessionId === sessionId) await logoutAndForget(key, 'number_moved');
  }
  try {
    // Si compartía respuestas rápidas, el catálogo no puede quedar apuntando a
    // un doc que ya no existe. Las demás líneas las conservan.
    await detachSessionFromCatalog(accountId, sessionId, 'keep');
    await db.recursiveDelete(
      db.collection(ACCOUNTS_COLLECTION).doc(accountId).collection('whatsapp_sessions').doc(sessionId),
    );
    console.log(`[CambioNúmero] Doc vacío ${sessionId} borrado.`);
  } catch (error) {
    console.error(`[CambioNúmero] No se pudo borrar el doc vacío ${sessionId}:`, error);
  }
}

async function startSession(sessionKey: string, accountId: string, linkIntent?: LinkIntent) {
  // Una llave retirada no vuelve a arrancar (ver `forgetKey` en sessionSupervisor.ts).
  if (wasForgotten(sessionKey)) return;
  const { state, saveCreds } = await useMultiFileAuthState(`auth_info/${sessionKey}`);
  const version = await resolveWaVersion();
  if (wasForgotten(sessionKey)) {
    // Se retiró (p. ej. el owner eliminó la sesión) mientras esperábamos.
    // `useMultiFileAuthState` ya recreó la carpeta borrada: se va de nuevo.
    console.warn(`[startSession] ${sessionKey} se retiró durante el arranque; no se reconecta.`);
    rmSync(`auth_info/${sessionKey}`, { recursive: true, force: true });
    return;
  }
  console.log(`[startSession] ${sessionKey} → handshake con WA Web ${version.join('.')}`);

  writeSessionMeta(sessionKey, { accountId, ...(linkIntent && { linkIntent }) });
  const meta = readSessionMeta(sessionKey);

  // De aquí al final NO hay awaits: el retiro del socket viejo, la publicación
  // del nuevo y el armado de su deadline ocurren en el mismo tick. Así el
  // watchdog nunca alcanza a ver una sesión sin socket y sin timers, que es
  // justo la firma que él interpreta como huérfana.
  const previous = sessions.get(sessionKey);
  // La agenda del teléfono vive en disco junto a las llaves: sobrevive al
  // reinicio. Una reconexión en el mismo proceso conserva la que ya tenía.
  const agenda = previous ? undefined : loadAgenda(sessionKey);

  // Un rearranque REEMPLAZA al socket anterior: si quedaba uno vivo (o colgado)
  // se mata acá, y sus timers se desarman para que no disparen un tercer
  // arranque. Antes no se hacía teardown en ningún lado: cada reconexión
  // apilaba un socket zombi con sus listeners intactos, capaz de escribir sobre
  // el estado del socket sano que lo había reemplazado.
  if (previous) {
    clearSessionTimers(previous);
    teardownSocket(previous.sock);
  }

  // Cada socket nace con su propia generación. El handler de eventos captura la
  // suya y se calla si ya fue reemplazado (ver SessionData.generation).
  const generation = (previous?.generation ?? 0) + 1;

  const session: SessionData = {
    sock: null,
    isReady: false,
    currentQR: undefined,
    // Hidratar desde meta.json es lo que permite reportar el estado de una
    // sesión que muere antes de llegar a `open` en un arranque en frío.
    sessionId: previous?.sessionId ?? meta?.sessionId,
    linkedPhone: previous?.linkedPhone ?? meta?.linkedPhone,
    role: previous?.role ?? meta?.role ?? 'primary',
    numberChangedAt: previous?.numberChangedAt,
    reconnectCount: previous?.reconnectCount ?? 0,
    accountId,
    generation,
    socketStartedAt: Date.now(),
    lastConnectedAt: previous?.lastConnectedAt,
    lastWrittenStatus: previous?.lastWrittenStatus,
    contactNames: previous?.contactNames ?? agenda?.names ?? new Map<string, string>(),
    agendaSnapshotAt: previous?.agendaSnapshotAt ?? agenda?.snapshotAt,
    // Mismo criterio para el Map de senders pendientes: si la sesión vuelve
    // tras un reconnect, los envíos en vuelo conservan su intención.
    pendingSenders: previous?.pendingSenders ?? new Map(),
    // Igual que pendingSenders: si la sesión vuelve tras un reconnect, lo que
    // quedó sin confirmar como leído se confirma con la próxima respuesta.
    unreadKeys: previous?.unreadKeys ?? new Map(),
    ...(previous?.aiConfig && { aiConfig: previous.aiConfig }),
  };
  sessions.set(sessionKey, session);

  const sock = makeWASocket({
    version,
    auth: state,
    // BAILEYS_LOG_LEVEL permite silenciar sólo a Baileys desde Railway (p.ej.
    // 'warn') sin tocar los logs propios de WhatHero ni redesplegar código.
    logger: logger.child({ class: 'baileys' }, { level: process.env.BAILEYS_LOG_LEVEL || logger.level }),
    browser: ['WhatHero', 'Chrome', '121.0.0'],
    generateHighQualityLinkPreview: true,
    syncFullHistory: false,
    markOnlineOnConnect: true,
    printQRInTerminal: false,
    retryRequestDelayMs: 250,
    defaultQueryTimeoutMs: 20000,
    getMessage: async () => undefined,
  });

  session.sock = sock;

  // Red #1: el socket tiene un plazo para dar señales de vida. Si Baileys se
  // queda mudo —connect TCP colgado, sin `open` ni `close` ni `error`— lo damos
  // por muerto nosotros. Ver el encabezado de sessionSupervisor.ts.
  armConnectDeadline(sessionKey, session, generation);

  sock.ev.on('creds.update', saveCreds);

  // La agenda del teléfono: llega entera al vincular (o con nuestro snapshot) y
  // después contacto por contacto, al guardarlo o renombrarlo en el teléfono.
  // Se guarda en disco y se proyecta al `contactName` de los chats (ver
  // contactBookService.ts). Las entradas sin nombre de agenda se ignoran.
  sock.ev.on('contacts.upsert', (contacts) => {
    ingestAgendaContacts(sessionKey, contacts);
    // El buffer de eventos de Baileys funde un aviso de foto en el upsert.
    for (const contact of contacts) notePhotoChange(contact);
  });

  sock.ev.on('contacts.update', (updates) => {
    ingestAgendaContacts(sessionKey, updates);
    for (const update of updates) notePhotoChange(update);
  });

  // WhatsApp avisa que un contacto cambió (`imgUrl: 'changed'`) o quitó
  // (`'removed'`) su foto. El id puede venir como LID: se resuelve igual que al
  // guardar un mensaje, para dar con el mismo chat. Sólo el socket principal.
  function notePhotoChange(contact: any): void {
    const kind = contact?.imgUrl;
    if (kind !== 'changed' && kind !== 'removed') return;
    if (!isPhotoEventJid(contact?.id)) return;
    const current = sessions.get(sessionKey);
    if (!current?.sessionId || current.role !== 'primary' || current.provider === 'cloud_api') return;
    const sessionId = current.sessionId;
    void resolveChatIdForJid(accountId, sessionId, contact.id, current.sock)
      .then((chatId) => (chatId ? notePhotoEvent(accountId, sessionId, chatId, kind) : undefined))
      .catch((error) => console.warn('[FotoPerfil] No se pudo aplicar el aviso de foto:', error));
  }

  // Listen for LID-to-Phone mappings (Baileys v7.0+)
  // Payload is now typed as { lid, pn } instead of Record<string, string>
  // These are emitted both during initial history sync and whenever a new mapping is discovered
  sock.ev.on('lid-mapping.update', async ({ lid, pn }) => {
    const lidNum = extractPhoneNumber(lid);
    const pnNum = extractPhoneNumber(pn);
    console.log(`[startSession] LID-Mapping update: ${lidNum} → ${pnNum}`);
    storeLIDMapping(lidNum, pnNum);

    // Consolidate any duplicate chats created under the LID identifier
    const session = sessions.get(sessionKey);
    if (session?.sessionId) {
      await consolidateLIDChat(accountId, session.sessionId, lidNum, pnNum);
      await repointProposal(accountId, session.sessionId, lidNum, pnNum)
        .catch((error) => console.warn('[Seguimiento] No se pudo mover la propuesta del LID:', error));
    }
  });

  sock.ev.on('connection.update', async (update: Partial<ConnectionState>) => {
    const { connection, lastDisconnect, qr } = update;
    const current = sessions.get(sessionKey);
    if (!current) return;

    // Un socket viejo puede emitir DESPUÉS de que ya arrancó su reemplazo. Sin
    // este corte su `close` programaría una reconexión que mataría al socket
    // sano que acaba de tomar su lugar.
    if (current.generation !== generation) {
      console.log(`[Conexión] Evento de socket obsoleto (gen ${generation} ≠ ${current.generation}) en ${sessionKey}; ignorado.`);
      return;
    }

    // WhatsApp terminó de entregar los pendientes: el socket recibe en vivo.
    // Llega en un evento propio, casi siempre después del `open`.
    if (update.receivedPendingNotifications === true) {
      noteCatchUpDone(sessionKey, current);
    }

    if (qr) {
      // El socket habla: está vivo aunque todavía no esté vinculado. A partir de
      // acá supervisa Baileys con su propio qrTimeout.
      noteSignOfLife(current);
      current.currentQR = qr;
      current.isReady = false;
      console.log(`[startSession] QR recibido para ${sessionKey} (cuenta ${current.accountId})`);
      io.to(current.accountId).emit('qr', { qr, sessionKey });
    }

    if (connection === 'open') {
      clearSessionTimers(current);
      current.isReady = true;
      current.currentQR = undefined;
      current.reconnectCount = 0;
      current.lastConnectedAt = Date.now();
      // Un socket abierto que no recibe sus pendientes está sordo (ver supervisor).
      armCatchUpWatch(sessionKey, current, generation);
      console.log(`[startSession] Conexión abierta para sessionKey: ${sessionKey}`);

      if (sock.user?.id) {
        const linked = extractPhoneNumber(sock.user.id);
        current.linkedPhone = linked;
        console.log(`[startSession] WhatsApp conectado como: ${linked} (session: ${sessionKey}, rol: ${current.role})`);

        // La línea anterior sólo reporta que sigue viva: el doc, su `status` y
        // su `session_key` son del número nuevo. Sin `ready`: nadie espera un QR.
        if (current.role === 'previous') {
          await writeSessionStatus(current, 'connected');
          return;
        }

        const bound = await bindSessionDoc(sessionKey, current, linked);
        if (!bound) return; // rechazada: ya se avisó y se cerró
        // Retirada mientras decidíamos (p. ej. el owner eliminó la sesión).
        if (sessions.get(sessionKey) !== current) return;

        const init = await initializeSession(bound.sessionId, linked, sessionKey, current.accountId);
        if (init.deleting) {
          // El borrado empezó entre la decisión y la escritura: esta conexión
          // no puede quedarse escribiendo en una sesión que se está eliminando.
          io.to(current.accountId).emit('link_rejected', {
            sessionKey,
            reason: 'deleting' satisfies RejectReason,
            phoneNumber: linked,
            sessionId: bound.sessionId,
          });
          await logoutAndForget(sessionKey, 'session_deleting');
          return;
        }
        if (sessions.get(sessionKey) !== current) return;
        current.numberChangedAt = lastNumberChangeMs(init.previous);
        current.lastWrittenStatus = 'connected';

        // Un número, una sesión: re-vincular crea un sessionKey nuevo y el
        // anterior se quedaba peleando por la misma cuenta de WhatsApp.
        await retireDuplicateSessions(sessionKey, current);

        // Fotos de perfil: retoma lo pendiente y, una vez por proceso, revisa
        // los chats más recientes (con un minuto de margen para el backlog).
        scheduleContactPhotoBackfill(current.accountId, bound.sessionId);
        // Agenda: si esta vinculación nunca la recibió completa, se pide una vez.
        scheduleAgendaSnapshot(sessionKey, generation);

        io.to(current.accountId).emit('ready', {
          phoneNumber: linked,
          sessionId: bound.sessionId,
          sessionKey,
          ...bound.change,
        });
        console.log(`[startSession] READY emitido para ${sessionKey}`);
        return;
      }

      io.to(current.accountId).emit('ready', { phoneNumber: current.sessionId, sessionId: current.sessionId, sessionKey });
      console.log(`[startSession] READY emitido para ${sessionKey}`);
      return;
    }

    if (connection === 'close') {
      current.isReady = false;
      noteSignOfLife(current); // el socket habló; el deadline de arranque ya no aplica

      const statusCode = (lastDisconnect?.error as any)?.output?.statusCode;
      const errorMessage = (lastDisconnect?.error as any)?.message;
      console.log(`[Conexión] ${sessionKey} cerró (code: ${statusCode ?? 'sin código'}${errorMessage ? `, ${errorMessage}` : ''})`);

      // --- Casos terminales: no vuelve sola, hace falta re-vincular ---

      if (statusCode === DisconnectReason.loggedOut || statusCode === 401) {
        const motivo = statusCode === 401 ? 'SESIÓN INVÁLIDA O NO AUTORIZADA' : 'LOGOUT DESDE EL TELÉFONO';
        console.log(`[ALERTA] WhatsApp cerró la sesión ${sessionKey}. Motivo: ${motivo}. Limpiando credenciales.`);
        const accountId = current.accountId;
        const phoneNumber = current.sessionId;
        await retireSession(sessionKey, statusCode === 401 ? 'unauthorized' : 'logged_out', { wipeAuth: true });
        io.to(accountId).emit('status_update', { status: 'logged_out', sessionKey, phoneNumber });
        return;
      }

      if (statusCode === 409) {
        console.log(`[ALERTA] Conflicto multidispositivo en ${sessionKey}: se inició sesión en otro lugar.`);
        const accountId = current.accountId;
        const phoneNumber = current.sessionId;
        await retireSession(sessionKey, 'conflict_409', { wipeAuth: true });
        io.to(accountId).emit('status_update', { status: 'logged_out', sessionKey, phoneNumber });
        return;
      }

      // QR abandonado: la sesión nunca llegó a vincularse con ningún número.
      // Se mira TAMBIÉN meta.json a propósito. Antes bastaba con que
      // `session.phoneNumber` estuviera vacío — y en un arranque en frío TODA
      // sesión restaurada lo tiene vacío, así que un 408 al bootear borraba
      // credenciales perfectamente válidas y exigía re-escanear el QR.
      if (statusCode === DisconnectReason.timedOut && !current.sessionId && !readSessionMeta(sessionKey)?.sessionId) {
        console.log(`[startSession] QR expirado en ${sessionKey} (nunca se vinculó). Limpiando.`);
        const accountId = current.accountId;
        await retireSession(sessionKey, 'qr_timeout', { wipeAuth: true });
        io.to(accountId).emit('status_update', { status: 'qr_timeout', sessionKey });
        return;
      }

      // --- Caso normal: se reintenta, indefinidamente ---
      // El `close` ya NO es el motor de la reconexión: sólo aporta el motivo.
      // Quien decide y agenda es el supervisor, que además tiene un watchdog
      // por si este evento no llegara nunca (que es justo lo que pasó).
      teardownSocket(current.sock);
      current.sock = null;
      scheduleReconnect(sessionKey, current, `close_${statusCode ?? 'unknown'}`);
    }
  });

  // Un solo `messages.upsert` puede traer VARIOS mensajes. Baileys bufferea los
  // eventos mientras dura el handshake y los vacía de golpe cuando WhatsApp
  // avisa que terminó de entregar lo pendiente (`CB:ib,,offline`): TODO el
  // backlog acumulado durante una caída llega en un único evento con un array.
  // Leer sólo `m.messages[0]` descartaba el resto en silencio — mensajes que el
  // cliente veía en su WhatsApp y que nunca existieron para WhatHero.
  //
  // Secuencial a propósito: los buffers de IA y los contadores de pendientes
  // dependen del orden en que llegaron. El try/catch es por mensaje para que
  // uno que falle no se lleve puesto al resto del lote.
  sock.ev.on('messages.upsert', async (m) => {
    const batch = m.messages ?? [];
    if (batch.length > 1) {
      console.log(`[Upsert] Lote de ${batch.length} mensajes (type=${m.type})`);
    }
    for (const raw of batch) {
      if (!raw) continue;
      try {
        await handleSessionUpsertedMessage(sessionKey, accountId, sock, raw, m.type);
      } catch (err) {
        console.error(`[Upsert] Error procesando ${raw?.key?.id}:`, err);
      }
    }
  });

  // Acuses de entrega y lectura (✓✓) de lo que mandamos. En chats 1:1 Baileys
  // los emite aquí con `update.status` numérico; `message-receipt.update` es
  // sólo para grupos y estados, que no guardamos. Síncrono: sólo encola.
  sock.ev.on('messages.update', (updates) => {
    for (const { key, update } of updates ?? []) {
      try {
        trackBaileysReceipt(sessionKey, accountId, key, update);
      } catch (err) {
        console.error(`[Receipts] Error encolando el acuse de ${key?.id}:`, err);
      }
    }
  });

  // `session.sock` ya quedó asignado arriba, junto al deadline de arranque.
  return sock;
}

// Lo que llega por la línea anterior ya quedó guardado (con `previousNumber`)
// en el mismo chat de siempre. Acá sólo se avisa: queda pendiente y sale un
// push para que alguien le conteste desde el número nuevo.
async function handlePreviousLineMessage(
  sessionKey: string,
  accountId: string,
  sock: any,
  message: any,
  upsertType: string,
  outgoingContact?: string,
) {
  const session = sessions.get(sessionKey);
  if (!session?.sessionId) return;
  const sessionId = session.sessionId;

  // Alguien contestó desde otro dispositivo todavía vinculado al número
  // anterior (un WhatsApp Web, por ejemplo): cuenta como respuesta.
  if (message.key.fromMe) {
    if (outgoingContact) await resetUnrespondedCount(accountId, sessionId, outgoingContact);
    return;
  }

  const remoteJid = message.key.remoteJid;
  if (!remoteJid || remoteJid.endsWith('@g.us')) return;
  let contactPhone = extractPhoneNumber(remoteJid);
  if (!contactPhone) return;
  if (remoteJid.includes('@lid')) {
    const resolved = await resolveLIDViaSock(contactPhone, sock);
    if (resolved) contactPhone = resolved;
  }

  await incrementUnrespondedCount(accountId, sessionId, contactPhone, 1);
  if (upsertType !== 'prepend') closeOnActivity(accountId, sessionId, contactPhone, 'incoming');

  // El backlog que llega al reconectar queda pendiente sin push: avisar de
  // mensajes de hace horas como si fueran nuevos sería ruido.
  const ageMs = messageAgeMs(message);
  if (upsertType === 'prepend' || (ageMs !== null && ageMs > AI_FRESH_WINDOW_MS)) return;

  const mediaInfo = extractMediaInfo(message);
  sendHumanAttentionNotification({
    accountId,
    sessionPhone: sessionId,
    sessionKey,
    chatId: contactPhone,
    reason: 'previous_number',
    messagePreview:
      message.message?.conversation ||
      message.message?.extendedTextMessage?.text ||
      message.message?.imageMessage?.caption ||
      message.message?.videoMessage?.caption ||
      undefined,
    mediaType: mediaInfo?.type,
  }).catch((err) => console.error('[Notify] previous_number push falló:', err));
}

// Procesa UN mensaje (entrante o saliente) tanto de Baileys como de Meta Cloud API.
async function handleSessionUpsertedMessage(
  sessionKey: string,
  accountId: string,
  sock: any,
  rawMessage: any,
  upsertType: string = 'notify',
) {
    // Baileys emite el mensaje aunque no haya podido descifrarlo (stub
    // CIPHERTEXT, sin contenido) y en paralelo le pide un reintento al emisor.
    // Ingerirlo acá escribiría una burbuja vacía y sumaría un pendiente
    // fantasma que se volvería a sumar cuando llegue el reintento descifrado.
    // Lo dejamos pasar y lo logueamos: si el reintento nunca llega, este warn
    // es el único rastro de que WhatsApp nos debía un mensaje.
    if (rawMessage.messageStubType === proto.WebMessageInfo.StubType.CIPHERTEXT) {
      console.warn(
        `[Upsert] Mensaje no descifrado ${rawMessage.key?.id} en ${rawMessage.key?.remoteJid} ` +
        `(${rawMessage.messageStubParameters?.[0] ?? 'sin detalle'}); esperando reintento`
      );
      return;
    }

    // Dedupe. El stub de arriba sale ANTES de registrarse a propósito: así su
    // reintento, que trae el mismo id ya descifrado, sí llega a procesarse.
    const upsertId = rawMessage.key?.id;
    if (upsertId) {
      if (processedMessageIds.has(upsertId)) {
        console.log(`[Upsert] Duplicado ignorado: ${upsertId}`);
        return;
      }
      rememberProcessedMessage(upsertId);
    }

    // Desempaquetar sobres (ephemeral / viewOnce) una sola vez al entrar.
    // Así TODO el handler (detección de metadata, extracción de texto entrante,
    // keyword rules outgoing y flujo de IA) ve el contenido real. El desempaque
    // dentro de saveMessageToFirestore queda como no-op idempotente.
    const message = unwrapMessageContent(rawMessage);

    // Filtro temprano: descartamos Estados/Stories, listas de difusión y canales
    // antes de tocar Firestore, IA, recordatorios o contadores. Son ruido para el CRM.
    if (!isConversationalJid(message.key.remoteJid)) {
      console.log(`[Filter] JID no conversacional ignorado en upsert: ${message.key.remoteJid}`);
      return;
    }

    // Eventos de metadata, NO conversación nueva. Cortamos acá para que no
    // disparen IA, buffers, keyword rules ni contadores de pendientes:
    //   - reactionMessage           → emoji sobre un mensaje existente
    //   - protocolMessage type 0/14 → revoke / edit (se mergean en el target)
    //   - secretEncryptedMessage    → edición E2E de clientes nuevos; se
    //     descifra dentro de saveMessageToFirestore y se mergea en el target
    //   - cualquier otro protocolMessage (3=ephemeral setting, 4=sync, etc.) →
    //     metadata de configuración del chat; saveMessageToFirestore lo descarta
    //     sin escribir. Sin este corte, en chats con mensajes temporales el
    //     setting efímero entrante llegaría al flujo de IA y bumpearía el
    //     contador "tu turno" con un mensaje fantasma.
    const isMetadataEvent =
      !!message.message?.reactionMessage ||
      !!message.message?.protocolMessage ||
      !!message.message?.secretEncryptedMessage;
    if (isMetadataEvent) {
      await saveMessageToFirestore(message, sessionKey, accountId, sessions, sock.user?.id, sock);
      return;
    }

    // Saliente (CRM, celular, WA Web, IA, reglas): resolvemos su chat una vez.
    // Los chunks que manda la propia IA vuelven por aquí como `fromMe`.
    // Tratarlos como "el humano tomó el control" cancelaba el buffer que el
    // cliente acababa de crear al escribir durante el envío: su mensaje se
    // perdía sin respuesta y sin quedar marcado como pendiente. Un chunk propio
    // no cancela nada ni resetea contadores; de eso ya se encarga
    // processMessageBuffer al terminar.
    let contactPhoneForCancel: string | undefined;
    const isOwnAiChunk = !!message.key.id && isAiSentMessage(message.key.id);
    // Etiqueta del entry point que envió (se lee antes de guardar, que la consume).
    const pendingSender = message.key.fromMe && message.key.id
      ? sessions.get(sessionKey)?.pendingSenders.get(message.key.id)
      : undefined;
    // Plantilla mandada por un sistema externo con el API pública: no es un
    // humano atendiendo. No cede la IA, no resetea pendientes, no marca leído
    // ni dispara reglas outgoing. Ver CLAUDE.md, "🔑 API pública".
    const isApiSend = pendingSender?.via === 'api';
    if (message.key.fromMe) {
      const jid = message.key.remoteJid;
      if (jid && !jid.endsWith('@g.us')) {
        contactPhoneForCancel = extractPhoneNumber(jid) || undefined;
        // Resolver LID al phone number real para apuntar al chat doc correcto
        if (contactPhoneForCancel && jid.includes('@lid')) {
          const resolved = await resolveLIDViaSock(contactPhoneForCancel, sock);
          if (resolved) contactPhoneForCancel = resolved;
        }
      }

      // Un humano respondió: la IA cede ANTES de guardar el mensaje. El guardado
      // son tres escrituras a Firestore, y hacerlo primero dejaba una ventana en
      // la que la IA alcanzaba a contestar encima de la respuesta humana.
      // Un envío del CRM ya cedió al PEDIRSE (performSendMessage, etiqueta
      // 'human' puesta antes de enviar): repetirlo acá mataría el buffer de un
      // mensaje que el cliente mandó entre el envío y este eco, y ese mensaje
      // quedaría sin respuesta y sin contar.
      const crmAlreadyYielded = pendingSender?.type === 'human';
      if (contactPhoneForCancel && !isOwnAiChunk && !crmAlreadyYielded && !isApiSend) {
        aiBuffers.yieldToHuman({ accountId, sessionKey, contactPhone: contactPhoneForCancel }, 'respuesta enviada');
      }
    }

    await saveMessageToFirestore(message, sessionKey, accountId, sessions, sock.user?.id, sock);

    // Si el mensaje y su acuse llegaron en el mismo lote (backlog al
    // reconectar), Baileys funde el estado en el upsert y NO emite
    // `messages.update`: sin esto, ese ✓✓ se perdía.
    if (message.key.fromMe && sessions.get(sessionKey)?.provider !== 'cloud_api') {
      trackBaileysReceipt(sessionKey, accountId, rawMessage.key, { status: rawMessage.status });
    }

    // Línea anterior (sigue conectada tras un cambio de número): sólo recibe.
    // Nada de IA, reglas ni recibos de lectura: todo eso respondería desde el
    // número viejo, y lo que buscamos es que el humano siga la conversación
    // desde el nuevo.
    if (sessions.get(sessionKey)?.role === 'previous') {
      await handlePreviousLineMessage(sessionKey, accountId, sock, message, upsertType, contactPhoneForCancel);
      return;
    }

    // AI auto-response: only for incoming messages (not from self)
    if (message.key.fromMe) {
      // Alguien le escribió a este cliente: una propuesta de seguimiento viva
      // ya no responde a la conversación y se cierra. El eco del propio
      // seguimiento no cuenta (su propuesta ya está `sending`).
      const liveForFollowup = sessions.get(sessionKey);
      if (contactPhoneForCancel && liveForFollowup?.sessionId && upsertType !== 'prepend' && pendingSender?.via !== 'followup') {
        closeOnActivity(accountId, liveForFollowup.sessionId, contactPhoneForCancel, 'outgoing');
      }
      // El API no atiende a nadie: lo pendiente sigue pendiente (y no leído en
      // el teléfono, para que ambos sigan de acuerdo).
      if (isApiSend) return;
      // El dueño respondió (CRM web o celular físico): resetear contador,
      // confirmar lectura y reglas outgoing. La IA ya cedió arriba.
      const remoteJidForCancel = message.key.remoteJid;
      if (remoteJidForCancel) {
        if (contactPhoneForCancel) {
          // Reset contador: el humano (o IA via CRM) acaba de responder
          const sessionForReset = sessions.get(sessionKey);
          if (!isOwnAiChunk && sessionForReset?.sessionId) {
            await resetUnrespondedCount(accountId, sessionForReset.sessionId, contactPhoneForCancel);
          }

          // Le respondimos a este chat → confirmamos lectura de lo que tenía
          // pendiente. Este es el ÚNICO punto donde se emite el recibo por una
          // respuesta, y cubre todas las vías de salida: CRM, IA, keyword
          // rules, recordatorios, follow-ups y el celular del operador.
          //
          // Va SIN el guard `isOwnAiChunk` a propósito: si contestó la IA,
          // contestamos nosotros. Los chunks 2 y 3 encuentran el registro ya
          // vacío y no hacen nada, así que se deduplica solo.
          if (sessionForReset) {
            await markChatAsReadIfEnabled(sessionForReset, accountId, contactPhoneForCancel, 'respuesta enviada');
          }

          // --- BOT KEYWORD RULES (trigger 'outgoing' / 'both') ---
          // Si el operador (vía WhatHero, WA Web o celular) escribió algo que
          // matchea una regla con trigger outgoing/both, enviamos el canned
          // como mensaje aparte tras el suyo. El cooldown anti-loop protege
          // contra que la propia respuesta canned reactive la regla.
          try {
            const outgoingText = message.message?.conversation
              || message.message?.extendedTextMessage?.text
              || message.message?.imageMessage?.caption
              || '';
            if (outgoingText.trim() && sessionForReset?.sessionId) {
              const aiConfig = await getAIConfig(sessionForReset, accountId);
              for (const rule of aiConfig.keywordRules) {
                const trigger = rule.trigger ?? 'incoming';
                if (trigger !== 'outgoing' && trigger !== 'both') continue;
                if (!outgoingText.toLowerCase().includes(rule.keyword.toLowerCase())) continue;

                const cooldownKey = `${sessionKey}::${contactPhoneForCancel}::${rule.keyword.toLowerCase()}`;
                const lastFired = botRuleCooldowns.get(cooldownKey) ?? 0;
                const now = Date.now();
                if (now - lastFired < BOT_RULE_COOLDOWN_MS) {
                  console.log(`[BotRule] Cooldown activo para "${rule.keyword}" en ${contactPhoneForCancel}, omitiendo`);
                  break;
                }
                botRuleCooldowns.set(cooldownKey, now);

                console.log(`[BotRule] OUTGOING match: "${rule.keyword}" → enviando respuesta canned a ${contactPhoneForCancel}`);
                const delayMs = aiConfig.responseDelayMs > 2000 ? 2000 : aiConfig.responseDelayMs;
                await new Promise(r => setTimeout(r, delayMs));

                try {
                  const content = await buildRuleMessageContent(rule);
                  if (content) {
                    const sentBotMsg = await sessionForReset.sock.sendMessage(remoteJidForCancel, content);
                    // Etiqueta 'bot': es una respuesta automática por keyword rule.
                    if (sentBotMsg?.key?.id) {
                      sessionForReset.pendingSenders.set(sentBotMsg.key.id, BOT_SENDER);
                    }
                  }
                } catch (sendErr) {
                  console.error('[BotRule] Error enviando canned outgoing:', sendErr);
                }

                break; // Primera regla que matchea gana, igual que el flujo incoming.
              }
            }
          } catch (botRuleErr) {
            console.error('[BotRule] Error procesando keyword rules outgoing:', botRuleErr);
          }
        }
      }
      return;
    }
    const remoteJid = message.key.remoteJid;
    if (!remoteJid || remoteJid.endsWith('@g.us')) return; // skip group messages

    // Extract contact phone number
    const session = sessions.get(sessionKey);
    if (!session?.sessionId) return;

    // Resolvemos contactPhone temprano: lo necesitamos para incrementar el contador
    // de pendientes en cualquier rama donde la IA NO vaya a responder.
    let contactPhone = extractPhoneNumber(remoteJid);
    if (!contactPhone) return;
    if (remoteJid.includes('@lid')) {
      console.log(`[AI] Message from LID format: ${remoteJid}, attempting to resolve...`);
      const resolved = await resolveLIDViaSock(contactPhone, sock);
      if (resolved) {
        contactPhone = resolved;
        console.log(`[AI] Successfully resolved LID to ${contactPhone}`);
      } else {
        console.warn(`[AI] Could not resolve LID ${contactPhone}, will use LID as contact identifier`);
      }
    }

    // El cliente escribió: el borrador de seguimiento que tuviera ya no
    // contesta a lo último que dijo. Un mensaje rancio también cuenta (llegó
    // tarde, pero la conversación ya no es la que la IA analizó).
    if (upsertType !== 'prepend') closeOnActivity(accountId, session.sessionId, contactPhone, 'incoming');

    // Queda pendiente de confirmar como leído ante WhatsApp. Se registra acá,
    // antes de cualquier corte por rancio o por IA no elegible: TODO entrante
    // cuenta, y el recibo sale recién cuando le respondamos a este chat.
    trackUnreadMessage(session, contactPhone, message.key);

    // ¿Este mensaje todavía merece respuesta automática? Tras una caída del
    // backend, el lote offline puede traer decenas de mensajes de hace horas.
    // Contestarlos como si acabaran de llegar es peor que no contestarlos: la
    // IA no sabe disculparse por la demora y el cliente ya siguió con su día.
    // Se guardan igual (arriba) y quedan como pendientes para el humano.
    // 'prepend' es relleno de historial: nunca dispara nada.
    const ageMs = messageAgeMs(message);
    const isStale = upsertType === 'prepend' || (ageMs !== null && ageMs > AI_FRESH_WINDOW_MS);

    // El cliente escribió: si hay un ciclo de IA en vuelo (generando o mandando
    // chunks), lo cortamos. Esa respuesta contestaba lo anterior y ya quedó
    // vieja; el buffer que se arma abajo generará una que sí atienda esto
    // último. Simula lo que hace una persona al ver entrar un mensaje mientras
    // escribe: se detiene y ajusta. Un mensaje rancio no corta nada: llegó
    // tarde a una conversación que ya siguió sin él.
    if (!isStale && cancelAiCycle(sessionKey, contactPhone)) {
      console.log(`[AI] Ciclo cancelado: el cliente ${contactPhone} escribió durante la respuesta`);
    }

    // Helper local: marca este mensaje como pendiente de respuesta humana
    const markUnresponded = (by: number = 1) =>
      incrementUnrespondedCount(accountId, session.sessionId!, contactPhone, by);

    // Rancio: ya quedó guardado y visible en el chat. Sólo lo dejamos marcado
    // como pendiente para que el humano lo vea en el filtro y decida.
    if (isStale) {
      const edad = ageMs !== null ? `${Math.round(ageMs / 60000)} min` : upsertType;
      console.log(`[Upsert] Mensaje rancio de ${contactPhone} (${edad}): sin auto-respuesta, queda pendiente`);
      await markUnresponded();
      return;
    }

    const messageText = message.message?.conversation ||
                        message.message?.extendedTextMessage?.text || '';
    const mediaInfo = extractMediaInfo(message);

    // Caso degenerado: ni texto ni media (mensaje desconocido). Lo contamos
    // como pendiente y salimos para no romper flujo posterior con campos vacíos.
    if (!messageText.trim() && !mediaInfo) {
      await markUnresponded();
      return;
    }

    // Aquí vivía el comando "enviar recordatorios". Se leía en los mensajes
    // ENTRANTES: cualquier cliente que lo escribiera le disparaba el lote de
    // recordatorios a todos los demás, y el mensaje desaparecía sin quedar
    // pendiente. El disparo manual ahora es un botón del owner en Ajustes
    // (POST /send-reminders), con candado de una vez por día.

    const aiConfig = await getAIConfig(session, accountId);
    const mediaClass = classifyIncomingMedia(mediaInfo, aiConfig.mediaAllowlist);

    // ============================================
    // ELEGIBILIDAD DE LA IA (precondición del media gate)
    // El gate sólo dispara handoff cuando la IA realmente iba a responder.
    // Si la IA no es elegible, la media bloqueada igual cuenta como pendiente
    // por el flujo normal de markUnresponded más abajo.
    // ============================================
    const provider: 'gemini' | 'openai' | 'deepseek' = (aiConfig.provider || 'gemini') as 'gemini' | 'openai' | 'deepseek';
    const hasValidApiKey = provider === 'openai'
      ? aiConfig.openaiApiKey
      : provider === 'deepseek'
      ? aiConfig.deepseekApiKey
      : aiConfig.apiKey;
    const baseEligible = !!aiConfig.enabled && !!hasValidApiKey && isWithinActiveHours(aiConfig);

    let aiAutoResponseEnabled = true; // Default: IA habilitada para este chat
    // -1 marca "no leído todavía" — el push coalescido de ai_off lo lee bajo demanda.
    let prevUnrespondedCount = -1;
    if (baseEligible) {
      try {
        const chatDoc = await db
          .collection(ACCOUNTS_COLLECTION)
          .doc(accountId)
          .collection('whatsapp_sessions')
          .doc(session.sessionId)
          .collection('chats')
          .doc(contactPhone)
          .get();
        const chatData = chatDoc.data();
        aiAutoResponseEnabled = (chatData?.ai_auto_response as boolean) ?? true;
        prevUnrespondedCount = (chatData?.unresponded_count as number) ?? 0;
      } catch (error) {
        console.warn(`[AI] Error checking ai_auto_response for ${contactPhone}:`, error);
      }
    }
    const aiEligible = baseEligible && aiAutoResponseEnabled;

    // ============================================
    // MEDIA GATE: filtro pre-IA universal (NO depende del discriminador).
    // Si la IA iba a responder pero llegó media que no puede leer, cancelamos
    // el buffer en curso y derivamos a humano. Stickers y GIFs son decorativos
    // (mediaClass='decorative') y no rompen este flujo.
    // ============================================
    if (aiEligible && mediaClass === 'blocked') {
      // La media bloqueada corta la espera de la IA (y apaga su indicador): el
      // chat pasa al humano con los textos que venían en la ráfaga.
      const pendingTexts = aiBuffers.yieldToHuman({ accountId, sessionKey, contactPhone }, 'media bloqueada');

      // +1 por el mensaje multimedia que disparó el gate
      await incrementUnrespondedCount(accountId, session.sessionId, contactPhone, pendingTexts + 1);

      try {
        await db
          .collection(ACCOUNTS_COLLECTION)
          .doc(accountId)
          .collection('whatsapp_sessions')
          .doc(session.sessionId)
          .collection('chats')
          .doc(contactPhone)
          .set(
            { human_attention_at: admin.firestore.FieldValue.serverTimestamp() },
            { merge: true }
          );
      } catch (error) {
        console.error('[MediaGate] Error stamping human_attention_at:', error);
      }

      io.to(accountId).emit('human_attention_required', {
        sessionKey,
        chatId: contactPhone,
        phoneNumber: session.sessionId,
        timestamp: new Date().toISOString(),
        reason: 'blocked_media',
        mediaType: mediaInfo?.type,
      });

      // Push FCM para media bloqueada. No bloqueamos el flujo principal.
      sendHumanAttentionNotification({
        accountId,
        sessionPhone: session.sessionId,
        sessionKey,
        chatId: contactPhone,
        reason: 'blocked_media',
        mediaType: mediaInfo?.type,
      }).catch((err) => console.error('[Notify] blocked_media push falló:', err));

      console.log(
        `[MediaGate] Handoff humano: media bloqueada (${mediaInfo?.type}) para ${contactPhone} ` +
        `(canceló buffer con ${pendingTexts} texto(s))`
      );
      return;
    }

    // --- KEYWORD RULES (respuesta canned inmediata, sólo si hay texto) ---
    if (messageText.trim()) {
      for (const rule of aiConfig.keywordRules) {
        if (messageText.toLowerCase().includes(rule.keyword.toLowerCase())) {
          console.log(`[AI] Keyword rule matched: "${rule.keyword}", sending canned response`);
          await new Promise(r => setTimeout(r, aiConfig.responseDelayMs > 2000 ? 2000 : aiConfig.responseDelayMs));

          let sentBotMsg: any;
          try {
            const content = await buildRuleMessageContent(rule);
            if (content) {
              sentBotMsg = await session.sock.sendMessage(remoteJid, content);
            }
          } catch (error) {
            console.error(`[AI] Error sending media for keyword rule:`, error);
            // Fallback a solo-texto si la descarga del adjunto falló.
            if (rule.response) {
              sentBotMsg = await session.sock.sendMessage(remoteJid, { text: rule.response });
            }
          }

          // Etiqueta 'bot': respuesta automática disparada por keyword del cliente.
          if (sentBotMsg?.key?.id) {
            session.pendingSenders.set(sentBotMsg.key.id, BOT_SENDER);
          }

          return; // IA-canned respondió, no incrementar
        }
      }
    }

    // Si la IA no es elegible (apagada, sin API key, fuera de horario o
    // ai_auto_response off para este chat) → contamos pendiente y salimos.
    if (!aiEligible) {
      console.log(`[AI] No elegible para ${contactPhone} (enabled=${aiConfig.enabled}, hasKey=${!!hasValidApiKey}, inHours=${isWithinActiveHours(aiConfig)}, chatAuto=${aiAutoResponseEnabled})`);

      // ===========================================================
      // PUSH COALESCIDO ai_off
      // Disparamos sólo cuando el usuario apagó la IA explícitamente
      // (sesión o chat). NO empujamos por config (out-of-hours / sin
      // API key) porque eso es silencio intencional o problema admin.
      // Coalescing: notificamos únicamente en la transición 0 → 1 del
      // unresponded_count, así una racha de mensajes seguidos genera
      // un solo aviso. Cuando el humano responde, el contador se
      // resetea a 0 y el siguiente mensaje vuelve a notificar.
      // ===========================================================
      const aiTurnedOff = !aiConfig.enabled || (baseEligible && !aiAutoResponseEnabled);
      if (aiTurnedOff) {
        let prevCount = prevUnrespondedCount;
        // Si arriba no leímos el doc (sesión apagada → baseEligible false),
        // hacemos la lectura ahora — sólo pagamos el read en chats con IA off.
        if (prevCount < 0) {
          try {
            const snap = await db
              .collection(ACCOUNTS_COLLECTION)
              .doc(accountId)
              .collection('whatsapp_sessions')
              .doc(session.sessionId)
              .collection('chats')
              .doc(contactPhone)
              .get();
            prevCount = (snap.data()?.unresponded_count as number) ?? 0;
          } catch (err) {
            console.warn('[Notify] No se pudo leer unresponded_count para ai_off:', err);
            prevCount = -1; // negativo → no empujamos (fallamos cerrado)
          }
        }
        if (prevCount === 0) {
          sendHumanAttentionNotification({
            accountId,
            sessionPhone: session.sessionId,
            sessionKey,
            chatId: contactPhone,
            reason: 'ai_off',
            messagePreview: messageText.trim() || undefined,
            mediaType: mediaInfo?.type,
          }).catch((err) => console.error('[Notify] ai_off push falló:', err));
        }
      }

      await markUnresponded();
      return;
    }

    // IA elegible y sin media bloqueada. Si todavía no hay texto (sticker o
    // GIF solo, o media 'allowed' sin caption) la IA no tiene qué responder.
    if (!messageText.trim()) {
      await markUnresponded();
      return;
    }

    // ============================================
    // MESSAGE BUFFERING: Wait for more messages before processing
    // ============================================
    // Espera de la IA ("esperando…"): junta la ráfaga del cliente y dispara una
    // sola respuesta tras el delay. Las carreras (buffers huérfanos, doble
    // conteo, esperar a quien escribe) viven y se testean en aiBuffer.ts.
    // `fire` se arma con el contexto de ESTE mensaje, el último de la ráfaga.
    aiBuffers.push(
      { accountId, sessionKey, contactPhone },
      messageText,
      aiConfig.responseDelayMs,
      async (messages) => {
        // La sesión viva al disparar, no la capturada acá: tras una reconexión
        // la de este closure tiene el socket muerto y la respuesta no saldría.
        const liveSession = sessions.get(sessionKey);
        if (!liveSession?.sessionId) {
          console.warn(`[Buffer] La sesión ${sessionKey} ya no existe; sin respuesta de IA para ${contactPhone}`);
          emitAiState(accountId, sessionKey, contactPhone, 'idle');
          return;
        }
        // El número cambió durante la espera y este socket quedó como línea
        // anterior: nunca responde (contestaría desde el número viejo). Lo que
        // juntó queda pendiente para el humano, que contesta desde el nuevo.
        if (liveSession.role !== 'primary') {
          emitAiState(accountId, sessionKey, contactPhone, 'idle');
          await incrementUnrespondedCount(accountId, liveSession.sessionId, contactPhone, messages.length);
          return;
        }
        console.log(`[Buffer] Timeout expired for ${contactPhone}, processing ${messages.length} message(s)`);
        // Emite 'thinking', 'responding' e 'idle' internamente.
        await processMessageBuffer(
          sessionKey,
          accountId,
          liveSession,
          remoteJid,
          contactPhone,
          aiConfig,
          messages,
        );
      },
    );
}

// Cancelación explícita desde la app (cerrar la pantalla del QR, o /cancel-session).
// Delega en `retireSession` para no reimplementar el teardown: lo importante es
// que además DESARMA los timers, que antes quedaban vivos y hacían que una
// sesión cancelada intentara reconectarse un rato más.
async function cancelSession(sessionKey: string) {
  const session = sessions.get(sessionKey);
  if (!session) {
    console.log(`[cancelSession] Session not found: ${sessionKey}`);
    return false;
  }

  const accountId = session.accountId;
  await retireSession(sessionKey, 'cancelled_by_user', { wipeAuth: true });
  io.to(accountId).emit('session_cancelled', { sessionKey });
  return true;
}

/**
 * Common logic to send a message via Baileys, reused by HTTP and Socket handlers.
 *
 * `senderUid` debe venir del middleware/handshake (req.auth.uid o
 * socket.data.uid). Lo usamos para resolver el primer nombre del operador
 * que respondió (etiqueta visible en cada mensaje saliente).
 */
async function performSendMessage(
  { to, text, imageUrl, documentUrl, documentName, videoUrl, audioUrl, mimetype, isPtt, cleanupAfterSend, sessionKey, accountId, quotedMessageId, quotedText, quotedFromMe, tempId }: any,
  senderUid: string,
) {
  const session = sessions.get(sessionKey);
  // `role`: una línea anterior (tras un cambio de número) sólo recibe. Su
  // sessionKey nunca llega a la app, pero si llegara no puede enviar.
  if (!session?.isReady || !session?.sessionId || session.role !== 'primary') {
    throw new Error('Session not ready');
  }
  // El sessionKey viaja en el payload: tiene que ser de la cuenta de quien
  // envía. Sin esto, alguien de otra cuenta que conociera el sessionKey podía
  // mandar mensajes por un WhatsApp ajeno (y apagarle la IA con la línea de abajo).
  if (session.accountId !== accountId) {
    throw new Error('Unauthorized session');
  }

  // El humano va a responder: la IA cede YA, al pedirse el envío, no cuando
  // vuelva el eco. Esa ventana (descarga del adjunto + ≥100 ms del buffer de
  // Baileys + tres escrituras a Firestore) era donde la IA alcanzaba a
  // contestar encima del humano. Antes de cualquier await, a propósito.
  const chatPhone = to.includes('@') ? extractPhoneNumber(to) : to;
  const droppedBurst = aiBuffers.yieldToHuman(
    { accountId, sessionKey, contactPhone: chatPhone },
    'envío desde el CRM',
  );

  try {
    return await sendAsHuman(session, senderUid, {
      to, text, imageUrl, documentUrl, documentName, videoUrl, audioUrl, mimetype, isPtt,
      cleanupAfterSend, accountId, quotedMessageId, quotedText, quotedFromMe, tempId,
    });
  } catch (error) {
    // No salió: la ráfaga que la IA soltó por este humano quedaría sin
    // respuesta y sin contar. La dejamos pendiente para que alguien la vea.
    if (droppedBurst > 0) {
      incrementUnrespondedCount(accountId, session.sessionId, chatPhone, droppedBurst).catch((e) =>
        console.error('[performSendMessage] No se pudo contar la ráfaga soltada:', e),
      );
    }
    throw error;
  }
}

// El JID por el que se le escribe a un chat: el `remoteJid` guardado en su
// doc (puede ser un LID o la variante 521/52 que WhatsApp considera buena), y
// si no hay, el número tal cual.
async function resolveChatJid(session: SessionData, accountId: string, to: string): Promise<string> {
  let jid = to.includes('@') ? to : `${to}@s.whatsapp.net`;
  try {
    const chatDoc = await db
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .doc(session.sessionId!)
      .collection('chats')
      .doc(to)
      .get();
    if (chatDoc.exists && chatDoc.data()?.remoteJid) {
      jid = chatDoc.data()!.remoteJid;
    }
  } catch (error) {
    console.warn(`[performSendMessage] Error retrieving chat document:`, error);
  }
  return jid;
}

// Texto de un remitente automático (el goteo de seguimientos). Mismo contrato
// que sendAsHuman: la etiqueta va ANTES de enviar, con el id que generó quien
// llama, para que el eco se guarde con ella y quien llama pueda reconocerlo.
async function sendTextAs(session: SessionData, to: string, text: string, sender: SenderInfo, messageId: string) {
  if (!session.isReady || !session.sock || session.role !== 'primary') throw new Error('WhatsApp no está conectado');
  const jid = await resolveChatJid(session, session.accountId, to);
  session.pendingSenders.set(messageId, sender);
  try {
    await session.sock.sendMessage(jid, { text }, { messageId });
  } catch (error) {
    session.pendingSenders.delete(messageId);
    throw error;
  }
}

// El envío en sí: arma el contenido y lo manda etiquetado como humano.
async function sendAsHuman(
  session: SessionData,
  senderUid: string,
  { to, text, imageUrl, documentUrl, documentName, videoUrl, audioUrl, mimetype, isPtt, cleanupAfterSend, accountId, quotedMessageId, quotedText, quotedFromMe, tempId }: any,
) {
  const jid = await resolveChatJid(session, accountId, to);

  // Reply: si el frontend mandó un quotedMessageId, construimos el stub
  // mínimo que Baileys necesita para que WhatsApp renderice la cita.
  // No necesitamos el mensaje original completo — alcanza con el stanzaId
  // y un placeholder de texto (WhatsApp resuelve el contenido por id en
  // el dispositivo del cliente).
  const sendOptions: any = {};
  if (quotedMessageId) {
    sendOptions.quoted = {
      key: {
        remoteJid: jid,
        id: quotedMessageId,
        fromMe: !!quotedFromMe,
      },
      message: { conversation: typeof quotedText === 'string' ? quotedText : '' },
    };
  }

  // Armamos el contenido Baileys según qué adjunto llegó. Prioridad:
  // documento > video > audio > imagen > texto (un mensaje lleva un solo
  // adjunto; el composer lo garantiza). El `text` viaja como caption del
  // adjunto (excepto audio, que en WhatsApp no lleva caption). `tempMediaUrl`
  // guarda la URL del temporal subido por el composer para limpiarla al final.
  const caption = text || undefined;
  let content: any;
  let tempMediaUrl: string | null = null;

  if (documentUrl) {
    content = {
      document: await fetchToBuffer(documentUrl, 'document'),
      mimetype: mimetype || 'application/octet-stream',
      fileName: documentName || 'documento',
      caption,
    };
    tempMediaUrl = documentUrl;
  } else if (videoUrl) {
    const video = await fetchToBuffer(videoUrl, 'video');
    content = {
      video,
      mimetype: mimetype || 'video/mp4',
      caption,
      // Baileys no mide los videos: ancho, alto y duración los ponemos
      // nosotros. Ver src/utils/videoProbe.ts.
      ...(await probeVideo(video)),
    };
    tempMediaUrl = videoUrl;
  } else if (audioUrl) {
    content = {
      audio: await fetchToBuffer(audioUrl, 'audio'),
      mimetype: mimetype || 'audio/mp4',
      ptt: !!isPtt,
    };
    tempMediaUrl = audioUrl;
  } else if (imageUrl) {
    content = {
      image: await fetchToBuffer(imageUrl, 'image'),
      caption,
    };
    tempMediaUrl = imageUrl;
  } else {
    content = { text };
  }

  // La etiqueta de quién envía va ANTES de mandar, con un id generado por
  // nosotros. El eco (messages.upsert) la necesita dos veces: para guardar el
  // doc con senderUid (saveMessageToFirestore sólo espera ~60 ms) y para saber
  // que este envío ya hizo ceder a la IA. Resolverla después del envío metía
  // en esa carrera una lectura de users/{uid} con el cache frío: si perdía, el
  // mensaje del operador quedaba como "WhatsApp", sin senderUid, y la guarda
  // de choque del cliente lo tomaba por un compañero.
  //
  // El tempId de la burbuja local viaja en la misma etiqueta y queda en el doc
  // como `clientTempId`: con él la app reconoce su mensaje aunque el ack se
  // haya perdido, en vez de marcarlo "no se envió" con el mensaje ya afuera.
  const senderInfo = await resolveHumanSender(senderUid);
  const clientTempId = validTempId(tempId);
  const messageId = generateMessageIDV2(session.sock.user?.id);
  session.pendingSenders.set(messageId, clientTempId ? { ...senderInfo, tempId: clientTempId } : senderInfo);

  let message;
  try {
    message = await session.sock.sendMessage(jid, content, { ...sendOptions, messageId });
  } catch (error) {
    session.pendingSenders.delete(messageId);
    throw error;
  }

  // Limpieza del temporal sólo si el cliente lo pidió (envíos one-off del
  // composer). Las quick responses NO pasan el flag: sus imágenes son
  // plantillas reutilizables que deben persistir. Best-effort, no bloquea.
  if (cleanupAfterSend && tempMediaUrl) {
    void deleteTempStorageObject(tempMediaUrl);
  }

  return {
    success: true,
    messageId: message?.key?.id ?? messageId,
    timestamp: new Date().toISOString(),
  };
}

// REST API endpoint to start a new session
// Ids de doc de sesión y números: sólo dígitos. Además de validar, impide que
// un valor con puntos se cuele como ruta de campo en `previous_lines.{tel}`.
const SESSION_ID_RE = /^\d{6,20}$/;

// El owner de la cuenta (no un miembro del equipo).
async function isAccountOwner(uid: string, accountId: string): Promise<boolean> {
  const data = (await db.collection('users').doc(uid).get()).data();
  return data?.role === 'owner' && data?.ownedAccountId === accountId;
}

app.post('/start-session', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, intoSessionId, allowNumberChange, keepPrevious } = req.body;
    console.log('[/start-session] POST recibido con accountId:', accountId);

    if (!accountId) {
      console.error('[/start-session] Error: Missing accountId');
      return res.status(400).json({ error: 'Missing accountId in request body' });
    }

    // Re-vincular una tarjeta o cambiarle el número: la intención viaja con la
    // sesión hasta que conecte, y ahí se decide a qué doc escribe (ver
    // services/sessionTarget.ts). Sin intención, es "Agregar número".
    let linkIntent: LinkIntent | undefined;
    if (intoSessionId !== undefined) {
      if (typeof intoSessionId !== 'string' || !SESSION_ID_RE.test(intoSessionId)) {
        return res.status(400).json({ error: 'intoSessionId inválido' });
      }
      const wantsChange = allowNumberChange === true;
      if (wantsChange && !(await isAccountOwner(req.auth!.uid, accountId))) {
        return res.status(403).json({ error: 'Sólo el owner puede cambiar el número de una sesión' });
      }
      const target = await db
        .collection(ACCOUNTS_COLLECTION)
        .doc(accountId)
        .collection('whatsapp_sessions')
        .doc(intoSessionId)
        .get();
      if (!target.exists) {
        return res.status(404).json({ error: 'La sesión no existe' });
      }
      if (target.data()?.deleting_at) {
        return res.status(409).json({ error: 'Esa sesión se está eliminando', reason: 'deleting' });
      }
      linkIntent = {
        intoSessionId,
        allowNumberChange: wantsChange,
        keepPrevious: wantsChange && keepPrevious === true,
        expectedPhone: (target.data()?.phone_number as string | undefined) ?? intoSessionId,
      };
    }

    const sessionKey = randomUUID();
    console.log('[/start-session] Nuevo sessionKey generado:', sessionKey, linkIntent ? `(intent: ${JSON.stringify(linkIntent)})` : '');

    await startSession(sessionKey, accountId, linkIntent);

    console.log('[/start-session] startSession completado, enviando sessionKey al cliente');
    res.json({ sessionKey });
  } catch (error) {
    console.error('[/start-session] Error:', error);
    res.status(500).json({ error: 'Failed to start session' });
  }
});

// Desconectar la línea anterior que quedó recibiendo tras un cambio de número.
// Cierra su sesión en WhatsApp (sale de "Dispositivos vinculados") y deja la
// línea en `disconnected`: con la sesión fuera del Map nadie más la escribiría.
app.post('/sessions/previous-line/disconnect', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, sessionId, phone } = req.body;
    if (!accountId || !SESSION_ID_RE.test(String(sessionId)) || !SESSION_ID_RE.test(String(phone))) {
      return res.status(400).json({ error: 'Faltan accountId, sessionId o phone' });
    }
    if (!(await isAccountOwner(req.auth!.uid, accountId))) {
      return res.status(403).json({ error: 'Sólo el owner puede desconectar un número' });
    }

    const line = [...sessions.entries()].find(
      ([, s]) => s.accountId === accountId && s.sessionId === sessionId && s.role === 'previous' && s.linkedPhone === phone,
    );
    if (line) await logoutAndForget(line[0], 'previous_line_disconnected_by_owner');

    await db
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .doc(sessionId)
      .update({
        [`previous_lines.${phone}.status`]: 'disconnected',
        [`previous_lines.${phone}.last_sync`]: admin.firestore.Timestamp.now(),
        [`previous_lines.${phone}.disconnect_reason`]: 'disconnected_by_owner',
      });

    console.log(`[/sessions/previous-line/disconnect] ${sessionId}: línea anterior ${phone} desconectada por el owner`);
    res.json({ success: true });
  } catch (error) {
    console.error('[/sessions/previous-line/disconnect] Error:', error);
    res.status(500).json({ error: 'No se pudo desconectar el número anterior' });
  }
});

// Eliminar una sesión con todo lo suyo: chats, mensajes, media, internos,
// configuración, permisos del equipo y sus credenciales. Sólo el owner.
// Responde 202: el corte (sockets, logout ante WhatsApp, IA) ya ocurrió, y la
// purga corre en segundo plano sobre la lápida. Ver services/sessionDeletion.ts.
app.post('/sessions/delete', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, sessionId } = req.body;
    if (!accountId || !SESSION_ID_RE.test(String(sessionId))) {
      return res.status(400).json({ error: 'Faltan accountId o sessionId' });
    }
    if (!(await isAccountOwner(req.auth!.uid, accountId))) {
      return res.status(403).json({ error: 'Sólo el owner puede eliminar una sesión' });
    }
    // Respuestas rápidas compartidas con otras líneas: por defecto se quedan en
    // ellas. Sólo un 'delete' explícito las borra también allá (las apps viejas
    // no mandan el campo).
    const quickResponses = req.body.quickResponses === 'delete' ? 'delete' : 'keep';

    const result = await requestSessionDeletion(accountId, sessionId, req.auth!.uid, quickResponses);
    if (result === 'missing') {
      return res.status(404).json({ error: 'La sesión no existe' });
    }
    res.status(202).json({ success: true, ...result });
  } catch (error) {
    console.error('[/sessions/delete] Error:', error);
    res.status(500).json({ error: 'No se pudo eliminar la sesión' });
  }
});

// Respuestas rápidas compartidas entre líneas. Sólo el owner: el cambio toca a
// varias líneas a la vez. Con `dryRun` devuelve el plan (qué se junta, qué se
// repite, cuántos dispositivos no lo verán) sin escribir nada. Ver
// services/quickResponseCatalogService.ts.
app.post('/quick-responses/share', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, fromSessionId, sessionIds, dryRun } = req.body || {};
    if (
      !SESSION_ID_RE.test(String(fromSessionId)) ||
      !Array.isArray(sessionIds) ||
      sessionIds.length === 0 ||
      sessionIds.length > 20 ||
      !sessionIds.every((id: unknown) => SESSION_ID_RE.test(String(id)))
    ) {
      return res.status(400).json({ error: 'Faltan fromSessionId o sessionIds' });
    }
    if (!(await isAccountOwner(req.auth!.uid, accountId))) {
      return res.status(403).json({ error: 'Sólo el owner comparte respuestas rápidas entre líneas' });
    }
    const result = await shareQuickResponses({
      accountId,
      fromSessionId: String(fromSessionId),
      sessionIds: sessionIds.map(String),
      byUid: req.auth!.uid,
      dryRun: dryRun === true,
    });
    res.status(result.ok ? 200 : 409).json(result);
  } catch (error) {
    console.error('[/quick-responses/share] Error:', error);
    res.status(500).json({ error: 'No se pudieron compartir las respuestas rápidas' });
  }
});

app.post('/quick-responses/unshare', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, sessionId } = req.body || {};
    if (!SESSION_ID_RE.test(String(sessionId))) {
      return res.status(400).json({ error: 'Falta sessionId' });
    }
    if (!(await isAccountOwner(req.auth!.uid, accountId))) {
      return res.status(403).json({ error: 'Sólo el owner deja de compartir respuestas rápidas' });
    }
    const result = await unshareQuickResponses({ accountId, sessionId: String(sessionId), byUid: req.auth!.uid });
    res.status(result.ok ? 200 : 409).json(result);
  } catch (error) {
    console.error('[/quick-responses/unshare] Error:', error);
    res.status(500).json({ error: 'No se pudo dejar de compartir' });
  }
});

// REST API endpoint to cancel a session
app.post('/cancel-session', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, sessionKey } = req.body;
    console.log('[/cancel-session] POST recibido con sessionKey:', sessionKey);

    if (!sessionKey || !accountId) {
      return res.status(400).json({ error: 'Missing sessionKey or accountId' });
    }

    const session = sessions.get(sessionKey);
    if (!session) {
      return res.status(404).json({ error: 'Session not found' });
    }

    if (session.accountId !== accountId) {
      return res.status(403).json({ error: 'Unauthorized' });
    }

    const success = await cancelSession(sessionKey);
    res.json({ success });
  } catch (error) {
    console.error('[/cancel-session] Error:', error);
    res.status(500).json({ error: 'Failed to cancel session' });
  }
});

// REST API endpoint to send messages (now uses common logic)
app.post('/send-message', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const uid = req.auth!.uid;
    const result = await sendDedupe.run(sendDedupeKey(uid, req.body?.tempId), () =>
      performSendMessage(req.body, uid),
    );
    res.json(result);
  } catch (error) {
    console.error('Error sending message (HTTP):', error);
    res.status(500).json({
      error: 'Failed to send message',
      details: (error as any).message,
    });
  }
});

// ---------------------------------------------------------------------------
// Verificar un número antes de abrir un chat con alguien que nunca escribió.
//
// Sin esta verificación hay dos fallas silenciosas, y las dos terminan con el
// operador esperando una respuesta que nunca va a llegar:
//
//   1. Número sin WhatsApp: el envío se acepta, el eco vuelve y se crea el
//      chat doc con el mensaje adentro, palomita ✓ incluida. Todo parece bien.
//   2. México/Argentina: si mandamos a la variante equivocada ('52' vs '521'),
//      el eco vuelve con el JID que WhatsApp considera bueno y el mensaje se
//      guarda en OTRO chat doc del que la app está mostrando.
//
// Ninguna de las dos se arregla con una tabla de prefijos más lista. Se
// arreglan preguntándole a WhatsApp: `onWhatsApp` devuelve el JID canónico y
// filtra los que no existen. Mismo principio que `resolveWaVersion()` — no
// adivinamos, preguntamos.
// ---------------------------------------------------------------------------

// Consultar números en masa es la firma de un spammer y WhatsApp banea cuentas
// por eso. Este endpoint se dispara SÓLO con acción explícita del operador
// (nunca por tecla), y aun así lo topamos: si alguien automatiza sobre él, el
// costo lo paga la cuenta de WhatsApp del cliente, no la nuestra.
const RESOLVE_CONTACT_LIMIT = 20;
const RESOLVE_CONTACT_WINDOW_MS = 60_000;
const RESOLVE_CONTACT_TIMEOUT_MS = 15_000;
const resolveContactHits = new Map<string, number[]>();

function hitResolveContactLimit(sessionKey: string): boolean {
  const now = Date.now();
  const hits = (resolveContactHits.get(sessionKey) ?? []).filter(
    t => now - t < RESOLVE_CONTACT_WINDOW_MS,
  );
  resolveContactHits.set(sessionKey, hits);
  if (hits.length >= RESOLVE_CONTACT_LIMIT) return true;
  hits.push(now);
  return false;
}

app.post('/resolve-contact', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, sessionKey, phone } = req.body;
    if (!sessionKey || !phone) {
      return res.status(400).json({ error: 'Missing sessionKey or phone' });
    }

    const session = sessions.get(sessionKey);
    if (!session || session.accountId !== accountId) {
      return res.status(403).json({ error: 'Unauthorized' });
    }
    if (!session.isReady || !session.sock || !session.sessionId) {
      return res.status(503).json({ error: 'session_not_ready' });
    }

    const digits = String(phone).replace(/\D/g, '');
    if (digits.length < 6 || digits.length > 15) {
      return res.status(400).json({ error: 'invalid_phone' });
    }

    let canonicalId: string;
    let jid: string;
    if (session.provider === 'cloud_api') {
      // La API oficial no tiene cómo preguntar si un número tiene WhatsApp (Meta
      // retiró `/contacts`), ni hace falta cuidarse del baneo por consultas en
      // masa: no se consulta nada. Se abre con el número tecleado y, si no
      // existe, Meta lo dice al enviar (estado `failed` en la burbuja). El 52/521
      // lo cubre la búsqueda del hermano de abajo, igual que en Baileys.
      canonicalId = digits;
      jid = `${digits}@s.whatsapp.net`;
    } else {
      if (hitResolveContactLimit(sessionKey)) {
        console.warn(`[/resolve-contact] Rate limit alcanzado en sesión ${sessionKey}`);
        return res.status(429).json({ error: 'rate_limited' });
      }

      // `onWhatsApp` es variádico: preguntamos por todas las variantes del número
      // en UNA sola consulta USync y nos quedamos con la que exista. Así el
      // '521' mexicano y el '549' argentino dejan de ser una decisión nuestra.
      const candidates = waNumberCandidates(digits);
      let results: Array<{ jid: string; exists: boolean }> | undefined;
      let timeoutTimer: NodeJS.Timeout | undefined;
      try {
        // Con techo de tiempo: `onWhatsApp` puede quedarse colgado si el socket
        // está a medio morir, y un request eterno deja al operador mirando un
        // spinner. La consulta que pierde la carrera NO queda como unhandled
        // rejection: `race` le dejó su handler puesto aunque ya haya settleado.
        results = await Promise.race([
          session.sock.onWhatsApp(...candidates.map(c => `+${c}`)),
          new Promise<never>((_, reject) => {
            timeoutTimer = setTimeout(
              () => reject(new Error('timeout')),
              RESOLVE_CONTACT_TIMEOUT_MS,
            );
          }),
        ]);
      } catch (err) {
        console.warn(`[/resolve-contact] onWhatsApp falló para ${digits}:`, (err as Error).message);
        return res.status(502).json({ error: 'lookup_failed' });
      } finally {
        if (timeoutTimer) clearTimeout(timeoutTimer);
      }

      const hit = (results ?? []).find(r => r?.exists && r?.jid);
      if (!hit) {
        console.log(`[/resolve-contact] ${digits} no tiene WhatsApp (probadas: ${candidates.join(', ')})`);
        return res.json({ exists: false });
      }

      // El id del chat sale del JID que devolvió WhatsApp, no del que tecleó el
      // operador: es el mismo que usará `saveMessageToFirestore` al guardar el
      // eco del saliente, así que la app y Firestore no pueden desincronizarse.
      canonicalId = extractPhoneNumber(hit.jid);
      jid = hit.jid;
    }

    // ¿Ya hablábamos con este número? Miramos también el id hermano (52/521):
    // un contacto viejo puede estar guardado bajo la otra forma, y abrir el
    // canónico le partiría el historial en dos. Si existe el hermano, ganamos
    // ese id — `performSendMessage` lee el `remoteJid` guardado en ese doc, así
    // que el envío sigue saliendo por donde ya salía.
    let chatId = canonicalId;
    let hasHistory = false;
    let contactName: string | null = null;

    for (const candidate of waNumberCandidates(canonicalId)) {
      const snap = await db
        .collection(ACCOUNTS_COLLECTION)
        .doc(accountId)
        .collection('whatsapp_sessions')
        .doc(session.sessionId)
        .collection('chats')
        .doc(candidate)
        .get();
      if (snap.exists) {
        chatId = candidate;
        hasHistory = true;
        contactName = (snap.get('contactName') as string | undefined) ?? null;
        break;
      }
    }

    // Sin historial previo, el nombre de agenda le da un encabezado decente al
    // chat nuevo (cero reads extra).
    if (!contactName) contactName = lookupAgendaName(session.contactNames, chatId) ?? null;

    console.log(
      `[/resolve-contact] ${digits} → ${jid} (chatId=${chatId}, historial=${hasHistory})`,
    );
    res.json({ exists: true, chatId, jid, hasHistory, contactName });
  } catch (error) {
    console.error('[/resolve-contact] Error:', error);
    res.status(500).json({ error: 'Failed to resolve contact' });
  }
});

// REST API endpoint to generate AI response (bypass discriminator)
// Used when operator wants AI to generate a response for approval before sending
app.post('/generate-ai-response', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { chatPhone, sessionKey, accountId } = req.body;

    if (!chatPhone || !sessionKey || !accountId) {
      return res.status(400).json({ error: 'Missing chatPhone, sessionKey, or accountId' });
    }

    // Instrucción puntual opcional del operador (modo copiloto). Vacío =
    // comportamiento clásico. Cap defensivo de longitud para no inflar el prompt.
    const operatorInstruction = String(req.body.operatorInstruction || '').trim().slice(0, 500);

    // Find active session
    const sessionData = sessions.get(sessionKey);
    if (!sessionData) {
      return res.status(404).json({ error: 'Session not found' });
    }

    const phoneNumber = sessionData.sessionId!;

    // Load AI config
    const aiConfig = await getAIConfig(sessionData, accountId);
    const provider: 'gemini' | 'openai' | 'deepseek' = (aiConfig.provider || 'gemini') as 'gemini' | 'openai' | 'deepseek';
    const hasValidApiKey = provider === 'openai'
      ? aiConfig.openaiApiKey
      : provider === 'deepseek'
      ? aiConfig.deepseekApiKey
      : aiConfig.apiKey;
    // Generación manual = modo copiloto: el operador autenticado pide una
    // sugerencia. NO depende de `ai_enabled` (master switch del auto-responder).
    // Solo exigimos credenciales del provider activo, porque sin ellas no hay
    // a quién pedirle la respuesta.
    if (!hasValidApiKey) {
      return res.status(400).json({ error: 'AI credentials not configured for this session' });
    }

    // Fetch last 20 messages from chat
    const messagesRef = db
      .collection(ACCOUNTS_COLLECTION).doc(accountId)
      .collection('whatsapp_sessions').doc(phoneNumber)
      .collection('chats').doc(chatPhone)
      .collection('messages')
      .orderBy('timestamp', 'desc')
      .limit(20);

    const snapshot = await messagesRef.get();
    const rawDocs = snapshot.docs.reverse().map(d => d.data());
    const timezone = getSessionTimezone(aiConfig);
    const history = normalizeHistory(rawDocs, timezone);

    // El history ya incluye el último mensaje del cliente al final; no
    // hace falta extraerlo aparte. `generateAIResponse` lo trata como el
    // turn user actual y responde como model.
    //
    // throwOnError + timeoutMs: SOLO el modo manual (copiloto). Así el operador
    // recibe un error tipado si algo falla, sin afectar al auto-responder.
    // `throwOnError` hace que una respuesta truncada llegue como AiError
    // ('truncated') en vez de volcar media frase al composer del operador.
    const startedAt = Date.now();
    const { text: suggestedText } = await generateAIResponse(
      aiConfig.apiKey,
      aiConfig.systemPrompt,
      history,
      aiConfig.model,
      provider,
      aiConfig.openaiApiKey,
      aiConfig.deepseekApiKey,
      timezone,
      operatorInstruction,
      { throwOnError: true, timeoutMs: 25000 }
    );
    console.log(
      `[/generate-ai-response] provider=${provider} model=${aiConfig.model} historyLen=${history.length} latencyMs=${Date.now() - startedAt}`
    );

    res.json({ suggestedText });
  } catch (error) {
    // AiError tipado → status + code para que el frontend muestre el mensaje
    // correcto. Cualquier otro error cae al 500 genérico.
    if (error instanceof AiError) {
      const status = AI_ERROR_HTTP[error.code] ?? 502;
      console.warn(`[/generate-ai-response] AiError code=${error.code} status=${status} msg=${error.message}`);
      return res.status(status).json({ error: error.message, code: error.code });
    }
    console.error('Error generating AI response:', error);
    res.status(500).json({
      error: 'Failed to generate response',
      details: (error as any).message,
    });
  }
});

// Un mensaje del número anterior (anterior al último cambio, o llegado por la
// línea anterior) no es de la cuenta que hoy manda. WhatsApp descarta en
// silencio editarlo, borrarlo para todos o reaccionarle, pero nuestro eco sí
// registraría la acción: un "eliminar para todos" borraría el doc mientras el
// cliente lo conserva. La guarda vive acá porque las apps ya instaladas no
// traen la restricción de la UI. Sólo lee el doc en sesiones que cambiaron de número.
async function isPreviousNumberMessage(session: SessionData, chatPhone: string, messageId: string): Promise<boolean> {
  if (!session.numberChangedAt || !session.sessionId) return false;
  const snap = await db
    .collection(ACCOUNTS_COLLECTION)
    .doc(session.accountId)
    .collection('whatsapp_sessions')
    .doc(session.sessionId)
    .collection('chats')
    .doc(chatPhone)
    .collection('messages')
    .doc(messageId)
    .get();
  const data = snap.data();
  if (!data) return false;
  if (data.previousNumber) return true;
  const sentAt = data.timestamp?.toMillis?.();
  return typeof sentAt === 'number' && sentAt < session.numberChangedAt;
}

const PREVIOUS_NUMBER_CONFLICT = {
  error: 'previous_number',
  message: 'Ese mensaje es del número anterior: desde el número nuevo no se puede modificar.',
};

// REST API endpoint to edit a message
app.post('/edit-message', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { messageId, chatPhone, newText, sessionKey, accountId } = req.body;

    if (!messageId || !chatPhone || !newText || !sessionKey || !accountId) {
      return res.status(400).json({ error: 'Missing required fields: messageId, chatPhone, newText, sessionKey, accountId' });
    }

    const session = sessions.get(sessionKey);
    if (!session?.isReady || !session?.sessionId) {
      return res.status(503).json({ error: 'Session not ready' });
    }

    if (session.provider === 'cloud_api') {
      return res.status(409).json({
        error: 'cloud_api_unsupported',
        message: 'La API Oficial de Meta no permite editar mensajes ya enviados.',
      });
    }

    if (await isPreviousNumberMessage(session, chatPhone, messageId)) {
      return res.status(409).json(PREVIOUS_NUMBER_CONFLICT);
    }

    // Get the remoteJid from the chat document
    let jid = chatPhone.includes('@') ? chatPhone : `${chatPhone}@s.whatsapp.net`;
    try {
      const chatDocRef = db
        .collection(ACCOUNTS_COLLECTION)
        .doc(accountId)
        .collection('whatsapp_sessions')
        .doc(session.sessionId)
        .collection('chats')
        .doc(chatPhone);

      const chatDoc = await chatDocRef.get();
      if (chatDoc.exists && chatDoc.data()?.remoteJid) {
        jid = chatDoc.data()!.remoteJid;
        console.log(`[/edit-message] Using stored remoteJid: ${jid}`);
      }
    } catch (error) {
      console.warn(`[/edit-message] Error retrieving chat document:`, error);
    }

    // Construct messageKey for Baileys
    const messageKey = {
      remoteJid: jid,
      id: messageId,
      fromMe: true
    };

    console.log(`[/edit-message] Editing message ${messageId} in chat ${chatPhone} with new text: ${newText}`);

    // Edit the message via Baileys
    await session.sock.sendMessage(jid, {
      text: newText,
      edit: messageKey
    });

    console.log(`[/edit-message] Message ${messageId} edited successfully`);

    res.json({
      success: true,
      messageId: messageId,
      timestamp: new Date().toISOString(),
    });
  } catch (error) {
    console.error('[/edit-message] Error:', error);
    res.status(500).json({
      error: 'Failed to edit message',
      details: (error as any).message,
    });
  }
});

// REST API endpoint to delete a message
app.post('/delete-message', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { messageId, chatPhone, sessionKey, accountId } = req.body;

    if (!messageId || !chatPhone || !sessionKey || !accountId) {
      return res.status(400).json({ error: 'Missing required fields: messageId, chatPhone, sessionKey, accountId' });
    }

    const session = sessions.get(sessionKey);
    if (!session?.isReady || !session?.sessionId) {
      return res.status(503).json({ error: 'Session not ready' });
    }

    if (session.provider === 'cloud_api') {
      return res.status(409).json({
        error: 'cloud_api_unsupported',
        message: 'La API Oficial de Meta no permite eliminar mensajes para todos una vez enviados.',
      });
    }

    if (await isPreviousNumberMessage(session, chatPhone, messageId)) {
      return res.status(409).json(PREVIOUS_NUMBER_CONFLICT);
    }

    // Get the remoteJid from the chat document
    let jid = chatPhone.includes('@') ? chatPhone : `${chatPhone}@s.whatsapp.net`;
    try {
      const chatDocRef = db
        .collection(ACCOUNTS_COLLECTION)
        .doc(accountId)
        .collection('whatsapp_sessions')
        .doc(session.sessionId)
        .collection('chats')
        .doc(chatPhone);

      const chatDoc = await chatDocRef.get();
      if (chatDoc.exists && chatDoc.data()?.remoteJid) {
        jid = chatDoc.data()!.remoteJid;
        console.log(`[/delete-message] Using stored remoteJid: ${jid}`);
      }
    } catch (error) {
      console.warn(`[/delete-message] Error retrieving chat document:`, error);
    }

    // Construct messageKey for Baileys
    const messageKey = {
      remoteJid: jid,
      id: messageId,
      fromMe: true
    };

    console.log(`[/delete-message] Deleting message ${messageId} from chat ${chatPhone}`);

    // Delete the message via Baileys (for everyone)
    await session.sock.sendMessage(jid, {
      delete: messageKey
    });

    console.log(`[/delete-message] Message ${messageId} deleted successfully`);

    res.json({
      success: true,
      messageId: messageId,
      timestamp: new Date().toISOString(),
    });
  } catch (error) {
    console.error('[/delete-message] Error:', error);
    res.status(500).json({
      error: 'Failed to delete message',
      details: (error as any).message,
    });
  }
});

// ============================================
// META WHATSAPP CLOUD API — WEBHOOK & ENDPOINTS
// ============================================

// Verificación del Webhook de Meta (público: lo invoca Meta al configurar la URL).
app.get('/webhook/meta', (req, res) => {
  const mode = req.query['hub.mode'];
  const token = req.query['hub.verify_token'];
  const challenge = req.query['hub.challenge'];

  if (mode === 'subscribe' && token === getMetaWebhookVerifyToken()) {
    console.log('[CloudAPI Webhook] ✅ Verificación exitosa de Meta');
    return res.status(200).send(String(challenge ?? ''));
  }

  console.warn('[CloudAPI Webhook] ❌ Verificación rechazada (token inválido)');
  return res.status(403).send('Forbidden');
});

// Recepción de eventos del Webhook de Meta (mensajes entrantes y estados de entrega).
// `verify` guarda el cuerpo crudo: la firma de Meta se calcula sobre esos bytes,
// y re-serializar el JSON ya parseado no da los mismos.
const metaWebhookJson = express.json({
  limit: '10mb',
  verify: (req, _res, buf) => { (req as any).rawBody = buf; },
});

app.post('/webhook/meta', metaWebhookJson, (req, res) => {
  // Respondemos 200 de inmediato para que Meta no dé timeout ni reintente en ráfaga.
  // La firma se verifica al procesar, por sesión: cada cliente trae su propia
  // app de Meta y cada app firma con su propia clave.
  res.status(200).send('EVENT_RECEIVED');
  handleMetaWebhookPayload(req.body, {
    rawBody: (req as any).rawBody,
    signature: req.get('x-hub-signature-256'),
  }).catch((err) => {
    console.error('[CloudAPI Webhook] Error procesando evento:', err);
  });
});

// Vincular o actualizar un número de WhatsApp Cloud API (incluyendo número de prueba de Meta).
app.post('/sessions/cloud-api/connect', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, phoneNumberId, wabaId, accessToken, appSecret, alias, intoSessionId } = req.body || {};
    if (!accountId || !phoneNumberId || !wabaId || !accessToken) {
      return res.status(400).json({
        error: 'Faltan campos requeridos: accountId, phoneNumberId, wabaId, accessToken',
      });
    }
    // "Actualizar credenciales" de una sesión: las credenciales tienen que ser
    // de ESE número (ver decideCloudApiTarget).
    if (intoSessionId !== undefined && (typeof intoSessionId !== 'string' || !SESSION_ID_RE.test(intoSessionId))) {
      return res.status(400).json({ error: 'intoSessionId inválido' });
    }

    const result = await connectCloudApiSession({
      accountId: String(accountId),
      phoneNumberId: String(phoneNumberId),
      wabaId: String(wabaId),
      accessToken: String(accessToken),
      appSecret: typeof appSecret === 'string' ? appSecret : undefined,
      alias: typeof alias === 'string' ? alias : undefined,
      intoSessionId,
    });

    io.to(String(accountId)).emit('ready', {
      phoneNumber: result.sessionId,
      sessionId: result.sessionId,
      sessionKey: result.sessionKey,
      provider: 'cloud_api',
    });

    return res.json({
      success: true,
      ...result,
      webhookVerifyToken: getMetaWebhookVerifyToken(),
    });
  } catch (error) {
    console.error('[/sessions/cloud-api/connect] Error:', error);
    const status = error instanceof CloudApiError ? error.httpStatus : 500;
    return res.status(status >= 400 && status < 600 ? status : 500).json({
      error: (error as any)?.message || 'No se pudo conectar la sesión de Cloud API',
      code: error instanceof CloudApiError ? error.code : undefined,
      reason: error instanceof CloudApiError ? error.reason : undefined,
    });
  }
});

// Listar las plantillas de Meta de una sesión Cloud API, en cualquier estado: el
// selector de envío filtra las aprobadas y Ajustes › Plantillas muestra todas.
// GET: no hay body, así que `verifyHttpAuth()` a secas respondía siempre 400
// ("Missing accountId in body"). La membresía y el acceso se chequean acá.
app.get('/sessions/cloud-api/templates', verifyHttpAuth({ requireAccountId: false }), async (req, res) => {
  try {
    const accountId = String(req.query.accountId || '').trim();
    const sessionId = String(req.query.sessionId || '').trim();
    if (!accountId || !sessionId) {
      return res.status(400).json({ error: 'Missing required query params: accountId, sessionId' });
    }
    if (!req.auth!.memberOfAccounts.includes(accountId)) {
      return res.status(403).json({ error: 'Not a member of this account' });
    }
    if (!(await canAccessSession(accountId, req.auth!.uid, sessionId))) {
      return res.status(403).json({ error: 'No tienes acceso a esta sesión' });
    }

    const templates = await listMetaTemplates({ accountId, sessionId });
    return res.json({
      success: true,
      templates,
      webhookVerifyToken: getMetaWebhookVerifyToken(),
    });
  } catch (error) {
    console.error('[/sessions/cloud-api/templates] Error:', error);
    return templateApiErrorResponse(res, error, 'No se pudieron obtener las plantillas de Meta');
  }
});

// Crear y eliminar plantillas propias: sólo el owner. Viven en la cuenta de Meta
// del cliente, las de marketing se cobran por mensaje y borrar una aprobada
// bloquea ese nombre 30 días. Ver CLAUDE.md, "📝 Plantillas propias".
function templateApiErrorResponse(res: express.Response, error: unknown, fallback: string) {
  // Un timeout es ambiguo: Meta pudo haber hecho el cambio igual.
  if ((error as any)?.name === 'TimeoutError') {
    return res.status(504).json({
      error: 'Meta no respondió a tiempo. Revisa la lista antes de reintentar: el cambio pudo haberse aplicado.',
    });
  }
  if (error instanceof CloudApiError) {
    const status = error.httpStatus >= 400 && error.httpStatus < 600 ? error.httpStatus : 502;
    return res.status(status).json({ error: describeTemplateApiError(error), code: error.code, subcode: error.subcode });
  }
  return res.status(500).json({ error: fallback });
}

app.post('/sessions/cloud-api/templates', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, sessionId, template } = req.body || {};
    if (!SESSION_ID_RE.test(String(sessionId))) {
      return res.status(400).json({ error: 'sessionId inválido' });
    }
    if (!(await isAccountOwner(req.auth!.uid, accountId))) {
      return res.status(403).json({ error: 'Sólo el owner puede crear plantillas' });
    }
    const { draft, errors } = validateTemplateDraft(template);
    if (!draft) {
      return res.status(400).json({ error: errors[0]?.message || 'Plantilla inválida', errors });
    }

    const created = await createMetaTemplate({ accountId: String(accountId), sessionId: String(sessionId), draft });
    console.log(`[Plantillas] ${accountId}/${sessionId} envió a revisión ${draft.name} (${draft.language}) → ${created.status} ${created.category}`);
    return res.json({ success: true, template: created });
  } catch (error) {
    console.error('[POST /sessions/cloud-api/templates] Error:', error);
    return templateApiErrorResponse(res, error, 'No se pudo enviar la plantilla a revisión');
  }
});

app.post('/sessions/cloud-api/templates/delete', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, sessionId, templateId, name } = req.body || {};
    if (!SESSION_ID_RE.test(String(sessionId)) || !/^\d+$/.test(String(templateId)) || !/^[a-z0-9_]+$/.test(String(name))) {
      return res.status(400).json({ error: 'Faltan sessionId, templateId o name' });
    }
    if (!(await isAccountOwner(req.auth!.uid, accountId))) {
      return res.status(403).json({ error: 'Sólo el owner puede eliminar plantillas' });
    }

    await deleteMetaTemplate({
      accountId: String(accountId),
      sessionId: String(sessionId),
      templateId: String(templateId),
      name: String(name),
    });
    console.log(`[Plantillas] ${accountId}/${sessionId} eliminó ${name} (${templateId})`);
    return res.json({ success: true });
  } catch (error) {
    console.error('[POST /sessions/cloud-api/templates/delete] Error:', error);
    return templateApiErrorResponse(res, error, 'No se pudo eliminar la plantilla');
  }
});

// Enviar un mensaje de plantilla aprobada de Meta (abre o retoma conversación fuera de ventana de 24h).
app.post('/send-template', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const {
      accountId,
      sessionId,
      sessionKey,
      to,
      templateName,
      languageCode,
      components,
      renderedPreviewText,
      tempId,
    } = req.body || {};

    const resolvedSessionId =
      String(sessionId || '').trim() ||
      (typeof sessionKey === 'string' && sessionKey.includes('_')
        ? sessionKey.split('_').slice(1).join('_')
        : '');

    // Sin idioma no se adivina: una plantilla aprobada sólo en es_MX mandada como
    // en_US falla en Meta con un error confuso. La app siempre lo manda.
    if (!accountId || !resolvedSessionId || !to || !templateName || !languageCode) {
      return res.status(400).json({
        error: 'Faltan campos requeridos: accountId, sessionId, to, templateName, languageCode',
      });
    }
    // verifyHttpAuth sólo prueba que es de la cuenta; un miembro restringido no
    // puede enviar desde una sesión que no ve.
    if (!(await canAccessSession(accountId, req.auth!.uid, resolvedSessionId))) {
      return res.status(403).json({ error: 'No tienes acceso a esta sesión' });
    }

    const effectiveKey = `${accountId}_${resolvedSessionId}`;
    aiBuffers.yieldToHuman(
      { accountId, sessionKey: effectiveKey, contactPhone: String(to).replace(/\D/g, '') },
      'plantilla enviada',
    );

    const senderInfo = await resolveHumanSender(req.auth!.uid);
    const clientTempId = validTempId(tempId);

    const runSend = () =>
      sendMetaTemplate({
        accountId: String(accountId),
        sessionId: resolvedSessionId,
        to: String(to),
        templateName: String(templateName),
        languageCode: String(languageCode),
        components: Array.isArray(components) ? components : undefined,
        renderedPreviewText: typeof renderedPreviewText === 'string' ? renderedPreviewText : undefined,
        sender: senderInfo,
        clientTempId,
      });

    const result = clientTempId
      ? await sendDedupe.run(sendDedupeKey(effectiveKey, clientTempId), runSend)
      : await runSend();

    return res.json({
      success: true,
      messageId: result.wamid,
      chatPhone: result.chatPhone,
      tempId: clientTempId,
      timestamp: new Date().toISOString(),
    });
  } catch (error) {
    console.error('[/send-template] Error:', error);
    const status = error instanceof CloudApiError ? error.httpStatus : 500;
    return res.status(status >= 400 && status < 600 ? status : 500).json({
      error: (error as any)?.message || 'Error enviando plantilla de WhatsApp',
      details: (error as any)?.message,
      code: error instanceof CloudApiError ? error.code : undefined,
    });
  }
});

// ============================================
// API PÚBLICA (sistemas externos con llave) — ver CLAUDE.md, "🔑 API pública"
// ============================================

// IP de quien llama, para frenar a quien prueba llaves. Railway agrega la IP
// real al final de X-Forwarded-For; lo de antes lo puede escribir el cliente.
function clientIp(req: express.Request): string {
  const forwarded = String(req.get('x-forwarded-for') || '').split(',').map((s) => s.trim()).filter(Boolean);
  return forwarded[forwarded.length - 1] || req.socket.remoteAddress || 'desconocida';
}

function sendPublicApiError(res: express.Response, error: unknown) {
  const apiError = error instanceof PublicApiError
    ? error
    : new PublicApiError('internal_error', 'Error inesperado en WhatHero. Reintenta más tarde.', { retryAfterSeconds: 60 });
  if (!(error instanceof PublicApiError)) console.error('[API] Error inesperado:', error);
  if (apiError.extra.retryAfterSeconds) res.set('Retry-After', String(apiError.extra.retryAfterSeconds));
  return res.status(apiError.httpStatus).json(apiError.toJSON());
}

app.post('/api/v1/messages/template', express.json({ limit: '64kb' }), async (req, res) => {
  try {
    const key = await authenticateApiRequest(req.get('authorization'), clientIp(req));
    return res.json(await sendTemplateViaApi(key, req.body));
  } catch (error) {
    return sendPublicApiError(res, error);
  }
});

// Un JSON mal formado tiene que contestar en el formato del API, no con la
// página HTML de error de Express.
app.use('/api/v1', (error: any, _req: express.Request, res: express.Response, next: express.NextFunction) => {
  if (error?.type === 'entity.parse.failed' || error?.type === 'entity.too.large') {
    return sendPublicApiError(res, new PublicApiError('invalid_request', 'El cuerpo no es un JSON válido (o pasa de 64 KB).'));
  }
  return next(error);
});

// Llaves del API: sólo el owner las ve, crea y revoca. Ningún cliente las lee de
// Firestore (no tienen regla): la app pasa siempre por aquí.
function apiKeyAdminErrorResponse(res: express.Response, error: unknown, fallback: string) {
  if (error instanceof ApiKeyAdminError) return res.status(error.httpStatus).json({ error: error.message });
  console.error(`[api-keys] ${fallback}:`, error);
  return res.status(500).json({ error: fallback });
}

app.get('/api-keys', verifyHttpAuth({ requireAccountId: false }), async (req, res) => {
  try {
    const accountId = String(req.query.accountId || '').trim();
    if (!accountId || !(await isAccountOwner(req.auth!.uid, accountId))) {
      return res.status(403).json({ error: 'Sólo el owner administra las llaves del API' });
    }
    return res.json({ success: true, keys: await listApiKeys(accountId) });
  } catch (error) {
    return apiKeyAdminErrorResponse(res, error, 'No se pudieron leer las llaves');
  }
});

app.post('/api-keys', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, name, allSessions, sessionIds } = req.body || {};
    if (!(await isAccountOwner(req.auth!.uid, accountId))) {
      return res.status(403).json({ error: 'Sólo el owner administra las llaves del API' });
    }
    const created = await createApiKey({ accountId, createdBy: req.auth!.uid, name, allSessions, sessionIds });
    return res.json({ success: true, key: created.key, apiKey: created.summary });
  } catch (error) {
    return apiKeyAdminErrorResponse(res, error, 'No se pudo crear la llave');
  }
});

app.post('/api-keys/revoke', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, keyId } = req.body || {};
    if (!(await isAccountOwner(req.auth!.uid, accountId))) {
      return res.status(403).json({ error: 'Sólo el owner administra las llaves del API' });
    }
    await revokeApiKey(accountId, keyId, req.auth!.uid);
    return res.json({ success: true });
  } catch (error) {
    return apiKeyAdminErrorResponse(res, error, 'No se pudo revocar la llave');
  }
});

// Reaccionar a un mensaje (emoji nativo de WhatsApp). Soporta mensajes
// salientes (fromMe=true) y entrantes (fromMe=false). Pasar text='' quita
// la reacción. El backend NO escribe en Firestore acá: el `messages.upsert`
// del propio Baileys nos llegará como reactionMessage y el handler en
// firestoreService se encarga de mergear el campo `reactions` en el target.
app.post('/send-reaction', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { messageId, chatPhone, sessionKey, accountId, emoji, fromMe } = req.body;

    if (!messageId || !chatPhone || !sessionKey || !accountId || typeof fromMe !== 'boolean') {
      return res.status(400).json({ error: 'Missing required fields: messageId, chatPhone, sessionKey, accountId, fromMe' });
    }

    const session = sessions.get(sessionKey);
    if (!session?.isReady || !session?.sessionId) {
      return res.status(503).json({ error: 'Session not ready' });
    }

    if (await isPreviousNumberMessage(session, chatPhone, messageId)) {
      return res.status(409).json(PREVIOUS_NUMBER_CONFLICT);
    }

    // Resolver remoteJid almacenado (igual que en delete/edit) — soporta LIDs.
    let jid = chatPhone.includes('@') ? chatPhone : `${chatPhone}@s.whatsapp.net`;
    try {
      const chatDocRef = db
        .collection(ACCOUNTS_COLLECTION)
        .doc(accountId)
        .collection('whatsapp_sessions')
        .doc(session.sessionId)
        .collection('chats')
        .doc(chatPhone);
      const chatDoc = await chatDocRef.get();
      if (chatDoc.exists && chatDoc.data()?.remoteJid) {
        jid = chatDoc.data()!.remoteJid;
      }
    } catch (error) {
      console.warn(`[/send-reaction] Error retrieving chat document:`, error);
    }

    // El key identifica el mensaje al que reacciono — fromMe del MENSAJE,
    // no del que reacciona. Si era saliente, fromMe=true; si era entrante, false.
    const messageKey = { remoteJid: jid, id: messageId, fromMe };

    const reactionText = typeof emoji === 'string' ? emoji : '';
    console.log(`[/send-reaction] ${reactionText ? `'${reactionText}'` : '(remove)'} -> ${messageId} (fromMe=${fromMe}) en chat ${chatPhone}`);

    await session.sock.sendMessage(jid, {
      react: { text: reactionText, key: messageKey },
    });

    res.json({ success: true, messageId, emoji: reactionText, timestamp: new Date().toISOString() });
  } catch (error) {
    console.error('[/send-reaction] Error:', error);
    res.status(500).json({ error: 'Failed to send reaction', details: (error as any).message });
  }
});

// Confirma lectura en WhatsApp de todo lo pendiente de un chat, sin enviar
// nada. Lo usa el botón "Listo" del CRM: el operador cierra el pendiente sin
// responder (ya lo atendió por otro canal, o no hacía falta contestar), y el
// teléfono tiene que enterarse — si no, ese chat se queda en negrita para
// siempre y ensucia justo la bandeja que estamos tratando de dejar limpia.
//
// Respeta el switch `mark_read_on_reply` de la sesión: si el usuario apagó el
// marcado automático, tampoco queremos tocarle el estado de lectura desde acá.
app.post('/mark-chat-read', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { phoneNumber, sessionKey, accountId } = req.body;

    if (!phoneNumber || !sessionKey || !accountId) {
      return res.status(400).json({ error: 'Missing required fields' });
    }

    const session = sessions.get(sessionKey);
    if (!session) {
      return res.status(404).json({ error: 'Session not found' });
    }
    if (session.accountId !== accountId) {
      return res.status(403).json({ error: 'Unauthorized' });
    }

    const marked = await markChatAsReadIfEnabled(session, accountId, phoneNumber, 'cerrado con "Listo"');
    res.json({ success: true, marked });
  } catch (error) {
    console.error('[/mark-chat-read] Error:', error);
    res.status(500).json({
      error: 'Failed to mark chat as read',
      details: (error as any).message,
    });
  }
});

// ============================================
// 🔒 Mensajes internos del equipo (ver src/services/internalMessages.ts).
// No dependen de la sesión de WhatsApp: funcionan aunque esté reconectando.
// ============================================

// Con quién puedo hablar en esta sesión (el owner y los miembros que la ven,
// sin mí). Lo resuelve el backend porque un miembro no puede leer el nombre
// del owner: users/{uid} es privado.
app.post('/internal-messages/teammates', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, sessionId } = req.body;
    const uid = req.auth!.uid;
    if (typeof sessionId !== 'string' || !sessionId) {
      return res.status(400).json({ error: 'Missing sessionId' });
    }
    if (!(await canAccessSession(accountId, uid, sessionId))) {
      return res.status(403).json({ error: 'Sin acceso a esta sesión' });
    }
    const teammates = await listTeammates(accountId, sessionId, uid);
    if (!teammates) return res.status(503).json({ error: 'No se pudo leer el equipo' });
    res.json({ teammates });
  } catch (error) {
    console.error('[/internal-messages/teammates] Error:', error);
    res.status(500).json({ error: 'Failed to list teammates' });
  }
});

app.post('/internal-messages', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId } = req.body;
    const uid = req.auth!.uid;
    const parsed = parseInternalMessageInput(req.body);
    if (!parsed.ok) return res.status(400).json({ error: parsed.error });
    if (!(await canAccessSession(accountId, uid, parsed.value.sessionId))) {
      return res.status(403).json({ error: 'Sin acceso a esta sesión' });
    }
    const result = await createInternalMessage(accountId, uid, parsed.value);
    if (result === 'team_unavailable') {
      return res.status(503).json({ error: 'No se pudo verificar el equipo, reintenta' });
    }
    if (result === 'session_gone') {
      return res.status(410).json({ error: 'Esta sesión se está eliminando' });
    }
    res.json({ success: true, id: parsed.value.id, duplicate: result === 'duplicate' });
  } catch (error) {
    console.error('[/internal-messages] Error:', error);
    res.status(500).json({
      error: 'Failed to save internal message',
      details: (error as any).message,
    });
  }
});

// Borra un interno. Sólo su autor (ver deleteInternalMessage). Repetirlo no
// falla: si ya no está, el resultado es el mismo que el usuario pidió.
app.post('/internal-messages/delete', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId } = req.body;
    const uid = req.auth!.uid;
    const parsed = parseInternalDeleteInput(req.body);
    if (!parsed.ok) return res.status(400).json({ error: parsed.error });
    if (!(await canAccessSession(accountId, uid, parsed.sessionId))) {
      return res.status(403).json({ error: 'Sin acceso a esta sesión' });
    }
    const result = await deleteInternalMessage(accountId, uid, parsed.sessionId, parsed.id);
    if (result === 'forbidden') {
      return res.status(403).json({ error: 'Sólo quien lo envió puede eliminarlo' });
    }
    console.log(`[Interno] ${uid} eliminó ${parsed.id} (${result})`);
    res.json({ success: true });
  } catch (error) {
    console.error('[/internal-messages/delete] Error:', error);
    res.status(500).json({
      error: 'Failed to delete internal message',
      details: (error as any).message,
    });
  }
});

// Borra lo que devuelva la consulta, en lotes de 500 (límite de batch de
// Firestore). Devuelve cuántos docs borró.
async function deleteInBatches(query: admin.firestore.Query): Promise<number> {
  let deleted = 0;
  while (true) {
    const snap = await query.limit(500).get();
    if (snap.empty) break;
    const batch = db.batch();
    snap.docs.forEach((doc) => batch.delete(doc.ref));
    await batch.commit();
    deleted += snap.size;
    if (snap.size < 500) break;
  }
  return deleted;
}

// Borrado completo de un chat: Storage + mensajes + chat doc.
// Hard-delete irreversible. La UI exige doble confirmación antes de invocar este endpoint.
app.post('/delete-chat', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { phoneNumber, sessionKey, sessionId, accountId } = req.body;

    if (!phoneNumber || !sessionKey || !sessionId || !accountId) {
      return res.status(400).json({ error: 'Missing required fields' });
    }

    const session = sessions.get(sessionKey);
    if (!session) {
      return res.status(404).json({ error: 'Session not found' });
    }

    if (session.accountId !== accountId) {
      return res.status(403).json({ error: 'Unauthorized' });
    }

    // Una revisión de la foto de perfil en vuelo no puede volver a subir la
    // foto después de que borremos la carpeta.
    forgetContactPhoto(accountId, sessionId, phoneNumber);

    // Paso 1: Storage primero. Si esto falla, preferimos quedarnos con el chat
    // doc visible (recuperable desde la UI) en vez de archivos huérfanos sin doc.
    const storagePrefix = `${ACCOUNTS_COLLECTION}/${accountId}/whatsapp_sessions/${sessionId}/chats/${phoneNumber}/`;
    let deletedFiles = 0;
    try {
      const bucket = admin.storage().bucket();
      const [files] = await bucket.getFiles({ prefix: storagePrefix });
      deletedFiles = files.length;
      if (deletedFiles > 0) {
        await bucket.deleteFiles({ prefix: storagePrefix });
      }
    } catch (storageError) {
      console.error(`[/delete-chat] Storage cleanup falló para ${phoneNumber}:`, storageError);
      return res.status(500).json({
        error: 'Failed to delete chat media',
        details: (storageError as any).message,
      });
    }

    // Paso 2: Mensajes en lotes de 500 (límite de batch de Firestore).
    const sessionRef = db
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .doc(sessionId);
    const chatRef = sessionRef.collection('chats').doc(phoneNumber);

    const deletedMessages = await deleteInBatches(chatRef.collection('messages'));
    // Los internos del equipo también. Si el cliente vuelve a escribir, el
    // chat renace con el mismo id, y sin esto reaparecería "dile que no, es
    // muy insistente" en una conversación que se suponía borrada.
    await deleteInBatches(
      sessionRef.collection('internal_messages').where('chatId', '==', phoneNumber),
    );
    // La propuesta de seguimiento, por lo mismo: renacería con el chat.
    await deleteProposalForChat(accountId, sessionId, phoneNumber);

    // Paso 3: Chat doc.
    await chatRef.delete();

    // El chat ya no existe: sus llaves pendientes de confirmar no le sirven a nadie.
    forgetChatUnread(session, phoneNumber);

    console.log(`[/delete-chat] ${phoneNumber} eliminado (Account: ${accountId}, Session: ${sessionId}) — ${deletedMessages} mensajes, ${deletedFiles} archivos`);

    res.json({
      success: true,
      deletedMessages,
      deletedFiles,
    });
  } catch (error) {
    console.error('[/delete-chat] Error:', error);
    res.status(500).json({
      error: 'Failed to delete chat',
      details: (error as any).message,
    });
  }
});

// Endpoint que el cliente llama tras login (o tras ser agregado a una nueva
// cuenta) para refrescar custom claims. Las claims se embeben en el ID Token
// y son usadas por las Storage Rules (que no pueden hacer get() a Firestore).
// El propio cliente debe luego ejecutar `currentUser.getIdToken(true)` para
// que las claims tomen efecto en su token activo.
app.post('/auth/refresh-claims', express.json(), verifyHttpAuth({ requireAccountId: false }), async (req, res) => {
  try {
    const uid = req.auth!.uid;
    // Releemos Firestore (no usamos cache) para asegurar valor fresco.
    const snap = await db.collection('users').doc(uid).get();
    const memberOfAccounts: string[] =
      (snap.exists && (snap.data()?.memberOfAccounts as string[])) || [];
    await admin.auth().setCustomUserClaims(uid, { memberOf: memberOfAccounts });
    invalidateMembershipCache(uid);
    console.log(`[/auth/refresh-claims] uid=${uid} → memberOf=${memberOfAccounts.length} cuentas`);
    res.json({ success: true, memberOfAccounts });
  } catch (error) {
    console.error('[/auth/refresh-claims] Error:', error);
    res.status(500).json({ error: 'Failed to refresh claims' });
  }
});

// Crear sub-usuario para una cuenta. Solo el owner puede invitar a su
// propia cuenta. El owner sigue logueado: la creación corre 100% con
// Admin SDK, sin tocar el FirebaseAuth del cliente.
//
// Flujo:
// 1. Validar que requester sea owner Y dueño del accountId solicitado.
// 2. Generar password temporal CSPRNG.
// 3. admin.auth().createUser → nuevo Firebase Auth user.
// 4. setCustomUserClaims con memberOf = [accountId] (Storage Rules listas
//    desde el primer login).
// 5. Crear users/{newUid} con role 'member' y mustChangePassword true.
// 6. Crear accounts/{accountId}/members/{newUid} (mirror para listar).
// 7. Devolver email + tempPassword al owner una sola vez.
app.post('/accounts/members', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const requesterUid = req.auth!.uid;
    const { accountId, email, displayName } = req.body as {
      accountId: string;
      email?: string;
      displayName?: string;
    };

    const cleanEmail = (email || '').trim().toLowerCase();
    if (!cleanEmail || !cleanEmail.includes('@')) {
      return res.status(400).json({ error: 'Email inválido' });
    }
    // El nombre es obligatorio: lo usamos como etiqueta del autor en cada
    // mensaje saliente (etiqueta visible arriba de cada bubble). Sin nombre
    // los chats del CRM no muestran quién respondió.
    const cleanDisplayName = (displayName || '').trim();
    if (!cleanDisplayName) {
      return res.status(400).json({ error: 'El nombre es obligatorio' });
    }

    // Solo owners pueden invitar. Y solo a la cuenta de la que son owner.
    // Por ahora ownedAccountId == requesterUid (no soportamos owners de
    // múltiples cuentas todavía), así que esa es la única invariante.
    const requesterDoc = await db.collection('users').doc(requesterUid).get();
    if (!requesterDoc.exists) {
      return res.status(403).json({ error: 'Requester sin doc users/' });
    }
    const requesterData = requesterDoc.data()!;
    if (requesterData.role !== 'owner') {
      return res.status(403).json({ error: 'Solo el owner puede invitar miembros' });
    }
    if (requesterData.ownedAccountId !== accountId) {
      return res.status(403).json({ error: 'No puedes invitar a una cuenta que no es tuya' });
    }

    // Verificar email no exista (Firebase tira error feo si existe).
    try {
      await admin.auth().getUserByEmail(cleanEmail);
      return res.status(409).json({ error: 'Ese email ya está registrado' });
    } catch (e: any) {
      if (e?.code !== 'auth/user-not-found') {
        console.error('[/accounts/members] getUserByEmail error inesperado:', e);
        return res.status(500).json({ error: 'Error verificando email' });
      }
      // OK: no existe, podemos crearlo.
    }

    const tempPassword = generateTempPassword();

    // 1. Crear user en Firebase Auth.
    const newUser = await admin.auth().createUser({
      email: cleanEmail,
      password: tempPassword,
      displayName: cleanDisplayName,
      emailVerified: false,
    });

    // 2. Custom claims (memberOf) inmediatamente, así su primer login ya
    //    puede acceder a Storage sin esperar a /auth/refresh-claims.
    await admin.auth().setCustomUserClaims(newUser.uid, {
      memberOf: [accountId],
    });

    // 3. Doc users/{newUid} (sub-user). ownedAccountId apunta al owner.
    await db.collection('users').doc(newUser.uid).set({
      email: cleanEmail,
      displayName: cleanDisplayName,
      ownedAccountId: accountId,
      memberOfAccounts: [accountId],
      role: 'member',
      mustChangePassword: true,
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
      createdBy: requesterUid,
    });

    // 4. Permisos por defecto (least-privilege). Si la cuenta tiene UNA sola
    //    sesión, el miembro arranca con acceso a esa sesión (caso común: un
    //    negocio = un WhatsApp). Con 0 o varias sesiones arranca sin acceso y
    //    el owner asigna explícitamente en el panel de permisos.
    const sessionsSnap = await db
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .get();

    // Una sesión que se está eliminando no cuenta (ni para "hay una sola").
    const liveSessions = sessionsSnap.docs.filter((d) => !d.data().deleting_at);
    const defaultSessions: Record<string, { allChats: boolean }> = {};
    if (liveSessions.length === 1) {
      defaultSessions[liveSessions[0].id] = { allChats: true };
    }
    const defaultAccess = { allSessions: false, sessions: defaultSessions };

    // 5. Mirror en subcollection accounts/{accountId}/members.
    await db
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('members')
      .doc(newUser.uid)
      .set({
        email: cleanEmail,
        displayName: cleanDisplayName,
        role: 'member',
        access: defaultAccess,
        addedAt: admin.firestore.FieldValue.serverTimestamp(),
        addedBy: requesterUid,
      });

    // 6. Denormalizar allowedUids en las sesiones con grant inicial.
    //    `update`: si la sesión se borró en este instante, no la resucitamos.
    if (liveSessions.length === 1) {
      await liveSessions[0].ref
        .update({ allowedUids: admin.firestore.FieldValue.arrayUnion(newUser.uid) })
        .catch((error) => {
          if (error?.code !== 5) throw error; // NOT_FOUND
        });
    }

    // 7. Cache: si hubiera un cache stale para el owner, da igual; lo del
    //    sub-user ya quedó listo en Firestore + claims.
    invalidateMembershipCache(newUser.uid);
    // Y el de accesos por sesión: sin esto el miembro nuevo tardaba hasta
    // 60 s en entrar a la presencia del equipo y en aparecer en "Avisar a".
    invalidateMemberAccess(accountId);

    console.log(
      `[/accounts/members] uid=${requesterUid} creó miembro ${newUser.uid} (${cleanEmail}) en cuenta ${accountId}`,
    );

    res.json({
      uid: newUser.uid,
      email: cleanEmail,
      tempPassword,
    });
  } catch (error) {
    console.error('[/accounts/members] Error:', error);
    res.status(500).json({
      error: 'Failed to create member',
      details: (error as any).message,
    });
  }
});

// Editar el displayName de un miembro (incluido el propio owner).
//
// Permisos:
// - Cualquier usuario puede editar SU PROPIO displayName (uid == requester).
// - Sólo el owner del accountId puede editar el displayName de otros miembros.
//
// Side effects: actualiza Firebase Auth + users/{uid} + mirror en
// accounts/{aid}/members/{uid} (si existe). Invalida el cache del
// senderResolver para que el siguiente mensaje muestre el nombre nuevo.
app.patch('/accounts/members/:uid', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const requesterUid = req.auth!.uid;
    const targetUid = req.params.uid;
    const { accountId, displayName } = req.body as {
      accountId: string;
      displayName?: string;
    };

    const cleanDisplayName = (displayName || '').trim();
    if (!cleanDisplayName) {
      return res.status(400).json({ error: 'El nombre es obligatorio' });
    }

    const editingSelf = requesterUid === targetUid;

    // Para edición de terceros exigimos rol owner sobre la cuenta y que el
    // target sea efectivamente miembro de esa cuenta. Para auto-edición
    // basta con la validación del middleware.
    if (!editingSelf) {
      const requesterDoc = await db.collection('users').doc(requesterUid).get();
      if (!requesterDoc.exists) {
        return res.status(403).json({ error: 'Requester sin doc users/' });
      }
      const requesterData = requesterDoc.data()!;
      if (requesterData.role !== 'owner' || requesterData.ownedAccountId !== accountId) {
        return res.status(403).json({ error: 'Solo el owner puede editar a otros miembros' });
      }

      const targetDoc = await db.collection('users').doc(targetUid).get();
      if (!targetDoc.exists) {
        return res.status(404).json({ error: 'Miembro no encontrado' });
      }
      const targetMemberOf = (targetDoc.data()?.memberOfAccounts as string[]) || [];
      if (!targetMemberOf.includes(accountId)) {
        return res.status(403).json({ error: 'El miembro no pertenece a esta cuenta' });
      }
    }

    // 1. Firebase Auth profile
    await admin.auth().updateUser(targetUid, { displayName: cleanDisplayName });

    // 2. users/{uid}: fuente de verdad para resolveHumanSender
    await db.collection('users').doc(targetUid).set(
      {
        displayName: cleanDisplayName,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      },
      { merge: true },
    );

    // 3. Mirror en accounts/{aid}/members/{uid} (sólo existe para sub-users;
    // el owner no tiene mirror). update() falla con NOT_FOUND si no existe,
    // lo cual es esperado para el owner — lo ignoramos silenciosamente.
    try {
      await db
        .collection(ACCOUNTS_COLLECTION)
        .doc(accountId)
        .collection('members')
        .doc(targetUid)
        .update({
          displayName: cleanDisplayName,
          updatedAt: admin.firestore.FieldValue.serverTimestamp(),
        });
    } catch (e: any) {
      if (e?.code !== 5) throw e; // 5 = NOT_FOUND (owner sin mirror)
    }

    // 4. Cache: el próximo mensaje del operador sale con el nuevo nombre.
    invalidateHumanNameCache(targetUid);

    console.log(
      `[PATCH /accounts/members] uid=${requesterUid} editó nombre de ${targetUid} → "${cleanDisplayName}"`,
    );

    res.json({ success: true, uid: targetUid, displayName: cleanDisplayName });
  } catch (error) {
    console.error('[PATCH /accounts/members] Error:', error);
    res.status(500).json({
      error: 'Failed to update member',
      details: (error as any).message,
    });
  }
});

// ===========================================================================
// PERMISOS POR SESIÓN — PATCH /accounts/members/:uid/access
// ===========================================================================
//
// Define a qué sesiones (y en Fase 2, a qué chats) tiene acceso un sub-user.
//
// Modelo `access` (en accounts/{accountId}/members/{uid}):
//   { allSessions: bool, sessions: { "<phone>": { allChats: true } } }
//
// - allSessions:true  → acceso total (preset "manager full"). Consulta sin filtro.
// - allSessions:false → solo las sesiones listadas en `sessions`.
//
// Denormalización: para que el cliente pueda LISTAR solo sus sesiones de forma
// segura (Firestore exige que la query sea filtrable por las rules), cada
// session doc mantiene `allowedUids: string[]` con los uids que tienen grant
// explícito a ESA sesión. Owners y allSessions NO van en el array (consultan
// sin filtro). Aquí recomputamos esos arrays para el uid afectado.
//
// IMPORTANTE migración: un miembro SIN campo `access` se interpreta como
// allSessions:true (mismo comportamiento legacy de "ve todo"). La restricción
// solo aplica cuando el owner la configura explícitamente vía este endpoint.

/// Valida y normaliza el objeto access del body. Retorna null si es inválido.
function normalizeAccess(raw: any): {
  allSessions: boolean;
  sessions: Record<string, { allChats: boolean }>;
} | null {
  if (!raw || typeof raw !== 'object') return null;
  const allSessions = raw.allSessions === true;
  const sessions: Record<string, { allChats: boolean }> = {};
  if (raw.sessions && typeof raw.sessions === 'object') {
    for (const [phone, grant] of Object.entries(raw.sessions)) {
      if (!phone || typeof phone !== 'string') return null;
      // Fase 1: allChats siempre true (acceso por sesión = todos sus chats).
      // El flag queda persistido para que Fase 2 lo pueda poner en false.
      const allChats = (grant as any)?.allChats !== false;
      sessions[phone] = { allChats };
    }
  }
  return { allSessions, sessions };
}

app.patch('/accounts/members/:uid/access', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const requesterUid = req.auth!.uid;
    const targetUid = req.params.uid;
    const { accountId } = req.body as { accountId: string };

    const access = normalizeAccess((req.body as any).access);
    if (!access) {
      return res.status(400).json({ error: 'access inválido' });
    }

    // Solo el owner de la cuenta puede modificar permisos de sus miembros.
    const requesterDoc = await db.collection('users').doc(requesterUid).get();
    if (!requesterDoc.exists) {
      return res.status(403).json({ error: 'Requester sin doc users/' });
    }
    const requesterData = requesterDoc.data()!;
    if (requesterData.role !== 'owner' || requesterData.ownedAccountId !== accountId) {
      return res.status(403).json({ error: 'Solo el owner puede cambiar permisos' });
    }

    // El owner no tiene mirror en members/ y siempre tiene acceso total: no
    // tiene sentido configurarle permisos.
    if (targetUid === accountId) {
      return res.status(400).json({ error: 'El owner siempre tiene acceso total' });
    }

    const memberRef = db
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('members')
      .doc(targetUid);
    const memberSnap = await memberRef.get();
    if (!memberSnap.exists) {
      return res.status(404).json({ error: 'El miembro no pertenece a esta cuenta' });
    }

    const sessionsSnap = await db
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .get();
    // Sólo sesiones vivas. La pantalla de permisos reenvía todo lo que leyó, y
    // un grant a una sesión eliminada (o que se está eliminando) no es
    // inofensivo: si el número se revincula, el doc vuelve con el mismo id y el
    // miembro heredaría el acceso en silencio.
    const liveSessions = sessionsSnap.docs.filter((d) => !d.data().deleting_at);
    const liveIds = new Set(liveSessions.map((d) => d.id));
    access.sessions = Object.fromEntries(Object.entries(access.sessions).filter(([id]) => liveIds.has(id)));

    // Conjunto de sesiones a las que el miembro tiene grant explícito.
    // Si allSessions, no necesita estar en ningún allowedUids (consulta libre).
    const grantedPhones = access.allSessions
      ? new Set<string>()
      : new Set<string>(Object.keys(access.sessions));

    // 1. Persistir access en el member doc. `update` reemplaza el campo entero.
    //    Con `set(merge)` los mapas se mezclaban en profundidad y quitarle una
    //    sesión a un miembro NO se la quitaba: `access.sessions.{vieja}`
    //    sobrevivía, y con ella el acceso en las reglas y los pushes. Sólo
    //    desaparecía de su lista (`allowedUids`).
    const batch = db.batch();
    batch.update(memberRef, { access });

    // 2. Recomputar allowedUids en TODAS las sesiones de la cuenta para este
    //    uid. `update`: un doc que se borró entre la lectura y el commit hace
    //    fallar el lote en vez de renacer como tarjeta fantasma.
    for (const sessionDoc of liveSessions) {
      const phone = sessionDoc.id;
      const shouldHaveAccess = grantedPhones.has(phone);
      batch.update(sessionDoc.ref, {
        allowedUids: shouldHaveAccess
          ? admin.firestore.FieldValue.arrayUnion(targetUid)
          : admin.firestore.FieldValue.arrayRemove(targetUid),
      });
    }

    await batch.commit();

    // Quien perdió acceso a una sesión deja de ver (y de mostrar) presencia
    // en ella en el acto, sin esperar a que venza el cache de accesos.
    void revalidatePresenceAccess(accountId).catch((error) => {
      console.error('[PATCH access] Error revalidando presencia:', error);
    });

    console.log(
      `[PATCH access] owner=${requesterUid} actualizó permisos de ${targetUid} ` +
      `(allSessions=${access.allSessions}, sesiones=[${[...grantedPhones].join(',')}])`,
    );

    res.json({ success: true, uid: targetUid, access });
  } catch (error) {
    console.error('[PATCH /accounts/members/:uid/access] Error:', error);
    res.status(500).json({
      error: 'Failed to update access',
      details: (error as any).message,
    });
  }
});

// Backfill del media_index para una sesión existente.
// Recorre chats → messages y popula `media_index` con todo el histórico
// que sea indexable (image/video/document, sin GIFs). Idempotente: usa
// `set(merge:true)` en el helper. Pensado para correrse una sola vez por
// sesión tras desplegar la feature.
//
// Body: { accountId, sessionId }
// Respuesta: { success, scannedChats, indexedCount, skippedCount }
app.post('/backfill-media-index', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, sessionId } = req.body as {
      accountId?: string;
      sessionId?: string;
    };
    if (!accountId || !sessionId) {
      return res.status(400).json({ error: 'Missing accountId or sessionId' });
    }
    // verifyHttpAuth ya validó que el requester es miembro de accountId.
    if (isSessionGone(accountId, sessionId)) {
      return res.status(409).json({ error: 'Esta sesión se está eliminando' });
    }

    const db = admin.firestore();
    const sessionRef = db
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .doc(sessionId);

    const chatsSnap = await sessionRef.collection('chats').get();
    let scannedChats = 0;
    let indexedCount = 0;
    let skippedCount = 0;

    for (const chatDoc of chatsSnap.docs) {
      // Corre minutos: si eliminan la sesión a mitad, no se reescribe su índice.
      if (isSessionGone(accountId, sessionId)) break;
      scannedChats++;
      const chatId = chatDoc.id;
      const chatData = chatDoc.data();
      const contactName: string | null = chatData?.contactName ?? null;

      // Paginamos los mensajes de a 500 para no cargar todo en memoria si
      // el chat es enorme. Avanzamos por `timestamp` desc + startAfter.
      let cursor: FirebaseFirestore.QueryDocumentSnapshot | null = null;
      while (true) {
        let q: FirebaseFirestore.Query = chatDoc.ref
          .collection('messages')
          .where('isMedia', '==', true)
          .orderBy('timestamp', 'desc')
          .limit(500);
        if (cursor) q = q.startAfter(cursor);
        const page = await q.get();
        if (page.empty) break;

        for (const msgDoc of page.docs) {
          const m = msgDoc.data();
          const mediaFields = {
            mediaType: m.mediaType,
            mediaMime: m.mediaMime,
            mediaIsGif: m.mediaIsGif,
            mediaThumbBase64: m.mediaThumbBase64,
            mediaUrl: m.mediaUrl,
            mediaStatus: m.mediaStatus,
            mediaWidth: m.mediaWidth,
            mediaHeight: m.mediaHeight,
            mediaFileName: m.mediaFileName,
            mediaSize: m.mediaSize,
            mediaDuration: m.mediaDuration,
          };
          if (!isIndexableMedia(mediaFields)) {
            skippedCount++;
            continue;
          }
          await writeMediaIndexEntry({
            accountId,
            sessionId,
            messageId: msgDoc.id,
            chatId,
            contactName,
            timestamp: m.timestamp,
            fromMe: !!m.fromMe,
            senderType: m.senderType,
            senderName: m.senderName,
            mediaFields,
          });
          indexedCount++;
        }

        cursor = page.docs[page.docs.length - 1];
        if (page.size < 500) break;
      }
    }

    console.log(`[Backfill] media_index para ${accountId}/${sessionId}: chats=${scannedChats}, indexed=${indexedCount}, skipped=${skippedCount}`);
    res.json({ success: true, scannedChats, indexedCount, skippedCount });
  } catch (error) {
    console.error('[Backfill] Error:', error);
    res.status(500).json({
      error: 'Failed to backfill media_index',
      details: (error as any).message,
    });
  }
});

// Backfill del message_index para una sesión: recorre todos los chats y crea la
// entrada de búsqueda de cada mensaje con texto. Necesario una vez para indexar
// el histórico previo a esta feature (los mensajes nuevos se indexan al vuelo).
// Idempotente: re-ejecutarlo solo sobreescribe con merge. Mismo patrón paginado
// que /backfill-media-index.
app.post('/backfill-message-index', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, sessionId } = req.body as {
      accountId?: string;
      sessionId?: string;
    };
    if (!accountId || !sessionId) {
      return res.status(400).json({ error: 'Missing accountId or sessionId' });
    }
    // verifyHttpAuth ya validó que el requester es miembro de accountId.
    if (isSessionGone(accountId, sessionId)) {
      return res.status(409).json({ error: 'Esta sesión se está eliminando' });
    }

    const db = admin.firestore();
    const sessionRef = db
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .doc(sessionId);

    const chatsSnap = await sessionRef.collection('chats').get();
    let scannedChats = 0;
    let indexedCount = 0;
    let skippedCount = 0;

    for (const chatDoc of chatsSnap.docs) {
      // Corre minutos: si eliminan la sesión a mitad, no se reescribe su índice.
      if (isSessionGone(accountId, sessionId)) break;
      scannedChats++;
      const chatId = chatDoc.id;
      const chatData = chatDoc.data();
      const contactName: string | null = chatData?.contactName ?? null;

      let cursor: FirebaseFirestore.QueryDocumentSnapshot | null = null;
      while (true) {
        let q: FirebaseFirestore.Query = chatDoc.ref
          .collection('messages')
          .orderBy('timestamp', 'desc')
          .limit(500);
        if (cursor) q = q.startAfter(cursor);
        const page = await q.get();
        if (page.empty) break;

        for (const msgDoc of page.docs) {
          const m = msgDoc.data();
          const text: string = m.text ?? '';
          // writeMessageIndexEntry hace no-op si el texto no tiene tokens
          // (media sin caption), pero contamos el skip para reportar.
          if (!text.trim()) {
            skippedCount++;
            continue;
          }
          await writeMessageIndexEntry({
            accountId,
            sessionId,
            messageId: msgDoc.id,
            chatId,
            text,
            contactName,
            timestamp: m.timestamp,
            fromMe: !!m.fromMe,
            senderName: m.senderName,
          });
          indexedCount++;
        }

        cursor = page.docs[page.docs.length - 1];
        if (page.size < 500) break;
      }
    }

    // Marcamos la sesión como ya indexada: a partir de aquí los mensajes nuevos
    // se indexan solos al guardarse, así que el frontend puede ocultar el botón
    // de backfill (no tiene sentido re-correrlo el histórico completo).
    // `update`: la marca no puede recrear una sesión que se eliminó a mitad.
    if (isSessionGone(accountId, sessionId)) {
      return res.status(409).json({ error: 'Esta sesión se está eliminando' });
    }
    await sessionRef.update({ message_index_backfilled_at: admin.firestore.FieldValue.serverTimestamp() });

    console.log(`[Backfill] message_index para ${accountId}/${sessionId}: chats=${scannedChats}, indexed=${indexedCount}, skipped=${skippedCount}`);
    res.json({ success: true, scannedChats, indexedCount, skippedCount });
  } catch (error) {
    console.error('[Backfill] Error:', error);
    res.status(500).json({
      error: 'Failed to backfill message_index',
      details: (error as any).message,
    });
  }
});

// "Enviar ahora" de Ajustes › Conexión (sólo el owner). El cron interno llama
// al servicio directo. Antes no tenía auth: con un accountId y un sessionKey
// cualquiera podía mandarle recordatorios a todos los clientes de una cuenta
// ajena. No repite un día que ya salió sin `force` (cada cliente recibiría su
// recordatorio dos veces) y corre en segundo plano: el resultado queda en
// `reminder_last_run` del doc de la sesión.
app.post('/send-reminders', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { accountId, sessionId, force } = req.body;
    if (typeof sessionId !== 'string' || !sessionId) {
      return res.status(400).json({ error: 'Missing sessionId' });
    }
    if (!(await isAccountOwner(req.auth!.uid, accountId))) {
      return res.status(403).json({ error: 'Sólo el dueño de la cuenta puede enviar recordatorios', code: 'owner_only' });
    }
    const live = findPrimarySession(accountId, sessionId);
    if (!live) {
      return res.status(409).json({ error: 'WhatsApp no está conectado.', code: 'not_ready' });
    }

    const result = await ReminderService.startManualRun(accountId, sessionId, live.key, sessions, force === true);
    switch (result.status) {
      case 'started':
        return res.status(202).json({ status: 'started' });
      case 'already_sent_today':
        return res.status(409).json({
          error: 'Hoy ya se enviaron los recordatorios.',
          code: 'already_sent_today',
          lastRun: result.lastRun,
        });
      case 'running':
        return res.status(409).json({ error: 'Los recordatorios se están enviando ahora mismo.', code: 'running' });
      case 'not_configured':
        return res.status(409).json({ error: 'Activa los recordatorios y guarda la URL de AgendaCool primero.', code: 'not_configured' });
      case 'not_ready':
        return res.status(409).json({ error: 'WhatsApp no está conectado.', code: 'not_ready' });
    }
  } catch (error) {
    console.error('Error sending reminders (HTTP):', error);
    res.status(500).json({ error: 'No se pudieron enviar los recordatorios.', code: 'internal' });
  }
});

// Disparo manual del barrido diario de seguimiento (arma la cola, NO envía).
// Gasta créditos de IA del cliente: sólo el owner, con auth.
app.post('/run-followups', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const { sessionKey, accountId, sessionId } = req.body;
    if (!sessionKey || !accountId || !sessionId) {
      return res.status(400).json({ error: 'Missing sessionKey, accountId, or sessionId' });
    }
    if (!(await isAccountOwner(req.auth!.uid, accountId))) {
      return res.status(403).json({ error: 'Sólo el dueño de la cuenta puede correr el seguimiento' });
    }
    const session = sessions.get(sessionKey);
    if (!session || session.accountId !== accountId || session.sessionId !== sessionId) {
      return res.status(403).json({ error: 'Unauthorized session' });
    }

    const result = await FollowupService.buildFollowupQueue(accountId, sessionId, sessionKey, sessions);
    res.json(result);
  } catch (error) {
    console.error('Error running followups (HTTP):', error);
    res.status(500).json({
      error: 'Failed to run followups',
      details: (error as any).message,
    });
  }
});

// ============================================
// 📣 Campañas de seguimiento (ver src/services/followupCampaignService.ts).
// Lanzar es del owner (gasta IA y termina en mensajes a muchos clientes);
// revisar, aprobar y rechazar, de cualquiera con acceso a la sesión.
// ============================================

function sendCampaignError(res: express.Response, error: unknown, label: string) {
  if (error instanceof CampaignError) {
    return res.status(error.http).json({ error: error.message, code: error.code });
  }
  console.error(`[${label}] Error:`, error);
  return res.status(500).json({ error: 'Algo falló de nuestro lado. Intenta de nuevo.', code: 'internal' });
}

async function requireOwnerOfSession(req: express.Request, res: express.Response): Promise<string | null> {
  const { accountId, sessionId } = req.body;
  if (typeof sessionId !== 'string' || !sessionId) {
    res.status(400).json({ error: 'Missing sessionId' });
    return null;
  }
  if (!(await isAccountOwner(req.auth!.uid, accountId))) {
    res.status(403).json({ error: 'Sólo el dueño de la cuenta puede lanzar campañas', code: 'owner_only' });
    return null;
  }
  return sessionId;
}

async function requireSessionAccess(req: express.Request, res: express.Response): Promise<string | null> {
  const { accountId, sessionId } = req.body;
  if (typeof sessionId !== 'string' || !sessionId) {
    res.status(400).json({ error: 'Missing sessionId' });
    return null;
  }
  if (!(await canAccessSession(accountId, req.auth!.uid, sessionId))) {
    res.status(403).json({ error: 'Sin acceso a esta sesión', code: 'no_access' });
    return null;
  }
  return sessionId;
}

// La instrucción → un plan para la tarjeta "Esto entendí". No escribe nada.
app.post('/followup-campaigns/plan', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const sessionId = await requireOwnerOfSession(req, res);
    if (!sessionId) return;
    res.json(await planCampaign(req.body.accountId, sessionId, { instruction: req.body.instruction, plan: req.body.plan }));
  } catch (error) {
    sendCampaignError(res, error, '/followup-campaigns/plan');
  }
});

app.post('/followup-campaigns', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const sessionId = await requireOwnerOfSession(req, res);
    if (!sessionId) return;
    const result = await createCampaign(req.body.accountId, sessionId, req.auth!.uid, {
      instruction: req.body.instruction,
      plan: req.body.plan,
    });
    res.json(result);
  } catch (error) {
    sendCampaignError(res, error, '/followup-campaigns');
  }
});

app.post('/followup-campaigns/cancel', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const sessionId = await requireOwnerOfSession(req, res);
    if (!sessionId) return;
    if (typeof req.body.campaignId !== 'string') return res.status(400).json({ error: 'Missing campaignId' });
    res.json(await cancelCampaign(req.body.accountId, sessionId, req.body.campaignId));
  } catch (error) {
    sendCampaignError(res, error, '/followup-campaigns/cancel');
  }
});

const DECIDE_ACTIONS: DecideAction[] = ['approve', 'reject', 'edit', 'unapprove'];

app.post('/followup-queue/decide', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const sessionId = await requireSessionAccess(req, res);
    if (!sessionId) return;
    const { chatId, action, text } = req.body;
    if (typeof chatId !== 'string' || !chatId || !DECIDE_ACTIONS.includes(action)) {
      return res.status(400).json({ error: 'Missing chatId or action' });
    }
    res.json(await decideProposal(req.body.accountId, sessionId, chatId, action, req.auth!.uid, typeof text === 'string' ? text : undefined));
  } catch (error) {
    sendCampaignError(res, error, '/followup-queue/decide');
  }
});

app.post('/followup-queue/approve-all', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const sessionId = await requireSessionAccess(req, res);
    if (!sessionId) return;
    if (typeof req.body.campaignId !== 'string') return res.status(400).json({ error: 'Missing campaignId' });
    res.json(await approveAll(req.body.accountId, sessionId, req.body.campaignId, req.auth!.uid));
  } catch (error) {
    sendCampaignError(res, error, '/followup-queue/approve-all');
  }
});

// Pausar / reanudar el goteo de la sesión. Lo puede hacer cualquiera con
// acceso: frenar envíos nunca es lo peligroso.
app.post('/followup-outbox/pause', express.json(), verifyHttpAuth(), async (req, res) => {
  try {
    const sessionId = await requireSessionAccess(req, res);
    if (!sessionId) return;
    const paused = req.body.paused === true;
    await setOutboxPaused(req.body.accountId, sessionId, paused, paused ? 'manual' : null);
    res.json({ paused });
  } catch (error) {
    sendCampaignError(res, error, '/followup-outbox/pause');
  }
});

// Handshake auth: rechazamos sockets sin idToken válido o sin membresía
// en el accountId solicitado. Esto cierra el hueco previo donde cualquier
// cliente podía unirse a la sala de cualquier cuenta tipeando un accountId.
io.use(verifySocketAuth);

io.on('connection', (socket) => {
  const accountId = socket.handshake.auth.accountId as string;
  const uid = socket.data.uid as string;
  console.log('[Socket.io] Cliente conectado: socket.id=' + socket.id + ', uid=' + uid + ', accountId=' + accountId);

  // Join this socket to a room named by accountId (for broadcasting to all their sessions)
  console.log('[Socket.io] Uniéndose a la sala: ' + accountId);
  socket.join(accountId);
  console.log('[Socket.io] Socket ' + socket.id + ' unido a la sala: ' + accountId);

  // Estados de IA en curso de la cuenta. `ai_state` se emite una sola vez por
  // transición: sin esta foto, quien conecta a mitad de un ciclo (celular que
  // vuelve de segundo plano, app abierta desde un push) no veía "esperando…" y
  // contestaba encima de la IA. El cliente reemplaza todo lo que tenía.
  socket.emit('ai_state_snapshot', { states: aiStateSnapshot(accountId) });

  // Replay only this user's session states
  console.log('[Socket.io] Buscando sesiones existentes para accountId: ' + accountId);
  let sessionCount = 0;
  for (const [key, session] of sessions) {
    if (session.accountId !== accountId) continue;
    sessionCount++;

    // La línea anterior no tiene QR ni `ready` que reenviar: nadie la espera.
    if (session.role === 'previous') continue;

    if (session.isReady && session.sessionId) {
      console.log('[Socket.io] Reenviando READY para sessionKey: ' + key);
      socket.emit('ready', {
        phoneNumber: session.linkedPhone ?? session.sessionId,
        sessionId: session.sessionId,
        sessionKey: key,
      });
    } else if (session.currentQR) {
      console.log('[Socket.io] Reenviando QR para sessionKey: ' + key);
      socket.emit('qr', { qr: session.currentQR, sessionKey: key });
    }
  }
  console.log('[Socket.io] Total de sesiones encontradas para ' + accountId + ': ' + sessionCount);

  // 👥 Presencia del equipo: team_presence_set + limpieza al desconectar.
  registerPresenceHandlers(socket, accountId, uid);

  socket.on('cancel_session', async (data) => {
    const { sessionKey } = data;
    console.log('[Socket.io] cancel_session recibido para:', sessionKey);

    const session = sessions.get(sessionKey);
    if (!session) {
      socket.emit('error', { message: 'Session not found' });
      return;
    }

    if (session.accountId !== accountId) {
      socket.emit('error', { message: 'Unauthorized' });
      return;
    }

    const success = await cancelSession(sessionKey);
    socket.emit('session_cancelled', { sessionKey, success });
  });

  // Handle message sending via WebSocket
  socket.on('send_message_socket', async (data) => {
    const { to, text, imageUrl, sessionKey, accountId: msgAccountId } = data;
    console.log(`[Socket.io] Enviar mensaje solicitado para: ${to}`);

    try {
      // Security check: ensure accountId matches socket auth
      if (msgAccountId !== accountId) {
        throw new Error('Unauthorized accountId');
      }

      // Un reintento del mismo tempId no vuelve a enviar (ver sendDedupe.ts).
      const result = await sendDedupe.run(sendDedupeKey(uid, data.tempId), () =>
        performSendMessage(data, uid),
      );

      // Emit success back to the specific client
      socket.emit('message_sent_success', {
        to,
        messageId: result.messageId,
        tempId: data.tempId // We'll add this in Flutter for optimistic UI
      });
    } catch (error) {
      console.error('[Socket.io] Error enviando mensaje:', error);
      socket.emit('message_sent_error', {
        to,
        error: (error as any).message,
        tempId: data.tempId, // correlaciona el fallo con la burbuja optimista
      });
    }
  });

  // 📌 Cancel pending buffer when user disables AI for a specific contact
  socket.on('cancel_ai_buffer', (data) => {
    const { sessionKey, contactPhone } = data;
    console.log('[Socket.io] cancel_ai_buffer recibido para:', contactPhone, 'en sesión:', sessionKey);

    const session = sessions.get(sessionKey);
    if (!session || session.accountId !== accountId) {
      console.warn('[Socket.io] Unauthorized or session not found for cancel_ai_buffer');
      socket.emit('ai_toggle_result', { success: false, message: 'Unauthorized' });
      return;
    }

    // Apagar la IA corta la espera y también la generación y los chunks que
    // falten: si el operador la desactivó, no debe seguir escribiendo.
    aiBuffers.yieldToHuman({ accountId, sessionKey, contactPhone }, 'IA desactivada');
    socket.emit('ai_toggle_result', { success: true, message: 'IA desactivada', contactPhone });
    // Haya habido algo activo o no, el frontend ya no debe ver indicador de IA.
    emitAiState(accountId, sessionKey, contactPhone, 'idle');
  });
});

async function startExistingSessions() {
  // Primero hidratamos todas las sesiones de Meta Cloud API desde Firestore.
  await loadCloudApiSessionsOnBoot();

  if (!existsSync('auth_info')) {
    console.log('No existing auth_info directory');
    return;
  }

  const subdirs = readdirSync('auth_info', { withFileTypes: true })
    .filter(e => e.isDirectory() && existsSync(`auth_info/${e.name}/creds.json`))
    .map(e => e.name);

  if (subdirs.length === 0) {
    console.log('No existing Baileys sessions to reconnect');
    return;
  }

  console.log(`Auto-reconnecting ${subdirs.length} existing session(s)...`);
  for (const sessionKey of subdirs) {
    const meta = readSessionMeta(sessionKey);
    if (!meta) {
      console.warn(`Skipping session ${sessionKey}: meta.json ausente o sin accountId`);
      continue;
    }
    // Credenciales de una sesión que el owner mandó eliminar (un reinicio la
    // agarró a mitad del borrado): no se restaura, se termina de borrar.
    if (
      isSessionGone(meta.accountId, meta.sessionId) ||
      isSessionGone(meta.accountId, meta.linkIntent?.intoSessionId)
    ) {
      console.log(`[Eliminar] ${sessionKey} es de una sesión que se está eliminando; no se restaura.`);
      forgetKey(sessionKey);
      rmSync(`auth_info/${sessionKey}`, { recursive: true, force: true });
      continue;
    }

    try {
      await startSession(sessionKey, meta.accountId);
    } catch (error) {
      console.error(`Error arrancando ${sessionKey}:`, error);
      // Que una sesión falle al arrancar no puede dejarla sin ningún reintento
      // programado: ese silencio es exactamente el bug que estamos cerrando.
      const session = sessions.get(sessionKey);
      if (session) scheduleReconnect(sessionKey, session, 'boot_failed');
    }
  }
}

initCloudApiService({
  db,
  sessions,
  onUpsertedMessage: handleSessionUpsertedMessage,
  loadAllSessionConfigs: async (sessionKey, accountId) => {
    const session = sessions.get(sessionKey);
    if (session) {
      await getAIConfig(session, accountId).catch((err) =>
        console.warn(`[CloudAPI] Error precargando aiConfig para ${sessionKey}:`, err),
      );
    }
  },
  onApiSendStatus: applyApiSendStatus,
  // El cliente editó un mensaje y la API oficial no muestra el cambio. La IA
  // tampoco lo ve: si estaba por contestar, cede. Si contestara, su respuesta
  // limpiaría la marca de Pendiente (resetUnrespondedCount) y la edición
  // pasaría desapercibida. Una edición vieja (webhook reintentado) no corta el
  // ciclo de una conversación que ya siguió.
  onCustomerEditUnknown: async ({ sessionKey, accountId, sessionId, chatPhone, editId, editedAtMs }) => {
    if (Date.now() - editedAtMs < AI_FRESH_WINDOW_MS) {
      aiBuffers.yieldToHuman({ accountId, sessionKey, contactPhone: chatPhone }, 'el cliente editó un mensaje');
    }
    await recordUnseenCustomerEdit(db, { accountId, sessionId, chatId: chatPhone, editId, editedAtMs });
  },
});

const PORT = parseInt(process.env.PORT || '3000', 10);
httpServer.listen(PORT, async () => {
  const envLabel = IS_PRODUCTION ? 'PRODUCTION 🚀' : 'DEVELOPMENT 🛠️';
  console.log(`Server running on port ${PORT}`);
  console.log(`[Env] ${envLabel} | NODE_ENV=${process.env.NODE_ENV ?? 'undefined'} | Firestore collection: "${ACCOUNTS_COLLECTION}"`);

  initSessionSupervisor({ sessions, db, io, startSession });
  initContactPhotos({ sessions });
  initContactBook({ sessions });
  initFollowupCampaigns({
    sessions,
    sendText: (session, chatId, text, sender, messageId) => sendTextAs(session, chatId, text, sender, messageId),
  });
  initSessionDeletion({
    sessions,
    db,
    io,
    readKeyOwner: (sessionKey) => {
      const meta = readSessionMeta(sessionKey);
      return meta && {
        accountId: meta.accountId,
        sessionId: meta.sessionId,
        intoSessionId: meta.linkIntent?.intoSessionId,
      };
    },
  });

  // Latido de los estados de IA: re-emite los vivos cada 30 s y apaga los que
  // ya no son verdad. "Vivo" lo decide la realidad, no el reloj: una espera
  // sigue viva mientras su buffer exista (aunque espere a quien escribe) y un
  // pensando/respondiendo, mientras su ciclo no esté cancelado.
  startAiStateHeartbeat((key, state) =>
    state === 'buffering' ? aiBuffers.has(key) : isAiCycleLive(key),
  );

  // Las lápidas van ANTES de restaurar: una sesión que se estaba eliminando
  // cuando el proceso murió no puede volver a arrancar desde su carpeta.
  const tombstones = await loadTombstones().catch((error) => {
    console.error('[Eliminar] No se pudieron cargar las lápidas al bootear:', error);
    return undefined;
  });

  await startExistingSessions();

  // El barrido de fantasmas va DESPUÉS de restaurar las sesiones: si corriera
  // antes marcaría como desconectadas justo las que están por volver. Sustituye
  // al viejo HealthCheck, que sólo miraba `status == 'connected'` y por eso no
  // veía los docs atascados en `reconnecting`.
  await sweepFirestoreGhosts();
  // Retoma los borrados que un reinicio dejó a medias, ahora y en cada barrido.
  void resumeSessionDeletions(tombstones).catch((error) => {
    console.error('[Eliminar] No se pudieron retomar los borrados pendientes:', error);
  });
  // Respuestas rápidas compartidas: copias que un reinicio cortó y catálogos
  // que se quedaron sin líneas. Ahora y en cada barrido.
  void resumeQuickResponseCatalogs().catch((error) => {
    console.error('[QR compartidas] No se pudieron retomar los catálogos:', error);
  });
  startSupervisorLoops(() =>
    Promise.all([resumeSessionDeletions(), resumeQuickResponseCatalogs()]),
  );

  // Setup cron for reminders (checks every minute)
  cron.schedule('* * * * *', () => {
    ReminderService.checkAndRunScheduledReminders(sessions);
    // Agente de seguimiento: mismo tick. Cada uno arma su cola a su hora configurada.
    FollowupService.checkAndRunScheduledFollowups(sessions);
    // Campañas: arranca cada sesión que se conecta (propuestas abiertas,
    // envíos a medias, análisis que un reinicio cortó y el goteo).
    tickFollowupCampaigns(sessions);
  });
});
