import admin from 'firebase-admin';
import { toNumber } from '@whiskeysockets/baileys';
import { SessionData, SenderInfo } from '../types';
import { extractPhoneNumber, isConversationalJid, resolveLIDViaSock, storeLIDMapping } from '../utils/phone';
import { unwrapMessageContent, buildSearchTokens } from '../utils/message';
import { decryptSecretMessageEdit, SECRET_ENC_TYPE_MESSAGE_EDIT } from '../utils/messageEdit';
import { ACCOUNTS_COLLECTION } from '../config/env';
import { extractMediaInfo, processMediaAsync } from './mediaService';
import { WHATSAPP_SENDER } from './senderResolver';
import { defaultSessionAlias } from './sessionTarget';
import { clearSessionGone } from './sessionSupervisor';
import { rememberOutgoingChat } from './baileysReceipts';
import { deleteContactPhotoFiles, forgetContactPhoto, noteChatActivity } from './contactPhotoService';

// Lazy evaluation: getDb() is called only after Firebase is initialized
function getDb() {
  return admin.firestore();
}

// AI config cache TTL: 60 seconds
export const AI_CONFIG_TTL_MS = 60_000;

// ============================================
// Reply / quote support.
//
// Cuando el cliente (o nosotros) responde un mensaje específico, Baileys
// expone el contexto en `contextInfo` dentro del envoltorio del mensaje:
//   - extendedTextMessage.contextInfo (texto)
//   - imageMessage.contextInfo / videoMessage.contextInfo / audioMessage.contextInfo
//   - documentMessage.contextInfo / stickerMessage.contextInfo
// Campos relevantes:
//   contextInfo.stanzaId       → id del mensaje citado (= key.id del original)
//   contextInfo.participant    → JID de quien envió el original
//   contextInfo.quotedMessage  → contenido del mensaje citado
//
// Persistimos un snapshot mínimo (id + texto preview + fromMe) en el doc del
// mensaje que responde. NO denormalizamos el mensaje completo — alcanza para
// renderizar la cita y sobrevive si el original se borra/edita después.
// ============================================

const QUOTE_HOST_KEYS = [
  'extendedTextMessage',
  'imageMessage',
  'videoMessage',
  'audioMessage',
  'documentMessage',
  'documentWithCaptionMessage',
  'stickerMessage',
] as const;

// Texto preview de un mensaje citado. Reusa la misma lógica de iconografía
// que `lastMessagePreview` (📷 Imagen, 🎤 Nota de voz, etc.) para que la
// cita se vea consistente entre la lista de chats y el bubble.
function previewFromQuotedMessage(quotedMessage: any): string {
  if (!quotedMessage) return '';

  const text = quotedMessage.conversation
    || quotedMessage.extendedTextMessage?.text
    || quotedMessage.imageMessage?.caption
    || quotedMessage.videoMessage?.caption
    || quotedMessage.documentMessage?.caption
    || quotedMessage.documentWithCaptionMessage?.message?.documentMessage?.caption
    || '';

  if (quotedMessage.imageMessage) {
    return text ? `📷 ${text}` : '📷 Imagen';
  }
  if (quotedMessage.videoMessage) {
    const isGif = !!quotedMessage.videoMessage.gifPlayback;
    if (isGif) return text ? `🎥 ${text}` : '🎥 GIF';
    return text ? `🎥 ${text}` : '🎥 Video';
  }
  if (quotedMessage.audioMessage) {
    const isPtt = !!quotedMessage.audioMessage.ptt;
    return isPtt ? '🎤 Nota de voz' : '🎤 Audio';
  }
  if (quotedMessage.stickerMessage) return '🏷️ Sticker';
  if (quotedMessage.documentMessage) {
    const fileName = quotedMessage.documentMessage.fileName || 'Documento';
    return `📄 ${fileName}`;
  }
  if (quotedMessage.documentWithCaptionMessage) {
    const inner = quotedMessage.documentWithCaptionMessage.message?.documentMessage;
    const fileName = inner?.fileName || 'Documento';
    return text ? `📄 ${fileName}: ${text}` : `📄 ${fileName}`;
  }

  return text;
}

// Devuelve los campos a persistir si el mensaje contiene una cita, o null si
// no es una respuesta. `selfJid` se usa para inferir `quotedFromMe` cuando el
// `participant` del contextInfo coincide con el JID del operador.
export function extractQuoteInfo(message: any, selfJid?: string): {
  quotedMessageId: string;
  quotedText: string;
  quotedFromMe: boolean;
} | null {
  if (!message?.message) return null;

  let contextInfo: any = null;
  for (const hostKey of QUOTE_HOST_KEYS) {
    const host = message.message[hostKey];
    if (host?.contextInfo?.stanzaId) {
      contextInfo = host.contextInfo;
      break;
    }
  }
  if (!contextInfo) return null;

  const stanzaId: string = contextInfo.stanzaId;
  const quotedText = previewFromQuotedMessage(contextInfo.quotedMessage).substring(0, 200);

  // Inferir si el mensaje citado lo envió el operador. WhatsApp pone el JID
  // del autor original en `participant`. Si coincide con el JID propio del
  // socket, fue nuestro. Fallback: si no hay participant, asumimos del cliente
  // (caso típico cuando el cliente cita a un mensaje recién enviado por él).
  const participant: string | undefined = contextInfo.participant;
  let quotedFromMe = false;
  if (participant && selfJid) {
    const normalize = (jid: string) => jid.split(':')[0].split('@')[0];
    quotedFromMe = normalize(participant) === normalize(selfJid);
  }

  return { quotedMessageId: stanzaId, quotedText, quotedFromMe };
}

// ============================================
// Media Vault index (denormalizado por sesión).
//
// Mantenemos una colección plana `whatsapp_sessions/{sid}/media_index/{mid}`
// con docs livianos de TODOS los mensajes con media "buscable" (imágenes,
// videos no-GIF y documentos). Esto permite que MediaVaultScreen en Flutter
// pagine un timeline global de la sesión con un solo `orderBy(timestamp)`
// sin tener que barrer chat por chat.
//
// Excluidos del índice (decisión de producto): audio, sticker, video con
// gifPlayback. Se vuelven ruido al buscar comprobantes/capturas.
// ============================================

const INDEXABLE_MEDIA_TYPES = new Set(['image', 'video', 'document']);

export function isIndexableMedia(mediaFields: Record<string, any>): boolean {
  const t = mediaFields?.mediaType;
  if (!t || !INDEXABLE_MEDIA_TYPES.has(t)) return false;
  // Los "GIF" de WhatsApp son videos con gifPlayback=true → fuera.
  if (t === 'video' && mediaFields.mediaIsGif === true) return false;
  return true;
}

// Construye el doc liviano del índice a partir de los campos persistidos en
// el mensaje. Tomamos solo lo necesario para render de grilla + navegación.
function buildMediaIndexPayload(params: {
  messageId: string;
  chatId: string;
  contactName?: string | null;
  timestamp: admin.firestore.Timestamp;
  fromMe: boolean;
  senderType?: string;
  senderName?: string;
  mediaFields: Record<string, any>;
}): Record<string, any> {
  const m = params.mediaFields;
  const payload: Record<string, any> = {
    messageId: params.messageId,
    chatId: params.chatId,
    timestamp: params.timestamp,
    fromMe: params.fromMe,
    mediaType: m.mediaType,
    mediaMime: m.mediaMime ?? null,
    mediaStatus: m.mediaStatus ?? 'pending',
  };
  if (params.contactName) payload.contactName = params.contactName;
  if (params.senderType) payload.senderType = params.senderType;
  if (params.senderName) payload.senderName = params.senderName;
  if (m.mediaThumbBase64) payload.mediaThumbBase64 = m.mediaThumbBase64;
  if (m.mediaUrl) payload.mediaUrl = m.mediaUrl;
  if (m.mediaWidth != null) payload.mediaWidth = m.mediaWidth;
  if (m.mediaHeight != null) payload.mediaHeight = m.mediaHeight;
  if (m.mediaFileName) payload.mediaFileName = m.mediaFileName;
  if (m.mediaSize != null) payload.mediaSize = m.mediaSize;
  if (m.mediaDuration != null) payload.mediaDuration = m.mediaDuration;
  return payload;
}

// Escribe el doc del índice. Idempotente (merge:true). No-op si el mensaje
// no es indexable. Errores se loguean pero NO se propagan — el índice es
// una optimización; un fallo aquí no debe tumbar el guardado del mensaje.
export async function writeMediaIndexEntry(params: {
  accountId: string;
  sessionId: string;
  messageId: string;
  chatId: string;
  contactName?: string | null;
  timestamp: admin.firestore.Timestamp;
  fromMe: boolean;
  senderType?: string;
  senderName?: string;
  mediaFields: Record<string, any>;
}): Promise<void> {
  if (!isIndexableMedia(params.mediaFields)) return;
  try {
    const ref = getDb()
      .collection(ACCOUNTS_COLLECTION)
      .doc(params.accountId)
      .collection('whatsapp_sessions')
      .doc(params.sessionId)
      .collection('media_index')
      .doc(params.messageId);
    await ref.set(buildMediaIndexPayload(params), { merge: true });
  } catch (err) {
    console.warn(`[MediaIndex] No se pudo indexar ${params.messageId}:`, err);
  }
}

// Update parcial del índice (usado por processMediaAsync cuando el upload
// termina y necesitamos sincronizar mediaUrl/mediaSize/mediaStatus).
export async function updateMediaIndexEntry(params: {
  accountId: string;
  sessionId: string;
  messageId: string;
  patch: Record<string, any>;
}): Promise<void> {
  try {
    const ref = getDb()
      .collection(ACCOUNTS_COLLECTION)
      .doc(params.accountId)
      .collection('whatsapp_sessions')
      .doc(params.sessionId)
      .collection('media_index')
      .doc(params.messageId);
    // `update` y no `set(merge)`: si el doc no existe (mensaje no indexable,
    // ej. audio/sticker, o una sesión que se acaba de eliminar) no creamos
    // basura, y nos ahorramos el read que antes lo comprobaba.
    await ref.update(params.patch);
  } catch (err) {
    if ((err as any)?.code === 5) return; // NOT_FOUND: no estaba indexado
    console.warn(`[MediaIndex] No se pudo actualizar ${params.messageId}:`, err);
  }
}

// ============================================
// Índice de búsqueda de texto (`message_index`).
//
// Gemelo conceptual de `media_index`: una colección plana a nivel de sesión
// (`whatsapp_sessions/{sid}/message_index/{messageId}`) que permite buscar
// palabras dentro de los mensajes SIN barrer chat por chat ni usar
// collectionGroup. Cada doc trae `searchTokens` (palabras normalizadas) para
// resolver la búsqueda con `array-contains`, más `text` para que el cliente
// pinte el snippet y refine frases.
//
// Solo se indexan mensajes CON texto (conversación o caption). Media sin
// caption no genera tokens → no se indexa (se busca en el media_vault).
// Idempotente (merge) y fail-safe: un error aquí no tumba el guardado.
//
// Requiere índice compuesto en Firestore: searchTokens (array-contains) +
// timestamp (desc). Ver firestore.indexes.json.
// ============================================

// Máximo de chars del texto guardado en el índice. Suficiente para snippet +
// refinamiento de frase en cliente; evita duplicar pastes enormes.
const MESSAGE_INDEX_TEXT_MAX = 500;

export async function writeMessageIndexEntry(params: {
  accountId: string;
  sessionId: string;
  messageId: string;
  chatId: string;
  text: string;
  contactName?: string | null;
  timestamp: admin.firestore.Timestamp;
  fromMe: boolean;
  senderName?: string;
}): Promise<void> {
  const tokens = buildSearchTokens(params.text);
  if (tokens.length === 0) return; // nada indexable (media sin caption, etc.)
  try {
    const payload: Record<string, any> = {
      messageId: params.messageId,
      chatId: params.chatId,
      text: params.text.substring(0, MESSAGE_INDEX_TEXT_MAX),
      searchTokens: tokens,
      timestamp: params.timestamp,
      fromMe: params.fromMe,
    };
    if (params.contactName) payload.contactName = params.contactName;
    if (params.senderName) payload.senderName = params.senderName;

    await getDb()
      .collection(ACCOUNTS_COLLECTION)
      .doc(params.accountId)
      .collection('whatsapp_sessions')
      .doc(params.sessionId)
      .collection('message_index')
      .doc(params.messageId)
      .set(payload, { merge: true });
  } catch (err) {
    console.warn(`[MessageIndex] No se pudo indexar ${params.messageId}:`, err);
  }
}

// Borra la entrada del índice de un mensaje (hard-delete / revoke 'me').
// Fail-safe: un mensaje huérfano en el índice solo aparecería como resultado
// fantasma, no rompe nada — pero conviene mantenerlo limpio.
export async function deleteMessageIndexEntry(
  accountId: string,
  sessionId: string,
  messageId: string,
): Promise<void> {
  try {
    await getDb()
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .doc(sessionId)
      .collection('message_index')
      .doc(messageId)
      .delete();
  } catch (err) {
    console.warn(`[MessageIndex] No se pudo borrar ${messageId}:`, err);
  }
}

// Initialize/update session document in Firestore.
// `sessionId` es el doc; `linkedPhone`, el número realmente vinculado. Son
// iguales salvo en una sesión que cambió de número (ver sessionTarget.ts).
// `previous` es el doc tal como estaba antes de esta escritura (ya lo leemos
// para el alias): de ahí sale, por ejemplo, la fecha del último cambio de número.
//
// Es el único lugar que crea docs de sesión, por eso aquí vive la última
// guarda del borrado: si el doc es una lápida (`deleting_at`) no se escribe
// nada y se devuelve `deleting`. Va en transacción para que un borrado que
// arranca entre la lectura y la escritura no quede pisado.
//
// `extra` viaja en la misma escritura (Cloud API: `provider`, `cloud_api_*` y el
// alias que tecleó el owner, que gana sobre el alias por defecto). `failed`
// dice que no se pudo escribir: quien no puede seguir sin el doc lo mira.
export async function initializeSession(
  sessionId: string,
  linkedPhone: string,
  sessionKey: string,
  accountId: string,
  extra: Record<string, unknown> = {},
): Promise<{ previous?: Record<string, any>; deleting?: true; failed?: true }> {
  try {
    const sessionDocRef = getDb()
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .doc(sessionId);

    const result = await getDb().runTransaction(async (tx) => {
      const doc = await tx.get(sessionDocRef);
      const existingData = doc.data();
      if (existingData?.deleting_at) return { deleting: true as const };

      const sessionData: any = {
        phone_number: linkedPhone,
        status: 'connected',
        last_sync: admin.firestore.Timestamp.now(),
        connected_at: admin.firestore.FieldValue.serverTimestamp(),
        session_key: sessionKey,
      };

      // Only set default alias if it doesn't exist yet
      if (!existingData || !existingData.alias) {
        sessionData.alias = defaultSessionAlias(linkedPhone);
      }
      Object.assign(sessionData, extra);

      tx.set(sessionDocRef, sessionData, { merge: true });
      return { previous: existingData };
    });

    if (result.deleting) {
      console.warn(`[initializeSession] doc ${sessionId} se está eliminando; no se escribe.`);
      return result;
    }
    // El doc vuelve a estar vivo (p. ej. el número se revinculó después de
    // eliminar su sesión): ya no hay nada que bloquearle.
    clearSessionGone(accountId, sessionId);
    console.log(`Session initialized: doc ${sessionId}, número ${linkedPhone}, key ${sessionKey}`);
    return result;
  } catch (error) {
    console.error('Error initializing session:', error);
    return { failed: true };
  }
}

// Tras un hard-delete de un mensaje, si era el último del chat hay que
// recalcular `lastMessage` / `lastMessageTimestamp` / `lastMessageId` para que
// la UI de chats_screen no quede mostrando un preview fantasma.
//
// Si el mensaje borrado NO era el último (deletedMessageId !== lastMessageId
// del chat doc), no hace falta tocar nada — simplemente desaparece de la
// subcolección y los demás siguen siendo correctos.
//
// Cuando no quedan mensajes en absoluto, limpiamos los campos con
// FieldValue.delete() en vez de set('') para no dejar basura en el doc.
export async function recalcChatLastMessage(
  accountId: string,
  sessionId: string,
  phoneNumber: string,
  deletedMessageId: string,
) {
  const chatRef = getDb()
    .collection(ACCOUNTS_COLLECTION)
    .doc(accountId)
    .collection('whatsapp_sessions')
    .doc(sessionId)
    .collection('chats')
    .doc(phoneNumber);

  const chatSnap = await chatRef.get();
  if (!chatSnap.exists) return;

  const data = chatSnap.data() ?? {};
  if (data.lastMessageId !== deletedMessageId) return;

  const remaining = await chatRef
    .collection('messages')
    .orderBy('timestamp', 'desc')
    .limit(1)
    .get();

  if (remaining.empty) {
    await chatRef.update({
      lastMessage: admin.firestore.FieldValue.delete(),
      lastMessageTimestamp: admin.firestore.FieldValue.delete(),
      lastMessageId: admin.firestore.FieldValue.delete(),
      lastMessageFromMe: admin.firestore.FieldValue.delete(),
      lastMessageDelivery: admin.firestore.FieldValue.delete(),
    });
    console.log(`[recalcChatLastMessage] chat ${phoneNumber} sin mensajes restantes, campos limpiados`);
    return;
  }

  const newest = remaining.docs[0];
  const newestData = newest.data();
  // La palomita de la lista pasa a ser la del nuevo último mensaje. Ya lo
  // tenemos leído: no cuesta nada. Ver deliveryStatusService.ts.
  const newestTs = newestData.timestamp as admin.firestore.Timestamp | undefined;
  const lastMessageDelivery = newestData.fromMe && typeof newestData.deliveryStatus === 'string' && newestTs
    ? { id: newest.id, status: newestData.deliveryStatus, ts: newestTs.toMillis() }
    : admin.firestore.FieldValue.delete();
  await chatRef.update({
    lastMessage: (newestData.text as string | undefined)?.substring(0, 100) ?? '',
    lastMessageTimestamp: newestData.timestamp ?? admin.firestore.FieldValue.delete(),
    lastMessageId: newest.id,
    lastMessageFromMe: !!newestData.fromMe,
    lastMessageDelivery,
  });
  console.log(`[recalcChatLastMessage] chat ${phoneNumber} → último ahora ${newest.id}`);
}

/**
 * Id del doc del chat para un JID 1:1: el número, o el LID si todavía no se
 * conoce su teléfono. Un `@lid` se resuelve con el socket y, si no, buscando un
 * chat que ya guardó ese `remoteJid`. Lo usan el guardado de mensajes y los
 * acuses de Baileys (`baileysReceipts.ts`): si resolvieran distinto, un acuse
 * buscaría su mensaje en otro chat.
 */
export async function resolveChatIdForJid(
  accountId: string,
  sessionId: string,
  remoteJid: string,
  sock?: any,
): Promise<string> {
  let phoneNumber = extractPhoneNumber(remoteJid);
  if (!phoneNumber) return phoneNumber;

  // If we got a LID format and no mapping exists yet, try to resolve it
  if (remoteJid.includes('@lid')) {
    let resolved = false;

    // 1. Try to resolve via socket (Baileys store)
    if (sock) {
      const sockResolved = await resolveLIDViaSock(phoneNumber, sock);
      if (sockResolved) {
        phoneNumber = sockResolved;
        resolved = true;
        console.log(`[Firestore] Resolved LID via Sock: ${extractPhoneNumber(remoteJid)} → ${phoneNumber}`);
      }
    }

    // 2. If not resolved via socket, search in Firestore for an existing chat with this remoteJid
    if (!resolved) {
      try {
        const chatsSnapshot = await getDb()
          .collection(ACCOUNTS_COLLECTION)
          .doc(accountId)
          .collection('whatsapp_sessions')
          .doc(sessionId)
          .collection('chats')
          .where('remoteJid', '==', remoteJid)
          .limit(1)
          .get();

        if (!chatsSnapshot.empty) {
          const existingChat = chatsSnapshot.docs[0];
          phoneNumber = existingChat.id; // Use the existing phone number document ID
          resolved = true;
          console.log(`[Firestore] Resolved LID via DB lookup: ${remoteJid} → ${phoneNumber}`);

          // Also store in memory for future use during this session
          storeLIDMapping(extractPhoneNumber(remoteJid), phoneNumber);
        }
      } catch (dbError) {
        console.error('[Firestore] Error looking up LID in DB:', dbError);
      }
    }

    if (!resolved) {
      console.warn(`[Firestore] Could not resolve LID ${remoteJid}, will use LID as chat ID (might create duplicate)`);
    }
  }

  return phoneNumber;
}

export async function saveMessageToFirestore(
  message: any,
  sessionKey: string,
  accountId: string,
  sessions: Map<string, SessionData>,
  botJid?: string,
  sock?: any,
  // Override explícito (lo usan los recordatorios). Si no se pasa, el sender
  // se resuelve consultando session.pendingSenders por messageId. Un upsert
  // de mensaje fromMe sin entry → enviado desde el WhatsApp del teléfono.
  explicitSenderInfo?: SenderInfo,
) {
  try {
    // Desempaquetar sobres (ephemeral / viewOnce) ANTES de cualquier extracción.
    // Sin esto, en chats con mensajes temporales el contenido real queda anidado
    // y se persistiría un mensaje vacío (burbuja fantasma). Reasignamos sobre el
    // mismo `message` para que todas las lecturas `message.message.*` de abajo
    // vean el contenido normalizado.
    message = unwrapMessageContent(message);

    const session = sessions.get(sessionKey);
    if (!session?.sessionId) {
      console.warn('Session phone number not set, cannot save message');
      return;
    }

    const sessionId = session.sessionId;

    // Extract clean phone number from the message's remote JID
    const remoteJid = message.key.remoteJid;
    if (!remoteJid) return;

    // Filtro: ignorar Estados/Stories, listas de difusión y canales.
    // No son conversaciones 1:1 y no deben crear chats en Firestore.
    if (!isConversationalJid(remoteJid)) {
      console.log(`[Filter] JID no conversacional ignorado en saveMessage: ${remoteJid}`);
      return;
    }

    const phoneNumber = await resolveChatIdForJid(accountId, sessionId, remoteJid, sock);
    if (!phoneNumber) return;

    // ============================================
    // Reacciones nativas de WhatsApp (emoji sobre un mensaje).
    // Llegan vía messages.upsert con message.message.reactionMessage en lugar
    // de texto/media. NO son un mensaje propio: son metadata del mensaje
    // original. Las guardamos como un map "reactions" en el doc del mensaje
    // target, sin crear un documento nuevo.
    //
    //   reactionMessage.key.id → id del mensaje al que reaccionan
    //   reactionMessage.text   → emoji ('' = reacción removida)
    //   message.key.fromMe     → quién reacciona (operador vs contacto)
    //
    // En chats 1:1 sólo hay dos reactores posibles, así que usamos las claves
    // 'me' / 'them' — el render en Flutter no necesita resolver JIDs.
    // ============================================
    const reactionMessage = message.message?.reactionMessage;
    if (reactionMessage) {
      const targetMessageId = reactionMessage.key?.id;
      if (!targetMessageId) {
        console.warn(`[Reaction] Sin targetMessageId, ignorando reacción en chat ${phoneNumber}`);
        return;
      }

      const reactorKey = message.key.fromMe ? 'me' : 'them';
      const emoji = reactionMessage.text ?? '';
      const reactionTs = message.messageTimestamp
        ? toNumber(message.messageTimestamp) * 1000
        : Date.now();

      const targetMessageRef = getDb()
        .collection(ACCOUNTS_COLLECTION)
        .doc(accountId)
        .collection('whatsapp_sessions')
        .doc(sessionId)
        .collection('chats')
        .doc(phoneNumber)
        .collection('messages')
        .doc(targetMessageId);

      // Emoji vacío = el usuario removió su reacción → borramos sólo esa entry
      // del map. set+merge sobre objeto anidado conserva las reacciones del
      // otro reactor. Si el doc target aún no existe (race: reacción antes
      // que el mensaje original), set+merge crea un doc parcial que se
      // completará cuando llegue el mensaje real.
      const reactionsPayload = emoji
        ? { [reactorKey]: { emoji, timestamp: admin.firestore.Timestamp.fromDate(new Date(reactionTs)) } }
        : { [reactorKey]: admin.firestore.FieldValue.delete() };

      await targetMessageRef.set({ reactions: reactionsPayload }, { merge: true });

      console.log(
        `[Reaction] ${reactorKey} reaccionó "${emoji || '(removida)'}" sobre ${targetMessageId} en chat ${phoneNumber}`,
      );
      return;
    }

    // ============================================
    // secretEncryptedMessage: ediciones E2E de clientes nuevos de WhatsApp.
    // El contenido editado viene cifrado con el messageSecret del mensaje
    // ORIGINAL (que persistimos al guardarlo). Si logramos descifrar,
    // re-armamos el protocolMessage type 14 en memoria y dejamos que el
    // bloque de abajo haga el merge como si hubiera llegado en texto plano.
    // Si no se puede (mensaje anterior al soporte, llave que no autentica),
    // logueamos y descartamos — nunca burbuja fantasma.
    // ============================================
    const secretEnc = message.message?.secretEncryptedMessage;
    if (secretEnc) {
      if (secretEnc.secretEncType !== SECRET_ENC_TYPE_MESSAGE_EDIT) {
        console.log(`[SecretEdit] type=${secretEnc.secretEncType} no soportado (solo MESSAGE_EDIT) en chat ${phoneNumber}, ignorando`);
        return;
      }
      const targetMessageId = secretEnc.targetMessageKey?.id;
      if (!targetMessageId) {
        console.warn(`[SecretEdit] Sobre sin targetMessageKey.id en chat ${phoneNumber}, ignorando`);
        return;
      }

      const origSnap = await getDb()
        .collection(ACCOUNTS_COLLECTION)
        .doc(accountId)
        .collection('whatsapp_sessions')
        .doc(sessionId)
        .collection('chats')
        .doc(phoneNumber)
        .collection('messages')
        .doc(targetMessageId)
        .get();
      const msgEncKeyB64 = origSnap.exists ? (origSnap.get('messageSecret') as string | undefined) : undefined;
      if (!msgEncKeyB64) {
        console.warn(`[SecretEdit] Mensaje original ${targetMessageId} sin messageSecret persistido (anterior al soporte de ediciones), no se puede descifrar`);
        return;
      }

      const protocolContent = decryptSecretMessageEdit({
        secretEnc,
        messageKey: message.key,
        msgEncKeyB64,
        meId: sock?.user?.id,
        meLid: sock?.user?.lid,
      });
      if (!protocolContent) {
        console.warn(`[SecretEdit] No se pudo descifrar la edición de ${targetMessageId} en chat ${phoneNumber} (ninguna identidad autenticó)`);
        return;
      }

      console.log(`[SecretEdit] Edición descifrada para ${targetMessageId} en chat ${phoneNumber}`);
      message = { ...message, message: protocolContent };
    }

    // ============================================
    // protocolMessage: metadata sobre un mensaje existente.
    // Tipos relevantes (proto.Message.ProtocolMessage.Type):
    //   0  = REVOKE         (eliminar para todos)
    //   14 = MESSAGE_EDIT   (editar mensaje)
    //
    // Política WhatHero: ambos casos se aplican sobre el doc target, sólo si
    // existe (nunca lo crean); NO borramos el mensaje original del cliente.
    // Para revokes preservamos el texto como evidencia (el operador decide
    // manualmente si purgar). Para edits sobreescribimos el texto y marcamos
    // `edited: true`. Las sesiones Cloud API en Coexistencia llegan aquí con
    // el mismo protocolMessage (ver cloudApiService.ts).
    //
    // Cualquier OTRO tipo de protocolMessage (3 = EPHEMERAL_SETTING, 4 = sync,
    // 6 = key-share, etc.) es metadata de configuración del chat, NO conversación.
    // Lo descartamos sin escribir: antes caían al flujo normal y generaban
    // burbujas vacías (el caso clásico al activar mensajes temporales).
    // ============================================
    const protocolMessage = message.message?.protocolMessage;
    if (protocolMessage && protocolMessage.type !== 0 && protocolMessage.type !== 14) {
      console.log(`[Protocol] type=${protocolMessage.type} (metadata no-conversacional) en chat ${phoneNumber}, ignorando`);
      return;
    }
    if (protocolMessage && (protocolMessage.type === 0 || protocolMessage.type === 14)) {
      const targetMessageId = protocolMessage.key?.id;
      if (!targetMessageId) {
        console.warn(`[Protocol] type=${protocolMessage.type} sin targetMessageId en chat ${phoneNumber}, ignorando`);
        return;
      }

      const protocolTs = message.messageTimestamp
        ? toNumber(message.messageTimestamp) * 1000
        : Date.now();
      const actor = message.key.fromMe ? 'me' : 'them';

      const targetMessageRef = getDb()
        .collection(ACCOUNTS_COLLECTION)
        .doc(accountId)
        .collection('whatsapp_sessions')
        .doc(sessionId)
        .collection('chats')
        .doc(phoneNumber)
        .collection('messages')
        .doc(targetMessageId);

      if (protocolMessage.type === 14) {
        // MESSAGE_EDIT: extraemos texto nuevo del payload anidado.
        const editedMessage = protocolMessage.editedMessage;
        const newText = editedMessage?.conversation
          ?? editedMessage?.extendedTextMessage?.text
          ?? editedMessage?.imageMessage?.caption
          ?? editedMessage?.videoMessage?.caption
          ?? editedMessage?.documentMessage?.caption
          ?? '';

        if (!newText) {
          console.warn(`[Edit] ${actor} editó ${targetMessageId} pero el payload no trae texto extraible, ignorando`);
          return;
        }

        // `update`, nunca `set(merge)`: si el original no está guardado (llegó
        // antes de vincular, o el webhook de Cloud llegó desordenado), un merge
        // dejaba un doc parcial sin timestamp y una entrada huérfana en el
        // buscador. Misma regla que los acuses: una edición no crea mensajes.
        try {
          await targetMessageRef.update({
            text: newText,
            edited: true,
            editedAt: admin.firestore.Timestamp.fromDate(new Date(protocolTs)),
          });
        } catch (err) {
          if ((err as any)?.code !== 5) throw err; // 5 = NOT_FOUND
          console.warn(`[Edit] ${actor} editó ${targetMessageId} en chat ${phoneNumber}, pero ese mensaje no está guardado: no se crea`);
          return;
        }

        // Reindexar el texto editado. La entrada de message_index nació al
        // guardar el original, con su timestamp: sólo se refrescan text y
        // searchTokens. `update`: un original anterior al índice no tiene
        // entrada, y crearla a medias dejaría una sin timestamp ni chat.
        // Fire-and-forget.
        getDb()
          .collection(ACCOUNTS_COLLECTION)
          .doc(accountId)
          .collection('whatsapp_sessions')
          .doc(sessionId)
          .collection('message_index')
          .doc(targetMessageId)
          .update({
            text: newText.substring(0, MESSAGE_INDEX_TEXT_MAX),
            searchTokens: buildSearchTokens(newText),
          })
          .catch((e) => {
            if (e?.code !== 5) console.warn(`[MessageIndex] reindex edit ${targetMessageId}:`, e);
          });

        // Si el mensaje editado era el ÚLTIMO del chat, refrescar el preview de
        // la lista (WhatsApp real también lo hace). El timestamp NO se toca:
        // una edición no re-ordena los chats. Para captions de media se
        // conserva el icono del preview original (📷/🎥/📄 + caption nuevo).
        try {
          const chatRef = targetMessageRef.parent.parent;
          if (chatRef) {
            const chatSnap = await chatRef.get();
            if (chatSnap.exists && chatSnap.get('lastMessageId') === targetMessageId) {
              const mediaType = (await targetMessageRef.get()).get('mediaType') as string | undefined;
              const icons: Record<string, string> = { image: '📷', video: '🎥', document: '📄' };
              const icon = mediaType ? icons[mediaType] : undefined;
              const preview = icon ? `${icon} ${newText}` : newText;
              await chatRef.update({ lastMessage: preview.substring(0, 100) });
              console.log(`[Edit] Preview de chat ${phoneNumber} actualizado (el editado era el último mensaje)`);
            }
          }
        } catch (previewErr) {
          // La edición del mensaje ya quedó: un preview desactualizado no
          // justifica romper el flujo del edit.
          console.warn(`[Edit] No se pudo refrescar el preview del chat ${phoneNumber}:`, previewErr);
        }

        console.log(`[Edit] ${actor} editó ${targetMessageId} en chat ${phoneNumber}: "${newText}"`);
        return;
      }

      // REVOKE (type 0): comportamiento depende de quién lo originó.
      //   actor='me'   → fui yo (operador) usando "Eliminar para todos"
      //                  desde WhatHero o desde mi propio WhatsApp. El intento
      //                  era purgarlo, no marcarlo como evidencia → hard-delete.
      //   actor='them' → el cliente lo eliminó en su WhatsApp. Preservamos el
      //                  contenido + banner ámbar (evidencia para el operador).
      if (actor === 'me') {
        await targetMessageRef.delete();
        await recalcChatLastMessage(accountId, sessionId, phoneNumber, targetMessageId);
        deleteMessageIndexEntry(accountId, sessionId, targetMessageId)
          .catch(() => { /* ya logueado en el helper */ });
        console.log(`[Revoke] me eliminó ${targetMessageId} en chat ${phoneNumber} → hard-delete`);
      } else {
        // `update`: un borrado de algo que no tenemos no crea un doc vacío.
        try {
          await targetMessageRef.update({
            revoked: true,
            revokedAt: admin.firestore.Timestamp.fromDate(new Date(protocolTs)),
          });
        } catch (err) {
          if ((err as any)?.code !== 5) throw err; // 5 = NOT_FOUND
          console.warn(`[Revoke] them eliminó ${targetMessageId} en chat ${phoneNumber}, pero ese mensaje no está guardado: no se crea`);
          return;
        }
        console.log(`[Revoke] them eliminó ${targetMessageId} en chat ${phoneNumber} (preservado como evidencia)`);
      }
      return;
    }

    const messageText = message.message?.conversation ||
                        message.message?.extendedTextMessage?.text ||
                        message.message?.imageMessage?.caption ||
                        message.message?.videoMessage?.caption ||
                        message.message?.documentMessage?.caption ||
                        message.message?.documentWithCaptionMessage?.message?.documentMessage?.caption ||
                        '';

    // ============================================
    // Pipeline de medios genérico (Fase 3a):
    // extractMediaInfo() devuelve los campos a persistir si el mensaje contiene
    // image / sticker / document. processMediaAsync() corre fire-and-forget
    // para descargar + subir a Storage + escribir mediaUrl al doc.
    // En sesiones Cloud API, el adaptador puede adjuntar `__cloudMediaFields`
    // ya subidos a Storage y `__extraMessageFields` (ej. metadatos de plantilla).
    // ============================================
    const mediaInfo = extractMediaInfo(message);
    const cloudMediaFields: Record<string, any> | undefined = message.__cloudMediaFields;
    const extraMessageFields: Record<string, any> = message.__extraMessageFields ?? {};
    const mediaFields: Record<string, any> = {
      ...(mediaInfo?.firestoreFields ?? {}),
      ...(cloudMediaFields ?? {}),
    };
    const hasAnyMedia = !!mediaInfo || !!cloudMediaFields?.mediaType;

    // Guardia anti-burbuja-fantasma: si tras desempaquetar no hay ni texto ni
    // media, el mensaje no tiene nada que renderizar (sobres de sistema, payloads
    // desconocidos, etc.). No escribimos el doc para no crear una burbuja vacía.
    // Las reacciones y protocolos 0/14 ya retornaron antes, así que esto sólo
    // atrapa contenido genuinamente vacío.
    if (!messageText.trim() && !hasAnyMedia) {
      console.log(`[Filter] Mensaje sin contenido renderizable en chat ${phoneNumber}, no se persiste`);
      return;
    }

    // Preview que ve el operador en la lista de chats con un icono por tipo.
    const lastMessagePreview = (() => {
      const effectiveMediaType: string | undefined = mediaInfo?.type ?? cloudMediaFields?.mediaType;
      if (!effectiveMediaType) return messageText;
      const isPtt = !!(mediaFields.mediaIsPtt);
      const isGif = !!(mediaFields.mediaIsGif);
      const labels: Record<string, { icon: string; label: string }> = {
        image: { icon: '📷', label: 'Imagen' },
        sticker: { icon: '🏷️', label: 'Sticker' },
        document: { icon: '📄', label: mediaInfo?.fileName ?? cloudMediaFields?.mediaFileName ?? 'Documento' },
        audio: { icon: '🎤', label: isPtt ? 'Nota de voz' : 'Audio' },
        video: { icon: '🎥', label: isGif ? 'GIF' : 'Video' },
      };
      const entry = labels[effectiveMediaType] ?? { icon: '📎', label: 'Archivo' };
      return messageText ? `${entry.icon} ${messageText}` : `${entry.icon} ${entry.label}`;
    })();

    // Use toNumber() to handle potential Long type from protobuf
    const messageTimestamp = message.messageTimestamp ? toNumber(message.messageTimestamp) * 1000 : Date.now();
    const messageId = message.key.id;

    // New path: accounts/{accountId}/whatsapp_sessions/{sessionId}/chats/{chatId}/messages
    const chatDocRef = getDb()
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .doc(sessionId)
      .collection('chats')
      .doc(phoneNumber);

    const messagesSubCollectionRef = chatDocRef.collection('messages');

    // Resolver senderInfo SOLO para mensajes salientes (fromMe).
    // Los entrantes no llevan campos sender (es el cliente del otro lado).
    let senderFields: Record<string, any> = {};
    if (message.key.fromMe) {
      let senderInfo: SenderInfo | undefined = explicitSenderInfo;
      if (!senderInfo) {
        // Buscar la intención registrada por el entry point que envió.
        // Pequeño retry para mitigar race con el await sendMessage del entry
        // point (en la práctica el primer get acierta; este loop es defensa).
        for (let i = 0; i < 3; i++) {
          senderInfo = session.pendingSenders.get(messageId);
          if (senderInfo) break;
          if (i < 2) await new Promise(r => setTimeout(r, 30));
        }
        if (senderInfo) {
          session.pendingSenders.delete(messageId);
        } else {
          // No registrado → enviado desde la app oficial de WhatsApp.
          senderInfo = WHATSAPP_SENDER;
        }
      }
      senderFields = {
        senderType: senderInfo.type,
        senderName: senderInfo.name,
        ...(senderInfo.uid && { senderUid: senderInfo.uid }),
        // La burbuja local de la app se da por enviada al ver este id, aunque
        // el ack se haya perdido (ver sendDedupe.ts).
        ...(senderInfo.tempId && { clientTempId: senderInfo.tempId }),
      };
    }

    // Si el mensaje es una respuesta a otro, snapshot del id + texto preview
    // del mensaje citado. Mensajes sin cita no escriben estos campos (todos
    // los reads en Flutter usan `as String?` → legacy intacto).
    const quoteInfo = extractQuoteInfo(message, botJid);
    const quoteFields = quoteInfo
      ? {
          quotedMessageId: quoteInfo.quotedMessageId,
          quotedText: quoteInfo.quotedText,
          quotedFromMe: quoteInfo.quotedFromMe,
        }
      : {};

    // messageSecret (base64, 32 bytes): llave con la que el autor sellará una
    // eventual edición E2E de ESTE mensaje (secretEncryptedMessage). Sin
    // persistirla, la edición sería indescifrable. Solo la traen clientes nuevos.
    const rawMessageSecret = message.message?.messageContextInfo?.messageSecret;
    const secretFields = rawMessageSecret?.length
      ? { messageSecret: Buffer.from(rawMessageSecret).toString('base64') }
      : {};

    // Llegó por la línea anterior (sigue conectada tras un cambio de número):
    // la burbuja lo marca "a tu número anterior" y la cuenta nueva no puede
    // editarlo, borrarlo para todos ni reaccionarle (no es suyo).
    const viaPreviousLine = session.role === 'previous' && !!session.linkedPhone;
    const previousNumberFields = viaPreviousLine ? { previousNumber: session.linkedPhone } : {};

    // Save message to messages subcollection
    const msgTimestamp = admin.firestore.Timestamp.fromDate(new Date(messageTimestamp));
    await messagesSubCollectionRef.doc(messageId).set({
      id: messageId,
      text: messageText,
      timestamp: msgTimestamp,
      from: message.key.fromMe ? (botJid || 'bot') : phoneNumber,
      fromMe: message.key.fromMe,
      isMedia: hasAnyMedia,
      ...senderFields,
      ...mediaFields,
      ...quoteFields,
      ...secretFields,
      ...previousNumberFields,
      ...extraMessageFields,
    }, { merge: true });

    // Los acuses de entrega de este mensaje encuentran su chat aunque lleguen
    // como `@lid` sin mapeo (ver baileysReceipts.ts). Sólo memoria.
    if (message.key.fromMe) {
      rememberOutgoingChat(accountId, sessionId, messageId, phoneNumber);
    }

    // Indexar al media_index si aplica (imágenes/videos/docs; no audios ni stickers ni gifs).
    // Fire-and-forget — falla silenciosa para no afectar el flujo principal.
    const cachedNameForIndex = session.contactNames?.get(phoneNumber);
    writeMediaIndexEntry({
      accountId,
      sessionId,
      messageId,
      chatId: phoneNumber,
      contactName: cachedNameForIndex ?? null,
      timestamp: msgTimestamp,
      fromMe: !!message.key.fromMe,
      senderType: senderFields.senderType,
      senderName: senderFields.senderName,
      mediaFields,
    }).catch(() => { /* ya logueado en el helper */ });

    // Indexar al message_index para búsqueda de texto (solo si hay texto/caption).
    // Mismo patrón fire-and-forget que media_index.
    writeMessageIndexEntry({
      accountId,
      sessionId,
      messageId,
      chatId: phoneNumber,
      text: messageText,
      contactName: cachedNameForIndex ?? null,
      timestamp: msgTimestamp,
      fromMe: !!message.key.fromMe,
      senderName: senderFields.senderName,
    }).catch(() => { /* ya logueado en el helper */ });

    // Update the chat document with lastMessage (for efficient list display)
    // IMPORTANT: Store the remoteJid so we can use the correct format when replying
    // (e.g., if it's @lid format, we need to use that exact format to send messages)
    // Si tenemos el nombre de agenda en el cache de la sesión, lo incluimos en el
    // mismo write (cero writes adicionales sobre el flujo normal).
    const chatDocPayload: Record<string, any> = {
      phoneNumber,
      remoteJid,
      lastMessage: lastMessagePreview.substring(0, 100),
      lastMessageTimestamp: msgTimestamp,
      lastMessageId: messageId,
      // Dirección del último mensaje: la lista de chats pinta ✓ antes del
      // preview cuando salió de nosotros (estilo WhatsApp). Viaja en este mismo
      // write, así que no cuesta un write extra.
      lastMessageFromMe: !!message.key.fromMe,
      // Registro del último mensaje entrante del cliente para calcular con
      // exactitud la ventana de atención de 24h de Meta Cloud API.
      ...(!message.key.fromMe && { lastIncomingTimestamp: msgTimestamp }),
      createdAt: admin.firestore.FieldValue.serverTimestamp(),
    };
    if (cachedNameForIndex) {
      chatDocPayload.contactName = cachedNameForIndex;
    }
    await chatDocRef.set(chatDocPayload, { merge: true });

    // Foto de perfil del contacto: si le toca revisión, se encola (no espera ni
    // lanza). Va después del `set` porque la revisión sólo escribe con `update`.
    noteChatActivity({ accountId, sessionId, chatId: phoneNumber, remoteJid, session });

    // Also update the session document with the latest lastMessage info
    const sessionDocRef = getDb()
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .doc(sessionId);

    await sessionDocRef.update({
      last_message: lastMessagePreview.substring(0, 100),
      last_message_timestamp: admin.firestore.Timestamp.fromDate(new Date(messageTimestamp)),
      last_chat_id: phoneNumber,
      // `last_sync` es el latido del socket principal (la app lo cruza con
      // `status`): un mensaje de la línea anterior no puede hacerlo pasar por vivo.
      ...(!viaPreviousLine && { last_sync: admin.firestore.Timestamp.now() }),
    });

    console.log(`Message saved for ${phoneNumber} (Account: ${accountId}, Session: ${sessionId})`);

    // Fase 2/3a: dispara descarga + upload del archivo completo en segundo plano.
    // El mensaje ya quedó visible para el operador (con thumbnail si aplica);
    // el full-res aparece apenas termine el upload (vía Firestore stream).
    // En Cloud API (`provider === 'cloud_api'` o `__cloudMediaFields`), el
    // archivo se sube por la vía de Graph API, no con `downloadMediaMessage` de Baileys.
    if (mediaInfo && sock && !cloudMediaFields && session.provider !== 'cloud_api') {
      processMediaAsync(message, mediaInfo, sock, accountId, sessionId, phoneNumber, messageId)
        .catch(err => console.error(`[Media] Error en upload de ${mediaInfo.type} ${messageId}:`, err));
    }
  } catch (error) {
    console.error('Error saving message to Firestore:', error);
  }
}

// Extrae phoneNumber + name del payload de un evento de contacts.
// Devuelve null si no es un contacto procesable (grupo, sin name, etc).
function extractContactInfo(contact: any): { phoneNumber: string; name: string } | null {
  // En Baileys v7, si contact.id es un LID, contact.phoneNumber trae el JID real.
  const rawJid = (contact.phoneNumber ?? contact.id) as string;
  if (!rawJid || rawJid.endsWith('@g.us')) return null;

  const phoneNumber = extractPhoneNumber(rawJid);
  if (!phoneNumber) return null;

  // Solo nos importa 'name' (nombre de agenda).
  // Ignoramos 'notify' (pushName) por decisión de producto.
  if (!contact.name) return null;

  return { phoneNumber, name: contact.name };
}

// Cachea el nombre de agenda en memoria sin tocar Firestore.
// Usado por contacts.upsert (que llega masivamente al conectar).
export function cacheContactName(contact: any, sessionKey: string, sessions: Map<string, SessionData>) {
  const session = sessions.get(sessionKey);
  if (!session) return;

  const info = extractContactInfo(contact);
  if (!info) return;

  session.contactNames.set(info.phoneNumber, info.name);
}

// Aplica un cambio de nombre: cachea + actualiza el chat doc SI existe.
// Usado por contacts.update (deltas reales: renombre en agenda, etc).
// Si el chat no existe, sólo queda en memoria — se persistirá cuando llegue
// un mensaje de ese contacto o en la próxima reconciliación.
export async function applyContactUpdate(contact: any, sessionKey: string, accountId: string, sessions: Map<string, SessionData>) {
  const session = sessions.get(sessionKey);
  if (!session?.sessionId) return;

  const info = extractContactInfo(contact);
  if (!info) return;

  session.contactNames.set(info.phoneNumber, info.name);

  // Intentamos actualizar el chat doc. Si no existe, update() falla con
  // NOT_FOUND (gRPC code 5) — lo silenciamos porque ese es el caso esperado
  // para contactos que aún no tienen chat real.
  try {
    const chatDocRef = getDb()
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .doc(session.sessionId)
      .collection('chats')
      .doc(info.phoneNumber);

    await chatDocRef.update({
      contactName: info.name,
      updatedAt: admin.firestore.FieldValue.serverTimestamp(),
    });
    console.log(`[ContactUpdate] Nombre actualizado en chat existente: ${info.phoneNumber} → ${info.name}`);
  } catch (error: any) {
    // code 5 = NOT_FOUND. Ignorar: el chat no existe, no hay nada que actualizar.
    if (error?.code === 5) return;
    console.error('[ContactUpdate] Error actualizando contact:', error);
  }
}

// Reconciliación post-connect: pagina sobre los chats existentes y escribe
// contactName en aquellos que tienen entrada en el cache pero el doc aún no
// la tiene (o difiere). O(chatsReales) en lugar de O(agendaCompleta).
export async function reconcileContactNames(sessionKey: string, accountId: string, sessions: Map<string, SessionData>) {
  const session = sessions.get(sessionKey);
  if (!session?.sessionId) return;
  if (session.contactNames.size === 0) return;

  const sessionId = session.sessionId;
  const chatsRef = getDb()
    .collection(ACCOUNTS_COLLECTION)
    .doc(accountId)
    .collection('whatsapp_sessions')
    .doc(sessionId)
    .collection('chats');

  let updated = 0;
  let scanned = 0;
  let lastDoc: FirebaseFirestore.QueryDocumentSnapshot | null = null;
  const PAGE_SIZE = 200;

  while (true) {
    let query = chatsRef.orderBy('__name__').limit(PAGE_SIZE);
    if (lastDoc) query = query.startAfter(lastDoc);

    const snap = await query.get();
    if (snap.empty) break;

    const batch = getDb().batch();
    let writesInBatch = 0;

    for (const doc of snap.docs) {
      scanned++;
      const cachedName = session.contactNames.get(doc.id);
      if (!cachedName) continue;
      const currentName = doc.get('contactName');
      if (currentName === cachedName) continue;
      batch.set(doc.ref, {
        contactName: cachedName,
        updatedAt: admin.firestore.FieldValue.serverTimestamp(),
      }, { merge: true });
      writesInBatch++;
      updated++;
    }

    if (writesInBatch > 0) await batch.commit();

    if (snap.size < PAGE_SIZE) break;
    lastDoc = snap.docs[snap.docs.length - 1];
  }

  console.log(`[Reconcile] Sesión ${sessionId}: ${scanned} chats escaneados, ${updated} nombres actualizados.`);
}

// Los internos del equipo guardan su chatId. Si se quedaran apuntando al LID,
// desaparecerían de la conversación consolidada y la bandeja "Para ti"
// abriría un chat que ya no existe.
async function repointInternalMessages(
  accountId: string,
  sessionId: string,
  fromChatId: string,
  toChatId: string,
): Promise<void> {
  const snap = await getDb()
    .collection(ACCOUNTS_COLLECTION)
    .doc(accountId)
    .collection('whatsapp_sessions')
    .doc(sessionId)
    .collection('internal_messages')
    .where('chatId', '==', fromChatId)
    .get();
  if (snap.empty) return;
  const batch = getDb().batch();
  snap.docs.forEach((doc) => batch.update(doc.ref, { chatId: toChatId }));
  await batch.commit();
  console.log(`[Consolidate] ${snap.size} mensajes internos movidos de ${fromChatId} a ${toChatId}`);
}

// La foto del chat LID se queda en su carpeta: se borran SÓLO sus dos archivos.
// Nunca la carpeta `chats/{lid}/`: los mensajes movidos siguen apuntando a su
// media ahí. Lo que sabíamos de los dos chats se olvida para releerlo.
async function forgetMovedContactPhoto(accountId: string, sessionId: string, lid: string, phoneNumber: string) {
  forgetContactPhoto(accountId, sessionId, lid);
  forgetContactPhoto(accountId, sessionId, phoneNumber);
  await deleteContactPhotoFiles(accountId, sessionId, lid).catch((error) => {
    console.warn(`[Consolidate] No se pudo borrar la foto del LID ${lid}:`, error);
  });
}

// Consolidate duplicate chats when LID-to-Phone mapping is discovered
// If a chat exists under a LID identifier, migrate it to the real phone number
export async function consolidateLIDChat(
  accountId: string,
  sessionId: string,
  lid: string,
  phoneNumber: string
) {
  try {
    const db = getDb();

    // Check if a chat exists under the LID
    const lidChatRef = db
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .doc(sessionId)
      .collection('chats')
      .doc(lid);

    const lidChatDoc = await lidChatRef.get();
    if (!lidChatDoc.exists) {
      // No LID chat found, nothing to consolidate
      return;
    }

    const lidChatData = lidChatDoc.data();
    if (!lidChatData) {
      return;
    }
    console.log(`[Consolidate] Found LID chat for ${lid}, consolidating to ${phoneNumber}`);

    // Check if phone number chat already exists
    const phoneChatRef = db
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .doc(sessionId)
      .collection('chats')
      .doc(phoneNumber);

    const phoneChatDoc = await phoneChatRef.get();

    if (phoneChatDoc.exists) {
      // Merge scenario: both chats exist
      console.log(`[Consolidate] Both LID and phone chats exist, merging messages...`);

      // Fetch all messages from LID chat
      const lidMessagesRef = lidChatRef.collection('messages');
      const lidMessagesSnapshot = await lidMessagesRef.get();

      // Move all messages from LID chat to phone chat
      const batch = db.batch();
      lidMessagesSnapshot.docs.forEach((doc) => {
        const messageRef = phoneChatRef.collection('messages').doc(doc.id);
        batch.set(messageRef, doc.data(), { merge: true });
      });
      await batch.commit();

      console.log(`[Consolidate] Migrated ${lidMessagesSnapshot.size} messages from LID ${lid} to ${phoneNumber}`);

      // Delete LID chat document
      await repointInternalMessages(accountId, sessionId, lid, phoneNumber);
      await lidChatRef.delete();
      await forgetMovedContactPhoto(accountId, sessionId, lid, phoneNumber);
      console.log(`[Consolidate] Deleted LID chat document for ${lid}`);
    } else {
      // Simple rename: only LID chat exists
      console.log(`[Consolidate] Phone chat doesn't exist, renaming LID chat to ${phoneNumber}`);

      // Copy all data from LID to phone number. La foto no viaja: sus archivos
      // viven en la carpeta del LID. El chat nuevo la vuelve a pedir.
      const { profilePhoto: _lidPhoto, ...lidChatRest } = lidChatData;
      await phoneChatRef.set(lidChatRest, { merge: true });

      // Fetch and copy all messages
      const lidMessagesRef = lidChatRef.collection('messages');
      const lidMessagesSnapshot = await lidMessagesRef.get();

      const batch = db.batch();
      lidMessagesSnapshot.docs.forEach((doc) => {
        const messageRef = phoneChatRef.collection('messages').doc(doc.id);
        batch.set(messageRef, doc.data());
      });
      await batch.commit();

      // Delete LID chat
      await repointInternalMessages(accountId, sessionId, lid, phoneNumber);
      await lidChatRef.delete();
      await forgetMovedContactPhoto(accountId, sessionId, lid, phoneNumber);
      console.log(`[Consolidate] Renamed LID chat ${lid} → ${phoneNumber}, migrated ${lidMessagesSnapshot.size} messages`);
    }
  } catch (error) {
    console.error(`[Consolidate] Error consolidating LID ${lid}:`, error);
  }
}

// Incrementa el contador de mensajes pendientes de respuesta humana en un chat.
// Se llama cuando la IA NO va a responder (IA off, fuera de horario, discriminador→humano, etc).
export async function incrementUnrespondedCount(
  accountId: string,
  sessionId: string,
  contactPhone: string,
  by: number = 1
) {
  try {
    await getDb()
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .doc(sessionId)
      .collection('chats')
      .doc(contactPhone)
      .set(
        { unresponded_count: admin.firestore.FieldValue.increment(by) },
        { merge: true }
      );
  } catch (error) {
    console.error(`[Unresponded] Error incrementing count for ${contactPhone}:`, error);
  }
}

// Resetea el contador a 0. Se llama cuando el humano responde (CRM o celular físico)
// o cuando la IA termina de responder exitosamente.
// También limpia `marked_pending` (la marca manual de seguimiento): igual que el
// "marcar como no leído" de WhatsApp, cualquier respuesta cierra el pendiente.
export async function resetUnrespondedCount(
  accountId: string,
  sessionId: string,
  contactPhone: string
) {
  try {
    await getDb()
      .collection(ACCOUNTS_COLLECTION)
      .doc(accountId)
      .collection('whatsapp_sessions')
      .doc(sessionId)
      .collection('chats')
      .doc(contactPhone)
      .set({ unresponded_count: 0, marked_pending: false }, { merge: true });
  } catch (error) {
    console.error(`[Unresponded] Error resetting count for ${contactPhone}:`, error);
  }
}

// Get AI config with in-memory caching
export async function getAIConfig(session: SessionData, accountId: string) {
  const now = Date.now();
  if (session.aiConfig && (now - session.aiConfig.loadedAt) < AI_CONFIG_TTL_MS) {
    return session.aiConfig;
  }

  try {
    const sessionDocRef = getDb()
      .collection(ACCOUNTS_COLLECTION).doc(accountId)
      .collection('whatsapp_sessions').doc(session.sessionId!);

    const doc = await sessionDocRef.get();
    const data = doc.data();

    const rawAllowlist = (data?.ai_media_allowlist ?? {}) as Record<string, unknown>;

    session.aiConfig = {
      enabled: data?.ai_enabled ?? false,
      apiKey: data?.ai_api_key ?? '',
      provider: data?.ai_provider ?? 'gemini',
      openaiApiKey: data?.ai_openai_api_key ?? '',
      deepseekApiKey: data?.ai_deepseek_api_key ?? '',
      systemPrompt: data?.ai_system_prompt ?? '',
      responseDelayMs: data?.ai_response_delay_ms ?? 1500,
      model: data?.ai_model ?? 'gemini-2.5-flash',
      activeHours: data?.ai_active_hours,
      // Back-compat: leer del nuevo nombre (`bot_keyword_rules`) y caer al
      // viejo (`ai_keyword_rules`) si todavía no existe el doc migrado.
      // La UI siempre escribe en el nuevo, así que tras el primer guardado
      // del usuario el viejo deja de usarse.
      keywordRules: data?.bot_keyword_rules ?? data?.ai_keyword_rules ?? [],
      discriminator: {
        enabled: data?.ai_discriminator_enabled ?? false,
        prompt: data?.ai_discriminator_prompt ?? '',
      },
      mediaAllowlist: {
        image:    rawAllowlist.image    === true,
        audio:    rawAllowlist.audio    === true,
        video:    rawAllowlist.video    === true,
        document: rawAllowlist.document === true,
      },
      // Default true: es el comportamiento que hace útil la bandeja del
      // teléfono. Quien no lo quiera lo apaga desde Ajustes de Sesión.
      markReadOnReply: data?.mark_read_on_reply ?? true,
      loadedAt: now,
    };

    return session.aiConfig;
  } catch (error) {
    console.error('[AI] Error fetching AI config:', error);
    return {
      enabled: false,
      apiKey: '',
      provider: 'gemini',
      openaiApiKey: '',
      deepseekApiKey: '',
      systemPrompt: '',
      responseDelayMs: 0,
      model: 'gemini-2.5-flash',
      keywordRules: [],
      discriminator: {
        enabled: false,
        prompt: '',
      },
      mediaAllowlist: {
        image: false,
        audio: false,
        video: false,
        document: false,
      },
      // Fallamos cerrado: si no pudimos leer el doc, no tocamos el estado de
      // lectura del teléfono. Se reintenta al vencer el TTL.
      markReadOnReply: false,
      loadedAt: now,
    };
  }
}
