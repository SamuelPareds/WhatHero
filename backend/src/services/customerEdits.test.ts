import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  appendCustomerEdit,
  CUSTOMER_EDIT_WINDOW_MS,
  editPreview,
  MAX_CUSTOMER_EDITS,
  MessageForEdit,
  pickEditedCandidate,
} from './customerEdits';

const EDIT_AT = 1_000_000_000;
const MIN = 60_000;

const incoming = (id: string, minutesBefore: number, over: Partial<MessageForEdit> = {}): MessageForEdit => ({
  id,
  fromMe: false,
  text: `texto ${id}`,
  timestampMs: EDIT_AT - minutesBefore * MIN,
  ...over,
});

describe('qué mensaje editó el cliente', () => {
  it('un solo mensaje editable en la ventana: es ése', () => {
    const result = pickEditedCandidate(
      [incoming('a', 3, { text: 'Nos vemos el martes' })],
      EDIT_AT,
    );
    assert.deepEqual(result, { kind: 'one', messageId: 'a', preview: 'Nos vemos el martes' });
  });

  it('varios editables: sólo se sabe entre qué horas', () => {
    const result = pickEditedCandidate([incoming('a', 10), incoming('b', 2)], EDIT_AT);
    assert.deepEqual(result, { kind: 'range', fromMs: EDIT_AT - 10 * MIN, toMs: EDIT_AT - 2 * MIN });
  });

  it('lo nuestro, lo borrado, lo vacío, los audios y los stickers no cuentan', () => {
    const result = pickEditedCandidate(
      [
        incoming('mio', 1, { fromMe: true }),
        incoming('borrado', 1, { revoked: true }),
        incoming('vacio', 1, { text: '   ' }),
        incoming('audio', 1, { mediaType: 'audio' }),
        incoming('sticker', 1, { mediaType: 'sticker' }),
        incoming('foto', 1, { mediaType: 'image', text: 'pie de foto' }),
      ],
      EDIT_AT,
    );
    assert.deepEqual(result, { kind: 'one', messageId: 'foto', preview: 'pie de foto' });
  });

  it('fuera de la ventana de edición no cuenta; sin candidatos no se nombra ninguno', () => {
    const viejo = incoming('viejo', CUSTOMER_EDIT_WINDOW_MS / MIN + 1);
    const despues = { ...incoming('despues', 0), timestampMs: EDIT_AT + 1 };
    const sinHora = { ...incoming('sin_hora', 0), timestampMs: undefined };
    assert.deepEqual(pickEditedCandidate([viejo, despues, sinHora], EDIT_AT), { kind: 'none' });
  });

  it('el borde de la ventana sí cuenta', () => {
    const borde = { ...incoming('borde', 0), timestampMs: EDIT_AT - CUSTOMER_EDIT_WINDOW_MS };
    assert.equal(pickEditedCandidate([borde], EDIT_AT).kind, 'one');
  });

  it('el preview va en una línea y cortado', () => {
    assert.equal(editPreview('  Hola\n\nmañana  a las 5 '), 'Hola mañana a las 5');
    const largo = editPreview('x'.repeat(200));
    assert.equal(largo.length, 60);
    assert.ok(largo.endsWith('…'));
  });
});

describe('la lista de ediciones del chat', () => {
  it('agrega al final y conserva las más nuevas', () => {
    const current = Array.from({ length: MAX_CUSTOMER_EDITS }, (_, i) => ({ id: `e${i}` }));
    const next = appendCustomerEdit(current, { id: 'nueva' });
    assert.ok(next);
    assert.equal(next.length, MAX_CUSTOMER_EDITS);
    assert.equal(next[0].id, 'e1');
    assert.equal(next[next.length - 1].id, 'nueva');
  });

  it('una edición repetida (reintento de Meta) no se agrega dos veces', () => {
    assert.equal(appendCustomerEdit([{ id: 'wamid.1' }], { id: 'wamid.1' }), null);
  });

  it('un campo roto o ausente empieza de cero', () => {
    assert.deepEqual(appendCustomerEdit(undefined, { id: 'a' }), [{ id: 'a' }]);
    assert.deepEqual(appendCustomerEdit('basura', { id: 'a' }), [{ id: 'a' }]);
  });
});
