import * as admin from 'firebase-admin';
import { ACCOUNTS_COLLECTION } from '../config/env';
import { DeliveryUpdate, LastMessageDelivery, planDeliveryWrite } from './deliveryStatus';

// Un acuse de lectura trae todos los ids que el cliente leyó de un jalón (abrir
// un chat con 200 mensajes sin leer). Partimos para no acercarnos al tope de
// escrituras de una transacción.
const MAX_IDS_PER_TRANSACTION = 100;

function toMillis(value: unknown): number | undefined {
  if (value && typeof (value as admin.firestore.Timestamp).toMillis === 'function') {
    return (value as admin.firestore.Timestamp).toMillis();
  }
  return typeof value === 'number' ? value : undefined;
}

/**
 * El único escritor de `deliveryStatus` (doc del mensaje) y de
 * `lastMessageDelivery` (doc del chat), para Cloud API y para QR. Aplica en una
 * transacción las reglas de `planDeliveryWrite`: sólo avanza y nunca crea docs.
 *
 * Devuelve los ids sin doc, para que quien llama decida si reintentar.
 */
export async function applyDeliveryStatuses(
  db: admin.firestore.Firestore,
  target: { accountId: string; sessionId: string; chatId: string; updates: DeliveryUpdate[] },
): Promise<{ missing: string[] }> {
  const { accountId, sessionId, chatId, updates } = target;
  const chatRef = db
    .collection(ACCOUNTS_COLLECTION)
    .doc(accountId)
    .collection('whatsapp_sessions')
    .doc(sessionId)
    .collection('chats')
    .doc(chatId);

  const ids = [...new Set(updates.map((u) => u.messageId).filter(Boolean))];
  const missing: string[] = [];

  for (let i = 0; i < ids.length; i += MAX_IDS_PER_TRANSACTION) {
    const chunkIds = ids.slice(i, i + MAX_IDS_PER_TRANSACTION);
    const chunkSet = new Set(chunkIds);
    const msgRefs = chunkIds.map((id) => chatRef.collection('messages').doc(id));

    const chunkMissing = await db.runTransaction(async (tx) => {
      const [chatSnap, ...msgSnaps] = await tx.getAll(chatRef, ...msgRefs);
      const plan = planDeliveryWrite({
        messages: msgSnaps.map((snap, idx) => ({
          id: chunkIds[idx],
          exists: snap.exists,
          deliveryStatus: snap.exists ? snap.get('deliveryStatus') : undefined,
          timestampMs: snap.exists ? toMillis(snap.get('timestamp')) : undefined,
        })),
        chat: {
          exists: chatSnap.exists,
          lastMessageId: chatSnap.exists ? chatSnap.get('lastMessageId') : undefined,
          lastMessageTimestampMs: chatSnap.exists ? toMillis(chatSnap.get('lastMessageTimestamp')) : undefined,
          lastMessageDelivery: chatSnap.exists
            ? (chatSnap.get('lastMessageDelivery') as Partial<LastMessageDelivery> | undefined)
            : undefined,
        },
        incoming: updates.filter((u) => chunkSet.has(u.messageId)),
      });

      for (const [id, patch] of plan.messagePatches) {
        tx.update(msgRefs[chunkIds.indexOf(id)], patch);
      }
      if (plan.chatDelivery) {
        tx.update(chatRef, { lastMessageDelivery: plan.chatDelivery });
      }
      return plan.missing;
    });
    missing.push(...chunkMissing);
  }

  return { missing };
}
