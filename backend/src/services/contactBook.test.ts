import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  AGENDA_NAME_MAX,
  applyAgendaEntries,
  chatIdsForEntry,
  cleanAgendaName,
  lidOfRemoteJid,
  lookupAgendaName,
  parseAgendaContact,
  parseAgendaFile,
  serializeAgenda,
} from './contactBook';
import { AGENDA_APP_STATE_COLLECTION, captureFullAgenda } from './contactBookService';

const noLid = () => undefined;

describe('cleanAgendaName', () => {
  it('recorta y junta espacios', () => {
    assert.equal(cleanAgendaName('  Ana   López \n'), 'Ana López');
  });
  it('vacío o no texto es null', () => {
    assert.equal(cleanAgendaName('   '), null);
    assert.equal(cleanAgendaName(undefined), null);
    assert.equal(cleanAgendaName(42), null);
  });
  it('corta en el tope', () => {
    assert.equal(cleanAgendaName('a'.repeat(300))!.length, AGENDA_NAME_MAX);
  });
});

describe('parseAgendaContact', () => {
  it('contacto por teléfono', () => {
    assert.deepEqual(parseAgendaContact({ id: '5215512345678@s.whatsapp.net', name: 'Ana' }, noLid), {
      name: 'Ana',
      pn: '5215512345678',
    });
  });

  it('id LID con pnJid: guarda las dos llaves', () => {
    const entry = parseAgendaContact(
      { id: '25370657083508@lid', name: 'Ana', phoneNumber: '5215637065184@s.whatsapp.net' },
      noLid,
    );
    assert.deepEqual(entry, { name: 'Ana', pn: '5215637065184', lid: '25370657083508' });
  });

  it('id teléfono con lidJid', () => {
    const entry = parseAgendaContact(
      { id: '5215637065184@s.whatsapp.net', name: 'Ana', lid: '25370657083508@lid' },
      noLid,
    );
    assert.deepEqual(entry, { name: 'Ana', pn: '5215637065184', lid: '25370657083508' });
  });

  it('LID sin pnJid se resuelve con el mapa conocido', () => {
    const entry = parseAgendaContact({ id: '25370657083508@lid', name: 'Ana' }, (lid) =>
      lid === '25370657083508' ? '5215637065184' : undefined,
    );
    assert.deepEqual(entry, { name: 'Ana', pn: '5215637065184', lid: '25370657083508' });
  });

  it('LID sin resolver se guarda sólo con el LID', () => {
    assert.deepEqual(parseAgendaContact({ id: '25370657083508@lid', name: 'Ana' }, noLid), {
      name: 'Ana',
      lid: '25370657083508',
    });
  });

  it('quita el sufijo de dispositivo', () => {
    assert.equal(parseAgendaContact({ id: '5215512345678:12@s.whatsapp.net', name: 'Ana' }, noLid)?.pn, '5215512345678');
  });

  it('ignora lo que no es nombre de agenda', () => {
    assert.equal(parseAgendaContact({ id: '5215512345678@s.whatsapp.net', notify: 'Anita 🌸' }, noLid), null);
    assert.equal(parseAgendaContact({ id: '5215512345678@s.whatsapp.net', imgUrl: 'changed' }, noLid), null);
    assert.equal(parseAgendaContact({ id: '5215512345678@s.whatsapp.net', verifiedName: 'Tienda' }, noLid), null);
    assert.equal(parseAgendaContact({ id: '5215512345678@s.whatsapp.net', name: '  ' }, noLid), null);
  });

  it('ignora grupos, difusiones y canales', () => {
    assert.equal(parseAgendaContact({ id: '1203630@g.us', name: 'Equipo' }, noLid), null);
    assert.equal(parseAgendaContact({ id: 'status@broadcast', name: 'Estados' }, noLid), null);
    assert.equal(parseAgendaContact({ id: '1203630@newsletter', name: 'Canal' }, noLid), null);
  });

  it('sin JID reconocible no hay entrada', () => {
    assert.equal(parseAgendaContact({ name: 'Ana' }, noLid), null);
    assert.equal(parseAgendaContact(null, noLid), null);
  });
});

describe('applyAgendaEntries', () => {
  it('guarda bajo teléfono y LID y devuelve sólo lo que cambió', () => {
    const book = new Map<string, string>();
    const entry = { name: 'Ana', pn: '5215637065184', lid: '25370657083508' };
    assert.equal(applyAgendaEntries(book, [entry]).length, 1);
    assert.equal(book.get('5215637065184'), 'Ana');
    assert.equal(book.get('25370657083508'), 'Ana');
    // Repetido: no hay nada que proyectar.
    assert.equal(applyAgendaEntries(book, [entry]).length, 0);
  });

  it('un renombre sí es cambio', () => {
    const book = new Map([['5215512345678', 'Ana']]);
    const changed = applyAgendaEntries(book, [{ name: 'Ana López', pn: '5215512345678' }]);
    assert.deepEqual(changed, [{ name: 'Ana López', pn: '5215512345678' }]);
    assert.equal(book.get('5215512345678'), 'Ana López');
  });

  it('una llave nueva para un nombre conocido también es cambio', () => {
    const book = new Map([['5215512345678', 'Ana']]);
    assert.equal(applyAgendaEntries(book, [{ name: 'Ana', pn: '5215512345678', lid: '999' }]).length, 1);
    assert.equal(book.get('999'), 'Ana');
  });
});

describe('lookupAgendaName', () => {
  const book = new Map([
    ['5215637065184', 'Ana'],
    ['25370657083508', 'Ana'],
    ['521222333444', 'Luis'],
    ['111222333', 'Sólo LID'],
  ]);

  it('por id del chat', () => {
    assert.equal(lookupAgendaName(book, '5215637065184'), 'Ana');
  });

  it('por el LID del remoteJid', () => {
    assert.equal(lookupAgendaName(book, '5215599999999', ['111222333']), 'Sólo LID');
  });

  it('por el número hermano 52/521', () => {
    assert.equal(lookupAgendaName(book, '525637065184'), 'Ana');
  });

  it('nada si no está', () => {
    assert.equal(lookupAgendaName(book, '5215500000000', [undefined]), undefined);
  });
});

describe('chatIdsForEntry', () => {
  it('teléfono, hermano y LID', () => {
    assert.deepEqual(chatIdsForEntry({ name: 'Ana', pn: '5215637065184', lid: '25370657083508' }), [
      '5215637065184',
      '525637065184',
      '25370657083508',
    ]);
  });
  it('sólo LID', () => {
    assert.deepEqual(chatIdsForEntry({ name: 'Ana', lid: '25370657083508' }), ['25370657083508']);
  });
});

describe('lidOfRemoteJid', () => {
  it('saca el LID de un remoteJid', () => {
    assert.equal(lidOfRemoteJid('25370657083508@lid'), '25370657083508');
    assert.equal(lidOfRemoteJid('5215637065184@s.whatsapp.net'), undefined);
    assert.equal(lidOfRemoteJid(undefined), undefined);
  });
});

describe('contacts.json', () => {
  it('ida y vuelta', () => {
    const book = new Map([['5215637065184', 'Ana'], ['25370657083508', 'Ana']]);
    const back = parseAgendaFile(serializeAgenda(book, 1_700_000_000_000));
    assert.deepEqual([...back.names], [...book]);
    assert.equal(back.snapshotAt, 1_700_000_000_000);
  });

  it('sin snapshot', () => {
    assert.equal(parseAgendaFile(serializeAgenda(new Map())).snapshotAt, undefined);
  });

  it('ausente, corrupto o de otra versión es una agenda vacía', () => {
    for (const raw of [null, '', '{', '[]', '{"v":2,"names":{"1":"A"}}', '{"v":1,"names":null}']) {
      const agenda = parseAgendaFile(raw);
      assert.equal(agenda.names.size, 0, String(raw));
      assert.equal(agenda.snapshotAt, undefined);
    }
  });

  it('descarta valores que no son nombres', () => {
    const agenda = parseAgendaFile('{"v":1,"names":{"1":"Ana","2":"  ","3":5}}');
    assert.deepEqual([...agenda.names], [['1', 'Ana']]);
  });
});

describe('captureFullAgenda', () => {
  const col = AGENDA_APP_STATE_COLLECTION;

  function fakeSock(opts: { initial: unknown; snapshotWorks: boolean }) {
    const store: Record<string, unknown> = { [col]: opts.initial };
    const calls: string[] = [];
    const sock = {
      authState: {
        keys: {
          get: async (_type: string, ids: string[]) =>
            Object.fromEntries(ids.filter((id) => store[id]).map((id) => [id, store[id]])),
          set: async (data: Record<string, Record<string, unknown>>) => {
            Object.assign(store, data['app-state-sync-version']);
          },
        },
      },
      resyncAppState: async (cols: string[], initial: boolean) => {
        calls.push(`${cols.join(',')}:${initial}`);
        // Al empezar de cero, Baileys pide el snapshot y deja la versión nueva;
        // si falla de forma irrecuperable, la deja en null.
        assert.equal(store[col], null);
        store[col] = opts.snapshotWorks ? { version: 99 } : null;
      },
    };
    return { sock, store, calls };
  }

  it('éxito: queda la versión del snapshot', async () => {
    const { sock, store, calls } = fakeSock({ initial: { version: 7 }, snapshotWorks: true });
    assert.equal(await captureFullAgenda(sock), 'ok');
    assert.deepEqual(store[col], { version: 99 });
    assert.deepEqual(calls, [`${col}:true`]);
  });

  it('falla: restaura la versión anterior para no perder los cambios sueltos', async () => {
    const { sock, store } = fakeSock({ initial: { version: 7 }, snapshotWorks: false });
    assert.equal(await captureFullAgenda(sock), 'failed');
    assert.deepEqual(store[col], { version: 7 });
  });

  it('el resync que lanza también restaura', async () => {
    const { sock, store } = fakeSock({ initial: { version: 7 }, snapshotWorks: false });
    sock.resyncAppState = async () => {
      throw new Error('boom');
    };
    assert.equal(await captureFullAgenda(sock), 'failed');
    assert.deepEqual(store[col], { version: 7 });
  });

  it('sin socket utilizable no toca nada', async () => {
    assert.equal(await captureFullAgenda(null), 'failed');
    assert.equal(await captureFullAgenda({ authState: { keys: {} } }), 'failed');
  });
});
