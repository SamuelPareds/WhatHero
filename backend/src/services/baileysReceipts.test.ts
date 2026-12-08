import { afterEach, beforeEach, describe, it, mock } from 'node:test';
import assert from 'node:assert/strict';
import {
  BaileysReceipts,
  RECEIPT_RETRY_DELAYS_MS,
  RECEIPT_WINDOW_MS,
  lookupOutgoingChat,
  parseBaileysReceipt,
  rememberOutgoingChat,
  type ReceiptTarget,
} from './baileysReceipts';
import type { DeliveryUpdate } from './deliveryStatus';

// Deja correr lo que quedó pendiente en la cola de microtareas (el flush tiene
// varios `await` encadenados).
const settle = async () => {
  for (let i = 0; i < 10; i++) await new Promise<void>((resolve) => setImmediate(resolve));
};

const JID = '5215511111111@s.whatsapp.net';
const CHAT = '5215511111111';

describe('parseBaileysReceipt', () => {
  const key = { remoteJid: JID, id: 'm1', fromMe: true };

  it('entregado y leído de un mensaje nuestro', () => {
    assert.deepEqual(parseBaileysReceipt(key, { status: 3 }), {
      kind: 'status', remoteJid: JID, messageId: 'm1', status: 'delivered',
    });
    assert.equal((parseBaileysReceipt(key, { status: 4 }) as any).status, 'read');
    assert.equal((parseBaileysReceipt(key, { status: 5 }) as any).status, 'read');
  });

  it('quita el `:device` del JID crudo del acuse', () => {
    const parsed = parseBaileysReceipt({ ...key, remoteJid: '5215511111111:12@s.whatsapp.net' }, { status: 3 });
    assert.equal(parsed?.remoteJid, JID);
  });

  it('nuestro propio teléfono leyendo un entrante (fromMe: false) no es un acuse', () => {
    assert.equal(parseBaileysReceipt({ ...key, fromMe: false }, { status: 4 }), null);
  });

  it('ediciones, revokes y encuestas no traen status', () => {
    assert.equal(parseBaileysReceipt(key, { messageStubParameters: [] }), null);
    assert.equal(parseBaileysReceipt(key, undefined), null);
  });

  it('el ack del servidor (2) no se pinta', () => {
    assert.equal(parseBaileysReceipt(key, { status: 2 }), null);
  });

  it('grupos y estados quedan fuera: no los guardamos', () => {
    assert.equal(parseBaileysReceipt({ ...key, remoteJid: '123@g.us' }, { status: 3 }), null);
    assert.equal(parseBaileysReceipt({ ...key, remoteJid: 'status@broadcast' }, { status: 3 }), null);
  });

  it('un ack con error se reconoce con su código (sólo va al log)', () => {
    assert.deepEqual(parseBaileysReceipt(key, { status: 0, messageStubParameters: ['479'] }), {
      kind: 'error', remoteJid: JID, messageId: 'm1', code: '479',
    });
  });
});

describe('índice messageId → chat', () => {
  it('recuerda el chat de lo que salió, por sesión', () => {
    rememberOutgoingChat('accX', 's1', 'msgX', 'chatX');
    assert.equal(lookupOutgoingChat('accX', 's1', 'msgX'), 'chatX');
    assert.equal(lookupOutgoingChat('accX', 's2', 'msgX'), undefined);
  });
});

describe('BaileysReceipts', () => {
  let clock: number;
  let applied: Array<{ chatId: string; updates: DeliveryUpdate[] }>;
  let missingIds: Set<string>;
  let applyError: Error | null;
  let resolveCalls: string[];
  let indexed: Map<string, string>;
  let gone: boolean;
  let applyGate: Promise<void> | null;
  let receipts: BaileysReceipts;

  const advance = async (ms: number) => {
    clock += ms;
    mock.timers.tick(ms);
    await settle();
  };

  const receipt = (messageId: string, status: ReceiptTarget['status'], remoteJid = JID): ReceiptTarget => ({
    sessionKey: 'sk', accountId: 'acc', sessionId: 's1', remoteJid, messageId, status,
  });

  beforeEach(() => {
    mock.timers.enable({ apis: ['setTimeout'] });
    clock = 0;
    applied = [];
    missingIds = new Set();
    applyError = null;
    resolveCalls = [];
    indexed = new Map();
    gone = false;
    applyGate = null;
    receipts = new BaileysReceipts({
      apply: async ({ chatId }, updates) => {
        applied.push({ chatId, updates });
        if (applyGate) await applyGate;
        if (applyError) throw applyError;
        return { missing: updates.map((u) => u.messageId).filter((id) => missingIds.has(id)) };
      },
      resolveChatId: async ({ remoteJid }) => {
        resolveCalls.push(remoteJid);
        return remoteJid.split('@')[0];
      },
      lookupOutgoingChat: (_a, _s, messageId) => indexed.get(messageId),
      isSessionGone: () => gone,
      now: () => clock,
    });
  });

  afterEach(() => mock.timers.reset());

  it('espera la ventana y junta "entregado" + "leído" del mismo mensaje en una escritura', async () => {
    receipts.enqueue(receipt('m1', 'delivered'));
    await advance(RECEIPT_WINDOW_MS / 2);
    receipts.enqueue(receipt('m1', 'read'));
    await advance(RECEIPT_WINDOW_MS / 2 - 1);
    assert.equal(applied.length, 0);
    await advance(1);
    assert.deepEqual(applied, [{ chatId: CHAT, updates: [{ messageId: 'm1', status: 'read' }] }]);
    assert.equal(receipts.size, 0);
  });

  it('un leído seguido de un entregado tardío se queda en leído', async () => {
    receipts.enqueue(receipt('m1', 'read'));
    receipts.enqueue(receipt('m1', 'delivered'));
    await advance(RECEIPT_WINDOW_MS);
    assert.deepEqual(applied[0].updates, [{ messageId: 'm1', status: 'read' }]);
  });

  it('los chunks de la IA del mismo chat van en una sola escritura y resuelven el JID una vez', async () => {
    receipts.enqueue(receipt('m1', 'read'));
    await advance(200);
    receipts.enqueue(receipt('m2', 'read'));
    receipts.enqueue(receipt('m3', 'read'));
    await advance(RECEIPT_WINDOW_MS);
    assert.equal(applied.length, 1);
    assert.deepEqual(applied[0].updates.map((u) => u.messageId), ['m1', 'm2', 'm3']);
    assert.deepEqual(resolveCalls, [JID]);
  });

  it('dos chats distintos, dos escrituras', async () => {
    receipts.enqueue(receipt('m1', 'delivered'));
    receipts.enqueue(receipt('m2', 'delivered', '5215522222222@s.whatsapp.net'));
    await advance(RECEIPT_WINDOW_MS);
    assert.deepEqual(applied.map((a) => a.chatId).sort(), [CHAT, '5215522222222']);
  });

  it('el índice de salientes gana a la resolución por JID (un @lid sin mapeo)', async () => {
    indexed.set('m1', CHAT);
    receipts.enqueue(receipt('m1', 'read', '99887766@lid'));
    await advance(RECEIPT_WINDOW_MS);
    assert.deepEqual(resolveCalls, []);
    assert.equal(applied[0].chatId, CHAT);
  });

  it('el acuse que le gana al guardado se reintenta a los 3, 10 y 30 s y después se suelta', async () => {
    missingIds.add('m1');
    receipts.enqueue(receipt('m1', 'delivered'));
    await advance(RECEIPT_WINDOW_MS);
    assert.equal(applied.length, 1);

    await advance(RECEIPT_RETRY_DELAYS_MS[0] - 1);
    assert.equal(applied.length, 1);
    await advance(1);
    assert.equal(applied.length, 2);

    await advance(RECEIPT_RETRY_DELAYS_MS[1]);
    assert.equal(applied.length, 3);
    await advance(RECEIPT_RETRY_DELAYS_MS[2]);
    assert.equal(applied.length, 4);

    assert.equal(receipts.size, 0);
    await advance(60_000);
    assert.equal(applied.length, 4);
  });

  it('el reintento encuentra el doc cuando el guardado termina', async () => {
    missingIds.add('m1');
    receipts.enqueue(receipt('m1', 'delivered'));
    await advance(RECEIPT_WINDOW_MS);
    missingIds.clear();
    await advance(RECEIPT_RETRY_DELAYS_MS[0]);
    assert.equal(applied.length, 2);
    assert.equal(receipts.size, 0);
  });

  it('un acuse nuevo mientras espera su doc sube el estado, sin adelantar el reintento', async () => {
    missingIds.add('m1');
    receipts.enqueue(receipt('m1', 'delivered'));
    await advance(RECEIPT_WINDOW_MS);
    receipts.enqueue(receipt('m1', 'read'));
    await advance(RECEIPT_WINDOW_MS);
    assert.equal(applied.length, 1);
    missingIds.clear();
    await advance(RECEIPT_RETRY_DELAYS_MS[0] - RECEIPT_WINDOW_MS);
    assert.deepEqual(applied[1].updates, [{ messageId: 'm1', status: 'read' }]);
  });

  it('un error de Firestore también se reintenta', async () => {
    applyError = new Error('contention');
    receipts.enqueue(receipt('m1', 'read'));
    await advance(RECEIPT_WINDOW_MS);
    applyError = null;
    await advance(RECEIPT_RETRY_DELAYS_MS[0]);
    assert.equal(applied.length, 2);
    assert.equal(receipts.size, 0);
  });

  it('una sesión eliminada no escribe nada', async () => {
    gone = true;
    receipts.enqueue(receipt('m1', 'read'));
    await advance(RECEIPT_WINDOW_MS);
    assert.equal(applied.length, 0);
    assert.equal(receipts.size, 0);
  });

  it('no corre dos flushes a la vez: lo que llega durante una escritura sale después', async () => {
    let release!: () => void;
    applyGate = new Promise<void>((resolve) => { release = resolve; });
    receipts.enqueue(receipt('m1', 'delivered'));
    await advance(RECEIPT_WINDOW_MS);
    assert.equal(applied.length, 1);

    receipts.enqueue(receipt('m2', 'delivered'));
    await advance(RECEIPT_WINDOW_MS * 3);
    assert.equal(applied.length, 1); // el primero sigue escribiendo

    applyGate = null;
    release();
    await settle();
    await advance(RECEIPT_WINDOW_MS);
    assert.equal(applied.length, 2);
    assert.deepEqual(applied[1].updates, [{ messageId: 'm2', status: 'delivered' }]);
  });

  it('sin nada pendiente no deja timers armados', async () => {
    receipts.enqueue(receipt('m1', 'read'));
    await advance(RECEIPT_WINDOW_MS);
    assert.equal(receipts.size, 0);
    await advance(120_000);
    assert.equal(applied.length, 1);
  });
});
