import * as admin from 'firebase-admin';
import { ACCOUNTS_COLLECTION } from '../config/env';
import { appendCustomerEdit, CUSTOMER_EDIT_WINDOW_MS, pickEditedCandidate } from './customerEdits';

function toMillis(value: unknown): number | undefined {
  if (value && typeof (value as admin.firestore.Timestamp).toMillis === 'function') {
    return (value as admin.firestore.Timestamp).toMillis();
  }
  return undefined;
}

/**
 * Anota en el chat que el cliente editó un mensaje que la API oficial no
 * muestra (`customer_edits`) y lo devuelve a Pendientes. La app lo pinta como
 * una línea en la conversación, por tiempo.
 *
 * No va en `messages/`: todo lo que lee ahí (la IA, los pendientes, la lista,
 * el buscador, la ventana de 24 h) lo tomaría como palabras del cliente.
 * Nunca crea el chat: si no existe, no hay conversación donde avisar.
 */
export async function recordUnseenCustomerEdit(
  db: admin.firestore.Firestore,
  p: { accountId: string; sessionId: string; chatId: string; editId: string; editedAtMs: number },
): Promise<void> {
  const chatRef = db
    .collection(ACCOUNTS_COLLECTION)
    .doc(p.accountId)
    .collection('whatsapp_sessions')
    .doc(p.sessionId)
    .collection('chats')
    .doc(p.chatId);

  // Rango sobre un solo campo: no necesita índice compuesto. Son los mensajes
  // de unos minutos, casi siempre un puñado.
  const recent = await chatRef
    .collection('messages')
    .where('timestamp', '>=', admin.firestore.Timestamp.fromMillis(p.editedAtMs - CUSTOMER_EDIT_WINDOW_MS))
    .where('timestamp', '<=', admin.firestore.Timestamp.fromMillis(p.editedAtMs))
    .get();
  const candidate = pickEditedCandidate(
    recent.docs.map((d) => ({
      id: d.id,
      fromMe: d.get('fromMe') === true,
      text: String(d.get('text') ?? ''),
      timestampMs: toMillis(d.get('timestamp')),
      revoked: d.get('revoked') === true,
      mediaType: (d.get('mediaType') as string | undefined) ?? undefined,
    })),
    p.editedAtMs,
  );

  const entry = {
    id: p.editId,
    at: admin.firestore.Timestamp.fromMillis(p.editedAtMs),
    ...(candidate.kind === 'one' && { messageId: candidate.messageId, preview: candidate.preview }),
    ...(candidate.kind === 'range' && {
      from: admin.firestore.Timestamp.fromMillis(candidate.fromMs),
      to: admin.firestore.Timestamp.fromMillis(candidate.toMs),
    }),
  };

  const outcome = await db.runTransaction(async (tx) => {
    const chat = await tx.get(chatRef);
    if (!chat.exists) return 'no_chat' as const;
    const next = appendCustomerEdit(chat.get('customer_edits'), entry);
    if (!next) return 'duplicate' as const;
    // Pendiente: alguien tiene que mirar qué cambió (una fecha, una hora).
    // Responder o "Listo" lo limpian, como cualquier marca manual.
    tx.update(chatRef, { customer_edits: next, marked_pending: true });
    return 'ok' as const;
  });

  if (outcome === 'no_chat') {
    console.warn(`[CustomerEdit] El cliente editó un mensaje en ${p.chatId}, pero el chat no existe: no se anota`);
  } else if (outcome === 'ok') {
    const which =
      candidate.kind === 'one'
        ? `«${candidate.preview}» (${candidate.messageId})`
        : candidate.kind === 'range'
          ? 'uno de varios mensajes recientes'
          : 'un mensaje que no tenemos guardado';
    console.log(`[CustomerEdit] El cliente editó ${which} en chat ${p.chatId}: la API oficial no muestra el cambio`);
  }
}
