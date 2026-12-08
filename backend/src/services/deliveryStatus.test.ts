import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  baileysReceiptStatus,
  isDeliveryStatusAdvance,
  maxDeliveryStatus,
  planDeliveryWrite,
  StoredChat,
  StoredMessage,
} from './deliveryStatus';

const msg = (id: string, ts: number, deliveryStatus?: string): StoredMessage => ({
  id,
  exists: true,
  timestampMs: ts,
  deliveryStatus,
});

const chat = (over: Partial<StoredChat> = {}): StoredChat => ({
  exists: true,
  lastMessageId: 'm1',
  lastMessageTimestampMs: 1000,
  ...over,
});

describe('estados de Baileys', () => {
  it('3 es entregado; 4 y 5 (audio escuchado) son leído', () => {
    assert.equal(baileysReceiptStatus(3), 'delivered');
    assert.equal(baileysReceiptStatus(4), 'read');
    assert.equal(baileysReceiptStatus(5), 'read');
  });

  it('el ack del servidor (2), pendiente (1) y error (0) no son acuses que se pinten', () => {
    assert.equal(baileysReceiptStatus(2), null);
    assert.equal(baileysReceiptStatus(1), null);
    assert.equal(baileysReceiptStatus(0), null);
    assert.equal(baileysReceiptStatus(undefined), null);
    assert.equal(baileysReceiptStatus('4'), null);
  });

  it('de dos acuses del mismo mensaje gana el más avanzado', () => {
    assert.equal(maxDeliveryStatus('delivered', 'read'), 'read');
    assert.equal(maxDeliveryStatus('read', 'delivered'), 'read');
    assert.equal(isDeliveryStatusAdvance('read', 'read'), false);
  });
});

describe('planDeliveryWrite: el mensaje', () => {
  it('avanza y escribe sólo el estado', () => {
    const plan = planDeliveryWrite({
      messages: [msg('m1', 1000)],
      chat: chat(),
      incoming: [{ messageId: 'm1', status: 'delivered' }],
    });
    assert.deepEqual(plan.messagePatches.get('m1'), { deliveryStatus: 'delivered' });
    assert.deepEqual(plan.missing, []);
  });

  it('un delivered tardío no pisa un read', () => {
    const plan = planDeliveryWrite({
      messages: [msg('m1', 1000, 'read')],
      chat: chat({ lastMessageDelivery: { id: 'm1', status: 'read', ts: 1000 } }),
      incoming: [{ messageId: 'm1', status: 'delivered' }],
    });
    assert.equal(plan.messagePatches.size, 0);
    assert.equal(plan.chatDelivery, undefined);
  });

  it('el mismo id repetido en el lote: gana el más avanzado, en cualquier orden', () => {
    const plan = planDeliveryWrite({
      messages: [msg('m1', 1000)],
      chat: chat(),
      incoming: [
        { messageId: 'm1', status: 'read' },
        { messageId: 'm1', status: 'delivered' },
      ],
    });
    assert.deepEqual(plan.messagePatches.get('m1'), { deliveryStatus: 'read' });
  });

  it('sin doc no escribe nada y lo devuelve para reintentar', () => {
    const plan = planDeliveryWrite({
      messages: [{ id: 'm9', exists: false }],
      chat: chat(),
      incoming: [{ messageId: 'm9', status: 'delivered' }],
    });
    assert.equal(plan.messagePatches.size, 0);
    assert.deepEqual(plan.missing, ['m9']);
    assert.equal(plan.chatDelivery, undefined);
  });

  it('el motivo viaja sólo con failed', () => {
    const plan = planDeliveryWrite({
      messages: [msg('m1', 1000, 'sent'), msg('m2', 900, 'sent')],
      chat: chat(),
      incoming: [
        { messageId: 'm1', status: 'failed', error: '[Meta #131026] No es WhatsApp' },
        { messageId: 'm2', status: 'delivered', error: 'no debería viajar' },
      ],
    });
    assert.deepEqual(plan.messagePatches.get('m1'), {
      deliveryStatus: 'failed',
      deliveryError: '[Meta #131026] No es WhatsApp',
    });
    assert.deepEqual(plan.messagePatches.get('m2'), { deliveryStatus: 'delivered' });
  });

  it('un estado desconocido se ignora', () => {
    const plan = planDeliveryWrite({
      messages: [msg('m1', 1000)],
      chat: chat(),
      incoming: [{ messageId: 'm1', status: 'played' }],
    });
    assert.equal(plan.messagePatches.size, 0);
    assert.deepEqual(plan.missing, []);
  });
});

describe('planDeliveryWrite: la palomita de la lista (lastMessageDelivery)', () => {
  it('el último mensaje del chat la actualiza', () => {
    const plan = planDeliveryWrite({
      messages: [msg('m1', 1000)],
      chat: chat(),
      incoming: [{ messageId: 'm1', status: 'read' }],
    });
    assert.deepEqual(plan.chatDelivery, { id: 'm1', status: 'read', ts: 1000 });
  });

  it('un mensaje viejo no la toca (el cliente leyó todo el chat de un jalón)', () => {
    const plan = planDeliveryWrite({
      messages: [msg('m0', 500), msg('m1', 1000)],
      chat: chat(),
      incoming: [
        { messageId: 'm0', status: 'read' },
        { messageId: 'm1', status: 'read' },
      ],
    });
    assert.equal(plan.messagePatches.size, 2);
    assert.deepEqual(plan.chatDelivery, { id: 'm1', status: 'read', ts: 1000 });
  });

  it('sólo un mensaje viejo en el lote: no hay palomita que cambiar', () => {
    const plan = planDeliveryWrite({
      messages: [msg('m0', 500)],
      chat: chat(),
      incoming: [{ messageId: 'm0', status: 'read' }],
    });
    assert.equal(plan.chatDelivery, undefined);
  });

  it('un mensaje más nuevo que el chat: el guardado todavía no escribió el chat', () => {
    const plan = planDeliveryWrite({
      messages: [msg('m2', 2000)],
      chat: chat(),
      incoming: [{ messageId: 'm2', status: 'delivered' }],
    });
    assert.deepEqual(plan.chatDelivery, { id: 'm2', status: 'delivered', ts: 2000 });
  });

  it('dos más nuevos del mismo instante: no sabemos cuál quedará de último, no se toca', () => {
    const plan = planDeliveryWrite({
      messages: [msg('m2', 2000), msg('m3', 2000)],
      chat: chat(),
      incoming: [
        { messageId: 'm2', status: 'delivered' },
        { messageId: 'm3', status: 'delivered' },
      ],
    });
    assert.equal(plan.chatDelivery, undefined);
  });

  it('para el mismo mensaje sólo avanza', () => {
    const plan = planDeliveryWrite({
      messages: [msg('m1', 1000, 'sent')],
      chat: chat({ lastMessageDelivery: { id: 'm1', status: 'read', ts: 1000 } }),
      incoming: [{ messageId: 'm1', status: 'delivered' }],
    });
    // El doc del mensaje decía `sent` (avanza), pero la lista ya dice leído.
    assert.deepEqual(plan.messagePatches.get('m1'), { deliveryStatus: 'delivered' });
    assert.equal(plan.chatDelivery, undefined);
  });

  it('nunca retrocede a un mensaje más viejo que el que ya muestra', () => {
    const plan = planDeliveryWrite({
      messages: [msg('m1', 1000)],
      chat: chat({ lastMessageDelivery: { id: 'm2', status: 'delivered', ts: 2000 } }),
      incoming: [{ messageId: 'm1', status: 'read' }],
    });
    assert.equal(plan.chatDelivery, undefined);
  });

  it('sent no se escribe en el chat: la lista ya pinta la ✓', () => {
    const plan = planDeliveryWrite({
      messages: [msg('m1', 1000)],
      chat: chat(),
      incoming: [{ messageId: 'm1', status: 'sent' }],
    });
    assert.deepEqual(plan.messagePatches.get('m1'), { deliveryStatus: 'sent' });
    assert.equal(plan.chatDelivery, undefined);
  });

  it('sin doc del chat no se escribe en el chat', () => {
    const plan = planDeliveryWrite({
      messages: [msg('m1', 1000)],
      chat: { exists: false },
      incoming: [{ messageId: 'm1', status: 'read' }],
    });
    assert.equal(plan.messagePatches.size, 1);
    assert.equal(plan.chatDelivery, undefined);
  });
});
