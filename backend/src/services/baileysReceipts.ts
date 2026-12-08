import { jidNormalizedUser } from '@whiskeysockets/baileys';
import { isConversationalJid } from '../utils/phone';
import {
  BAILEYS_STATUS_ERROR,
  DeliveryUpdate,
  baileysReceiptStatus,
  maxDeliveryStatus,
} from './deliveryStatus';

/**
 * Acuses de entrega y lectura de las sesiones QR (Baileys).
 *
 * En chats 1:1 Baileys los emite como `messages.update` con `update.status`
 * numérico (`handleReceipt`); `message-receipt.update` es sólo para grupos y
 * estados, que WhatHero no guarda. Aquí se juntan en una ventana corta y se
 * escriben con `applyDeliveryStatuses`, el único escritor de los dos providers.
 * Ver CLAUDE.md, "✓ Dirección y entrega del mensaje".
 */

// La ventana junta "entregado" + "leído" de un cliente con el chat abierto, y
// los 2-3 chunks de una respuesta de la IA, en una sola transacción por chat.
export const RECEIPT_WINDOW_MS = 1000;
// El acuse puede ganarle al guardado del mensaje: el eco espera la etiqueta del
// remitente y hace tres escrituras, y con backlog la cola de upserts lo atrasa
// segundos. Sin doc no se crea nada: se reintenta y, al tercero, se suelta.
export const RECEIPT_RETRY_DELAYS_MS = [3_000, 10_000, 30_000];

export type ReceiptStatus = 'delivered' | 'read';

export type ParsedReceipt =
  | { kind: 'status'; remoteJid: string; messageId: string; status: ReceiptStatus }
  | { kind: 'error'; remoteJid: string; messageId: string; code: string };

/**
 * Un `messages.update` (o el `status` que trae un upsert) → acuse nuestro.
 * Sólo cuentan los de mensajes que mandamos (`fromMe`): un `read` con
 * `fromMe: false` es nuestro propio teléfono leyendo un entrante. El resto de
 * `messages.update` (ediciones, revokes, encuestas) no trae `status`.
 */
export function parseBaileysReceipt(
  key: { remoteJid?: string | null; id?: string | null; fromMe?: boolean | null } | undefined,
  update: { status?: unknown; messageStubParameters?: unknown } | undefined,
): ParsedReceipt | null {
  if (!key?.fromMe || !key.id || !key.remoteJid) return null;
  if (typeof update?.status !== 'number') return null;
  // El JID del acuse viene crudo: puede traer `:device`.
  const remoteJid = jidNormalizedUser(key.remoteJid);
  if (!remoteJid || !isConversationalJid(remoteJid)) return null;

  if (update.status === BAILEYS_STATUS_ERROR) {
    const params = Array.isArray(update.messageStubParameters) ? update.messageStubParameters : [];
    return { kind: 'error', remoteJid, messageId: key.id, code: String(params[0] ?? 'desconocido') };
  }
  const status = baileysReceiptStatus(update.status);
  return status ? { kind: 'status', remoteJid, messageId: key.id, status } : null;
}

// ---------------------------------------------------------------------------
// Índice en memoria `messageId → chatId` de lo que salió desde que arrancó el
// proceso. Lo llena `saveMessageToFirestore` al guardar cada saliente. Resuelve
// el chat exacto aunque el acuse llegue como `@lid` sin mapeo conocido; tras un
// reinicio se cae a la resolución por JID.
// ---------------------------------------------------------------------------
const OUTGOING_INDEX_MAX = 20_000;
const outgoingChatIndex = new Map<string, string>();

const indexKey = (accountId: string, sessionId: string, messageId: string) =>
  `${accountId}/${sessionId}/${messageId}`;

export function rememberOutgoingChat(accountId: string, sessionId: string, messageId: string, chatId: string): void {
  const key = indexKey(accountId, sessionId, messageId);
  outgoingChatIndex.delete(key);
  outgoingChatIndex.set(key, chatId);
  if (outgoingChatIndex.size > OUTGOING_INDEX_MAX) {
    const oldest = outgoingChatIndex.keys().next().value;
    if (oldest !== undefined) outgoingChatIndex.delete(oldest);
  }
}

export function lookupOutgoingChat(accountId: string, sessionId: string, messageId: string): string | undefined {
  return outgoingChatIndex.get(indexKey(accountId, sessionId, messageId));
}

// ---------------------------------------------------------------------------
// Cola
// ---------------------------------------------------------------------------

export interface ReceiptTarget {
  sessionKey: string;
  accountId: string;
  sessionId: string;
  remoteJid: string;
  messageId: string;
  status: ReceiptStatus;
}

interface PendingReceipt extends ReceiptTarget {
  /** Veces que no se encontró el doc del mensaje. */
  attempts: number;
  dueAt: number;
}

export interface BaileysReceiptsDeps {
  apply(
    target: { accountId: string; sessionId: string; chatId: string },
    updates: DeliveryUpdate[],
  ): Promise<{ missing: string[] }>;
  /** Chat de un JID con la misma resolución que el guardado (LID incluido). */
  resolveChatId(entry: { sessionKey: string; accountId: string; sessionId: string; remoteJid: string }): Promise<string | null>;
  lookupOutgoingChat(accountId: string, sessionId: string, messageId: string): string | undefined;
  isSessionGone(accountId: string, sessionId: string): boolean;
  now(): number;
}

export class BaileysReceipts {
  private readonly pending = new Map<string, PendingReceipt>();
  private timer: ReturnType<typeof setTimeout> | undefined;
  private timerAt = Infinity;
  private flushing = false;

  constructor(private readonly deps: BaileysReceiptsDeps) {}

  /** Cuántos acuses esperan (para tests y diagnóstico). */
  get size(): number {
    return this.pending.size;
  }

  enqueue(receipt: ReceiptTarget): void {
    const key = indexKey(receipt.accountId, receipt.sessionId, receipt.messageId);
    const existing = this.pending.get(key);
    if (existing) {
      // Repetido o desordenado: gana el más avanzado. Si ya esperaba a su doc,
      // sigue esperando.
      existing.status = maxDeliveryStatus(existing.status, receipt.status);
      existing.sessionKey = receipt.sessionKey;
      existing.remoteJid = receipt.remoteJid;
      return;
    }
    const now = this.deps.now();
    this.pending.set(key, { ...receipt, attempts: 0, dueAt: now + RECEIPT_WINDOW_MS });
    this.arm(now + RECEIPT_WINDOW_MS);
  }

  /** Escribe lo que toca ahora. Lo llama el timer. */
  async flush(): Promise<void> {
    if (this.timer) clearTimeout(this.timer);
    this.timer = undefined;
    this.timerAt = Infinity;
    if (this.flushing) return; // el flush en curso reprograma al terminar
    this.flushing = true;
    try {
      const now = this.deps.now();
      // Lo nuevo sale aunque su ventana no haya cerrado (junta más en una
      // transacción); lo que espera a su doc, sólo cuando le toca.
      const due = [...this.pending.values()].filter((p) => p.attempts === 0 || p.dueAt <= now);
      for (const p of due) this.pending.delete(indexKey(p.accountId, p.sessionId, p.messageId));

      const groups = new Map<string, { chatId: string; entries: PendingReceipt[] }>();
      const resolved = new Map<string, string | null>();
      for (const p of due) {
        if (this.deps.isSessionGone(p.accountId, p.sessionId)) continue;
        let chatId: string | null | undefined = this.deps.lookupOutgoingChat(p.accountId, p.sessionId, p.messageId);
        if (!chatId) {
          const jidKey = `${p.accountId}/${p.sessionId}/${p.remoteJid}`;
          if (!resolved.has(jidKey)) {
            resolved.set(jidKey, await this.deps.resolveChatId(p).catch((err) => {
              console.error(`[Receipts] No se pudo resolver el chat de ${p.remoteJid}:`, err);
              return null;
            }));
          }
          chatId = resolved.get(jidKey);
        }
        if (!chatId) continue;
        const groupKey = `${p.accountId}/${p.sessionId}/${chatId}`;
        const group = groups.get(groupKey) ?? { chatId, entries: [] };
        group.entries.push(p);
        groups.set(groupKey, group);
      }

      for (const { chatId, entries } of groups.values()) {
        const { accountId, sessionId } = entries[0];
        try {
          const { missing } = await this.deps.apply(
            { accountId, sessionId, chatId },
            entries.map((e) => ({ messageId: e.messageId, status: e.status })),
          );
          const missingSet = new Set(missing);
          for (const e of entries) if (missingSet.has(e.messageId)) this.retry(e, chatId);
        } catch (err) {
          console.error(`[Receipts] No se pudieron escribir ${entries.length} acuses del chat ${chatId}:`, err);
          for (const e of entries) this.retry(e, chatId);
        }
      }
    } finally {
      this.flushing = false;
      this.armForPending();
    }
  }

  private retry(entry: PendingReceipt, chatId: string): void {
    const attempts = entry.attempts + 1;
    if (attempts > RECEIPT_RETRY_DELAYS_MS.length) {
      console.log(`[Receipts] Sin mensaje ${entry.messageId} en el chat ${chatId} tras ${attempts - 1} reintentos: acuse "${entry.status}" descartado`);
      return;
    }
    const key = indexKey(entry.accountId, entry.sessionId, entry.messageId);
    const dueAt = this.deps.now() + RECEIPT_RETRY_DELAYS_MS[attempts - 1];
    const newer = this.pending.get(key); // llegó otro acuse mientras escribíamos
    this.pending.set(key, {
      ...entry,
      ...(newer && { sessionKey: newer.sessionKey, remoteJid: newer.remoteJid }),
      status: newer ? maxDeliveryStatus(entry.status, newer.status) : entry.status,
      attempts,
      dueAt,
    });
  }

  private armForPending(): void {
    if (this.pending.size === 0) return;
    let earliest = Infinity;
    for (const p of this.pending.values()) earliest = Math.min(earliest, p.dueAt);
    this.arm(Math.max(earliest, this.deps.now()));
  }

  private arm(at: number): void {
    if (this.timer && this.timerAt <= at) return;
    if (this.timer) clearTimeout(this.timer);
    this.timerAt = at;
    this.timer = setTimeout(() => {
      this.flush().catch((err) => console.error('[Receipts] Error en el flush:', err));
    }, Math.max(0, at - this.deps.now()));
  }
}

/** Ack con error de WhatsApp (`handleBadAck`): sólo se registra, ver CLAUDE.md. */
export function logBadAck(sessionId: string, receipt: Extract<ParsedReceipt, { kind: 'error' }>): void {
  console.warn(
    `[Receipts] WhatsApp respondió con error ${receipt.code} al mensaje ${receipt.messageId} (sesión ${sessionId}, chat ${receipt.remoteJid}). No se muestra en la app.`,
  );
}
