/**
 * Reglas puras de los acuses de entrega (✓ / ✓✓ gris / ✓✓ aqua), para las dos
 * vías: Cloud API (webhook de Meta) y QR (`messages.update` de Baileys).
 *
 * La única escritura vive en `deliveryStatusService.ts`; aquí sólo se decide qué
 * escribir, para poder probarlo sin Firestore. Ver CLAUDE.md, "✓ Dirección y
 * entrega del mensaje".
 */

export type DeliveryStatus = 'sent' | 'delivered' | 'read' | 'failed';

// Orden de los acuses. `failed` es terminal: en Cloud API sólo llega en lugar de
// los otros, nunca después de un `delivered`. En QR no se escribe (sólo va al
// log, ver `baileysReceipts.ts`).
const DELIVERY_RANK: Record<string, number> = { sent: 1, delivered: 2, read: 3, failed: 4 };

/**
 * ¿`next` avanza el estado de entrega? Los acuses llegan desordenados (Meta lo
 * avisa, y el buffer de eventos de Baileys se queda con el último aunque sea
 * menor), y un `delivered` tardío que pisara un `read` volvería gris la ✓✓
 * aqua. Un estado desconocido no se aplica.
 */
export function isDeliveryStatusAdvance(current: unknown, next: string): boolean {
  return (DELIVERY_RANK[next] ?? 0) > (DELIVERY_RANK[String(current)] ?? 0);
}

/** El más avanzado de los dos (para juntar acuses repetidos del mismo mensaje). */
export function maxDeliveryStatus<T extends string>(a: T, b: T): T {
  return isDeliveryStatusAdvance(a, b) ? b : a;
}

// `proto.WebMessageInfo.Status` de Baileys: ERROR=0, PENDING=1, SERVER_ACK=2,
// DELIVERY_ACK=3, READ=4, PLAYED=5. Copiado para no cargar el proto en las reglas.
export const BAILEYS_STATUS_ERROR = 0;
const BAILEYS_STATUS_DELIVERY_ACK = 3;
const BAILEYS_STATUS_READ = 4;
const BAILEYS_STATUS_PLAYED = 5;

/**
 * Estado numérico de Baileys → el nuestro. `SERVER_ACK` (2) no se escribe: que
 * el mensaje esté en Firestore ya es la ✓ sola. `PLAYED` (un audio escuchado)
 * es una lectura más.
 */
export function baileysReceiptStatus(status: unknown): 'delivered' | 'read' | null {
  if (status === BAILEYS_STATUS_DELIVERY_ACK) return 'delivered';
  if (status === BAILEYS_STATUS_READ || status === BAILEYS_STATUS_PLAYED) return 'read';
  return null;
}

export interface DeliveryUpdate {
  messageId: string;
  status: string;
  /** Motivo, sólo con `failed`. */
  error?: string;
}

export interface StoredMessage {
  id: string;
  exists: boolean;
  deliveryStatus?: unknown;
  /** `timestamp` del doc en ms. */
  timestampMs?: number;
}

export interface LastMessageDelivery {
  id: string;
  status: string;
  /** `timestamp` del mensaje en ms. */
  ts: number;
}

export interface StoredChat {
  exists: boolean;
  lastMessageId?: unknown;
  lastMessageTimestampMs?: number;
  lastMessageDelivery?: Partial<LastMessageDelivery> | null;
}

export interface DeliveryWritePlan {
  messagePatches: Map<string, Record<string, unknown>>;
  /** Nuevo `lastMessageDelivery` del chat, si cambia. */
  chatDelivery?: LastMessageDelivery;
  /** Ids sin doc: el acuse llegó antes que el guardado, o no es un mensaje. */
  missing: string[];
}

/**
 * Qué escribir para un grupo de acuses de un mismo chat.
 *
 * Mensaje: sólo si el estado avanza. Nunca se crea un doc: un `set(merge)`
 * resucitaría un mensaje borrado o escribiría sobre una lápida.
 *
 * Chat (`lastMessageDelivery`, para la palomita de la lista): lleva el `id` del
 * mensaje y la app sólo lo pinta si coincide con `lastMessageId`. Así un
 * mensaje nuevo nunca hereda el ✓✓ del anterior, y `saveMessageToFirestore` no
 * tiene que tocarlo. Candidato: el mensaje actualizado que ya es el último del
 * chat, o uno más nuevo que el último que el chat conoce (su guardado todavía
 * no escribió el chat; el `id` lo empareja después). Nunca retrocede en el
 * tiempo, y para el mismo mensaje sólo avanza. `sent` no se escribe: es la ✓
 * que la lista ya pinta.
 */
export function planDeliveryWrite(input: {
  messages: StoredMessage[];
  chat: StoredChat;
  incoming: DeliveryUpdate[];
}): DeliveryWritePlan {
  const { messages, chat, incoming } = input;

  // Un mismo id puede venir más de una vez: gana el más avanzado.
  const best = new Map<string, DeliveryUpdate>();
  for (const u of incoming) {
    if (!(u.status in DELIVERY_RANK)) continue;
    const prev = best.get(u.messageId);
    if (!prev || isDeliveryStatusAdvance(prev.status, u.status)) best.set(u.messageId, u);
  }

  const byId = new Map(messages.map((m) => [m.id, m]));
  const messagePatches = new Map<string, Record<string, unknown>>();
  const missing: string[] = [];
  const advanced: Array<{ id: string; status: string; ts?: number }> = [];

  for (const [id, u] of best) {
    const stored = byId.get(id);
    if (!stored?.exists) {
      missing.push(id);
      continue;
    }
    if (!isDeliveryStatusAdvance(stored.deliveryStatus, u.status)) continue;
    const patch: Record<string, unknown> = { deliveryStatus: u.status };
    if (u.status === 'failed' && u.error) patch.deliveryError = u.error;
    messagePatches.set(id, patch);
    advanced.push({ id, status: u.status, ts: stored.timestampMs });
  }

  return { messagePatches, chatDelivery: chatDeliveryFor(chat, advanced), missing };
}

function chatDeliveryFor(
  chat: StoredChat,
  advanced: Array<{ id: string; status: string; ts?: number }>,
): LastMessageDelivery | undefined {
  if (!chat.exists) return undefined;
  const shown = advanced.filter((a) => a.status !== 'sent' && typeof a.ts === 'number');

  let candidate = shown.find((a) => a.id === chat.lastMessageId);
  if (!candidate) {
    const chatTs = chat.lastMessageTimestampMs ?? 0;
    const newer = shown.filter((a) => a.ts! > chatTs).sort((a, b) => b.ts! - a.ts!);
    // Dos mensajes del mismo instante: no sabemos cuál quedará de último.
    if (newer.length > 1 && newer[0].ts === newer[1].ts) return undefined;
    candidate = newer[0];
  }
  if (!candidate) return undefined;

  const current = chat.lastMessageDelivery;
  if (current?.id === candidate.id) {
    if (!isDeliveryStatusAdvance(current.status, candidate.status)) return undefined;
  } else if (typeof current?.ts === 'number' && candidate.ts! < current.ts) {
    return undefined;
  }
  return { id: candidate.id, status: candidate.status, ts: candidate.ts! };
}
