// Reglas de firestore.rules contra el emulador. Ver CLAUDE.md, "🔐 Listar sesiones".
//
// Para el owner casi todo pasa (`isOwner` corta los OR), así que una consulta
// mal armada sólo revienta con un miembro restringido. Aquí se prueba con los
// cinco tipos de usuario, y todo corre para `accounts` y `accounts_dev`: las
// reglas están duplicadas y no deben separarse.

import { readFileSync } from 'node:fs';
import assert from 'node:assert/strict';
import { after, before, beforeEach, describe, it } from 'node:test';
import {
  assertFails,
  assertSucceeds,
  initializeTestEnvironment,
} from '@firebase/rules-unit-testing';
import {
  collection,
  deleteDoc,
  deleteField,
  doc,
  getDoc,
  getDocs,
  orderBy,
  query,
  runTransaction,
  setDoc,
  setLogLevel,
  updateDoc,
  where,
} from 'firebase/firestore';

// Cada assertFails hace que el SDK loguee su PERMISSION_DENIED como warning:
// sin esto, un fallo de verdad se pierde entre decenas de rechazos esperados.
setLogLevel('error');

const OWNER = 'owner';
const RESTRICTED = 'restringido'; // sólo S1
const FULL = 'total'; // access.allSessions
const LEGACY = 'legacy'; // miembro sin campo `access` → acceso total
const OUTSIDER = 'ajeno'; // miembro de otra cuenta

const S1 = '5215511111111';
const S2 = '5215522222222';
const TOMB = '5215533333333'; // lápida: se está eliminando

let env;

before(async () => {
  env = await initializeTestEnvironment({
    projectId: 'demo-whathero',
    firestore: { rules: readFileSync(new URL('../firestore.rules', import.meta.url), 'utf8') },
  });
});

after(() => env?.cleanup());

beforeEach(async () => {
  await env.clearFirestore();
  await env.withSecurityRulesDisabled(async (ctx) => {
    const db = ctx.firestore();
    await setDoc(doc(db, 'users', OWNER), {
      role: 'owner', ownedAccountId: OWNER, memberOfAccounts: [OWNER],
    });
    for (const uid of [RESTRICTED, FULL, LEGACY]) {
      await setDoc(doc(db, 'users', uid), {
        role: 'member', ownedAccountId: OWNER, memberOfAccounts: [OWNER],
      });
    }
    await setDoc(doc(db, 'users', OUTSIDER), {
      role: 'member', ownedAccountId: 'otra', memberOfAccounts: ['otra'],
    });

    for (const root of ['accounts', 'accounts_dev']) {
      const account = [root, OWNER];
      await setDoc(doc(db, ...account, 'members', RESTRICTED), {
        access: { allSessions: false, sessions: { [S1]: { allChats: true } } },
      });
      await setDoc(doc(db, ...account, 'members', FULL), {
        access: { allSessions: true, sessions: {} },
      });
      await setDoc(doc(db, ...account, 'members', LEGACY), { displayName: 'Legacy' });

      await setDoc(doc(db, ...account, 'whatsapp_sessions', S1), {
        status: 'connected', session_key: 'k1', allowedUids: [RESTRICTED],
      });
      await setDoc(doc(db, ...account, 'whatsapp_sessions', S2), {
        status: 'connected', session_key: 'k2', allowedUids: [],
      });
      await setDoc(doc(db, ...account, 'whatsapp_sessions', TOMB), {
        status: 'deleting', deleting_at: new Date(), allowedUids: [],
      });
      for (const sid of [S1, S2, TOMB]) {
        await setDoc(doc(db, ...account, 'whatsapp_sessions', sid, 'chats', 'c1'), { name: 'Cliente' });
      }
      await setDoc(doc(db, ...account, 'cloud_api_secrets', S1), { accessToken: 'EAA-secreto' });
      await setDoc(doc(db, ...account, 'api_sends', 'r1'), { session_id: S1, to: '5215599999999', status: 'sent' });
    }
    for (const keys of ['api_keys', 'api_keys_dev']) {
      await setDoc(doc(db, keys, 'k1'), { account_id: OWNER, name: 'AgendaCool', secret_hash: 'abc' });
    }
  });
});

const dbAs = (uid) => env.authenticatedContext(uid).firestore();

for (const root of ['accounts', 'accounts_dev']) {
  const sessions = (db) => collection(db, root, OWNER, 'whatsapp_sessions');
  const session = (db, sid) => doc(db, root, OWNER, 'whatsapp_sessions', sid);
  const chat = (db, sid, id = 'c1') => doc(db, root, OWNER, 'whatsapp_sessions', sid, 'chats', id);

  describe(`${root}: listar sesiones (las reglas no son filtros)`, () => {
    it('el restringido NO puede listar con un filtro que no sea allowedUids', async () => {
      // La consulta del SessionDispatcher que lo mandaba a la bienvenida.
      await assertFails(getDocs(query(sessions(dbAs(RESTRICTED)), where('status', '==', 'connected'))));
      await assertFails(getDocs(sessions(dbAs(RESTRICTED))));
    });

    it('el restringido lista con allowedUids array-contains y sólo ve las suyas', async () => {
      const snap = await assertSucceeds(
        getDocs(query(sessions(dbAs(RESTRICTED)), where('allowedUids', 'array-contains', RESTRICTED))),
      );
      assert.deepEqual(snap.docs.map((d) => d.id), [S1]);
    });

    it('owner, acceso total y legacy listan sin filtro', async () => {
      for (const uid of [OWNER, FULL, LEGACY]) {
        await assertSucceeds(getDocs(sessions(dbAs(uid))));
      }
    });

    it('alguien de otra cuenta no lista nada', async () => {
      await assertFails(getDocs(query(sessions(dbAs(OUTSIDER)), where('allowedUids', 'array-contains', OUTSIDER))));
      await assertFails(getDocs(sessions(dbAs(OUTSIDER))));
    });
  });

  describe(`${root}: acceso por sesión`, () => {
    it('el restringido lee su sesión y su subárbol, no los de otra', async () => {
      const db = dbAs(RESTRICTED);
      await assertSucceeds(getDoc(session(db, S1)));
      await assertSucceeds(getDoc(chat(db, S1)));
      await assertFails(getDoc(session(db, S2)));
      await assertFails(getDoc(chat(db, S2)));
    });

    // La consulta del selector "/" del composer (QuickResponsesCatalog). Una
    // consulta se evalúa entera, no doc por doc: un `get` que pasa no prueba
    // que el listado pase.
    it('el restringido lista las respuestas rápidas de su sesión, no las de otra', async () => {
      const quickResponses = (db, sid) => query(
        collection(db, root, OWNER, 'whatsapp_sessions', sid, 'quick_responses'),
        orderBy('order'),
      );
      const db = dbAs(RESTRICTED);
      await assertSucceeds(getDocs(quickResponses(db, S1)));
      await assertFails(getDocs(quickResponses(db, S2)));
      await assertFails(getDocs(quickResponses(dbAs(OUTSIDER), S1)));
    });

    it('el restringido escribe en su sesión, no en otra', async () => {
      const db = dbAs(RESTRICTED);
      await assertSucceeds(setDoc(chat(db, S1), { note: 'ok' }, { merge: true }));
      await assertFails(setDoc(chat(db, S2), { note: 'no' }, { merge: true }));
    });
  });

  describe(`${root}: eliminar una sesión (sólo el backend crea y borra)`, () => {
    it('nadie crea ni borra el doc de sesión desde el cliente', async () => {
      for (const uid of [OWNER, FULL]) {
        const db = dbAs(uid);
        await assertFails(deleteDoc(session(db, S1)));
        await assertFails(setDoc(session(db, '5215599999999'), { status: 'connected' }));
      }
    });

    it('se edita una sesión viva, pero nadie planta deleting_at', async () => {
      const db = dbAs(OWNER);
      await assertSucceeds(updateDoc(session(db, S1), { alias: 'Sucursal Centro' }));
      await assertFails(updateDoc(session(db, S1), { deleting_at: new Date() }));
    });

    it('una lápida no se edita ni se escribe su subárbol, pero se lee', async () => {
      const db = dbAs(OWNER);
      await assertFails(updateDoc(session(db, TOMB), { alias: 'x' }));
      await assertFails(setDoc(chat(db, TOMB, 'c2'), { name: 'Huérfano' }));
      await assertSucceeds(getDoc(chat(db, TOMB)));
    });
  });

  describe(`${root}: seguimiento (sólo el backend escribe)`, () => {
    const backendOnly = ['followup_queue', 'followup_campaigns', 'followup_outbox'];
    const ref = (db, sid, col) => doc(db, root, OWNER, 'whatsapp_sessions', sid, col, 'x1');

    it('nadie escribe la cola, las campañas ni el goteo desde el cliente, ni el owner', async () => {
      for (const uid of [OWNER, FULL, LEGACY, RESTRICTED]) {
        const db = dbAs(uid);
        for (const col of backendOnly) {
          await assertFails(setDoc(ref(db, S1, col), { status: 'approved' }));
        }
      }
    });

    it('quien tiene acceso a la sesión los lee; quien no, no', async () => {
      await env.withSecurityRulesDisabled(async (ctx) => {
        for (const col of backendOnly) {
          for (const sid of [S1, S2]) await setDoc(ref(ctx.firestore(), sid, col), { status: 'pending' });
        }
      });
      for (const col of backendOnly) {
        await assertSucceeds(getDoc(ref(dbAs(RESTRICTED), S1, col)));
        await assertFails(getDoc(ref(dbAs(RESTRICTED), S2, col)));
        await assertSucceeds(getDoc(ref(dbAs(OWNER), S2, col)));
        await assertFails(getDoc(ref(dbAs(OUTSIDER), S1, col)));
      }
    });

    it('el resto del subárbol sigue escribiéndose como siempre', async () => {
      await assertSucceeds(setDoc(doc(dbAs(RESTRICTED), root, OWNER, 'whatsapp_sessions', S1, 'labels', 'l1'), { name: 'VIP' }));
    });
  });

  describe(`${root}: secretos de Cloud API (sólo el backend)`, () => {
    // El access token de Meta manda mensajes en nombre de la empresa: ningún
    // cliente lo lee, ni el owner. La app sólo ve `cloud_api_token_hint`.
    it('nadie lee, lista ni escribe cloud_api_secrets desde el cliente', async () => {
      for (const uid of [OWNER, RESTRICTED, FULL, LEGACY, OUTSIDER]) {
        const db = dbAs(uid);
        const secret = doc(db, root, OWNER, 'cloud_api_secrets', S1);
        await assertFails(getDoc(secret));
        await assertFails(getDocs(collection(db, root, OWNER, 'cloud_api_secrets')));
        await assertFails(setDoc(secret, { accessToken: 'robado' }));
      }
    });
  });

  describe(`${root}: API pública (sólo el backend)`, () => {
    // Las llaves y los registros de envío se administran por el backend. Ni el
    // owner los lee: la app pide la lista a GET /api-keys, sin el hash.
    const keysRoot = root === 'accounts' ? 'api_keys' : 'api_keys_dev';

    it('nadie lee, lista ni escribe las llaves desde el cliente', async () => {
      for (const uid of [OWNER, RESTRICTED, FULL, LEGACY, OUTSIDER]) {
        const db = dbAs(uid);
        await assertFails(getDoc(doc(db, keysRoot, 'k1')));
        await assertFails(getDocs(query(collection(db, keysRoot), where('account_id', '==', OWNER))));
        await assertFails(setDoc(doc(db, keysRoot, 'k2'), { account_id: OWNER, secret_hash: 'mio' }));
        await assertFails(updateDoc(doc(db, keysRoot, 'k1'), { revoked_at: null }));
      }
    });

    it('nadie lee ni escribe los registros de envío (api_sends)', async () => {
      for (const uid of [OWNER, RESTRICTED, FULL, LEGACY, OUTSIDER]) {
        const db = dbAs(uid);
        await assertFails(getDoc(doc(db, root, OWNER, 'api_sends', 'r1')));
        await assertFails(getDocs(collection(db, root, OWNER, 'api_sends')));
        // Borrarlo dejaría reenviar un mensaje que ya salió.
        await assertFails(deleteDoc(doc(db, root, OWNER, 'api_sends', 'r1')));
      }
    });
  });

  describe(`${root}: respuestas rápidas compartidas entre líneas`, () => {
    // S1 (del restringido) y S3 comparten catA; S4 usa catB sola; S2 no
    // comparte. catVacio no tiene líneas: se está purgando.
    const S3 = '5215544444444';
    const S4 = '5215555555555';
    const catalog = (db, id) => doc(db, root, OWNER, 'quick_response_catalogs', id);
    const items = (db, id) => collection(db, root, OWNER, 'quick_response_catalogs', id, 'items');
    const item = (db, id, itemId = 'q1') => doc(db, root, OWNER, 'quick_response_catalogs', id, 'items', itemId);
    const own = (db, sid, itemId = 'q1') => doc(db, root, OWNER, 'whatsapp_sessions', sid, 'quick_responses', itemId);
    const listItems = (db, id) => getDocs(query(items(db, id), orderBy('order')));

    beforeEach(async () => {
      await env.withSecurityRulesDisabled(async (ctx) => {
        const db = ctx.firestore();
        const sessionsDoc = (sid) => doc(db, root, OWNER, 'whatsapp_sessions', sid);
        await setDoc(sessionsDoc(S1), { quick_responses_catalog: 'catA' }, { merge: true });
        await setDoc(sessionsDoc(S3), { status: 'connected', allowedUids: [], quick_responses_catalog: 'catA' });
        await setDoc(sessionsDoc(S4), { status: 'connected', allowedUids: [], quick_responses_catalog: 'catB' });
        await setDoc(catalog(db, 'catA'), { sessionIds: [S1, S3], pending: {} });
        await setDoc(catalog(db, 'catB'), { sessionIds: [S4], pending: {} });
        await setDoc(catalog(db, 'catVacio'), { sessionIds: [], pending: {} });
        for (const id of ['catA', 'catB', 'catVacio']) {
          await setDoc(item(db, id), { title: 'Precios', text: 'Desde $200', order: 0 });
        }
        await setDoc(own(db, S1), { title: 'Vieja', text: 'ya copiada', order: 0 });
      });
    });

    it('quien ve alguna de las líneas usa el catálogo; quien no ve ninguna, no', async () => {
      // La consulta del selector "/" (QuickResponsesCatalog): listado entero, por order.
      await assertSucceeds(listItems(dbAs(RESTRICTED), 'catA'));
      await assertFails(listItems(dbAs(RESTRICTED), 'catB'));
      for (const uid of [OWNER, FULL, LEGACY]) {
        await assertSucceeds(listItems(dbAs(uid), 'catA'));
        await assertSucceeds(listItems(dbAs(uid), 'catB'));
      }
      await assertFails(listItems(dbAs(OUTSIDER), 'catA'));
    });

    it('el restringido edita las compartidas de su línea, no las de un catálogo ajeno', async () => {
      const db = dbAs(RESTRICTED);
      await assertSucceeds(setDoc(item(db, 'catA', 'q2'), { title: 'Nueva', text: 'x', order: 1 }));
      await assertSucceeds(updateDoc(item(db, 'catA'), { text: 'Desde $250' }));
      await assertSucceeds(deleteDoc(item(db, 'catA', 'q2')));
      await assertFails(setDoc(item(db, 'catB', 'q2'), { title: 'Nueva', text: 'x', order: 1 }));
      await assertFails(setDoc(item(dbAs(OUTSIDER), 'catA', 'q3'), { title: 'x' }));
    });

    it('el doc del catálogo se lee por id, pero nadie lo escribe ni lo lista', async () => {
      await assertSucceeds(getDoc(catalog(dbAs(RESTRICTED), 'catA')));
      await assertFails(getDoc(catalog(dbAs(RESTRICTED), 'catB')));
      for (const uid of [OWNER, FULL]) {
        const db = dbAs(uid);
        // Sumar una línea a mano saltaría el chequeo de quién ve qué.
        await assertFails(updateDoc(catalog(db, 'catB'), { sessionIds: [S4, S2] }));
        await assertFails(setDoc(catalog(db, 'catNuevo'), { sessionIds: [S2] }));
        await assertFails(deleteDoc(catalog(db, 'catA')));
        await assertFails(getDocs(collection(db, root, OWNER, 'quick_response_catalogs')));
      }
    });

    it('nadie cambia a qué catálogo apunta una sesión, aunque sí edita lo demás', async () => {
      const db = dbAs(OWNER);
      await assertFails(updateDoc(session(db, S2), { quick_responses_catalog: 'catB' }));
      await assertFails(updateDoc(session(db, S1), { quick_responses_catalog: deleteField() }));
      await assertFails(updateDoc(session(dbAs(RESTRICTED), S1), { quick_responses_catalog: 'catB' }));
      await assertSucceeds(updateDoc(session(db, S1), { alias: 'Sucursal 1' }));
    });

    it('una línea que comparte no escribe en su colección propia (app vieja), pero se lee', async () => {
      for (const uid of [OWNER, RESTRICTED]) {
        const db = dbAs(uid);
        await assertFails(setDoc(own(db, S1, 'q9'), { title: 'Desde una app vieja', order: 9 }));
        await assertFails(updateDoc(own(db, S1), { text: 'editada' }));
        await assertFails(deleteDoc(own(db, S1)));
      }
      await assertSucceeds(getDocs(query(
        collection(dbAs(RESTRICTED), root, OWNER, 'whatsapp_sessions', S1, 'quick_responses'),
        orderBy('order'),
      )));
      // Una línea sin compartir sigue como siempre.
      await assertSucceeds(setDoc(own(dbAs(OWNER), S2, 'q9'), { title: 'Propia', order: 0 }));
    });

    it('un catálogo sin líneas se está purgando: se lee, pero nadie le escribe', async () => {
      const db = dbAs(OWNER);
      await assertSucceeds(listItems(db, 'catVacio'));
      await assertFails(setDoc(item(db, 'catVacio', 'q2'), { title: 'x', order: 1 }));
      await assertFails(updateDoc(item(db, 'catVacio'), { text: 'x' }));
    });
  });

  describe(`${root}: miembros`, () => {
    it('un miembro lee la lista, pero no se puede dar permisos', async () => {
      const db = dbAs(RESTRICTED);
      await assertSucceeds(getDoc(doc(db, root, OWNER, 'members', FULL)));
      await assertFails(setDoc(doc(db, root, OWNER, 'members', RESTRICTED), {
        access: { allSessions: true, sessions: {} },
      }));
    });
  });
}

describe('users/{uid}', () => {
  it('cada quien lee sólo el suyo', async () => {
    const db = dbAs(RESTRICTED);
    await assertSucceeds(getDoc(doc(db, 'users', RESTRICTED)));
    await assertFails(getDoc(doc(db, 'users', OWNER)));
  });

  it('nadie edita su membresía desde el cliente', async () => {
    await assertFails(updateDoc(doc(dbAs(OUTSIDER), 'users', OUTSIDER), { memberOfAccounts: [OWNER] }));
  });

  it('cada quien lee y escribe sus preferencias, no las de otro', async () => {
    for (const uid of [OWNER, RESTRICTED]) {
      const prefs = doc(dbAs(uid), 'users', uid, 'prefs', 'ui');
      await assertSucceeds(setDoc(prefs, { chat_inbox_view: 'pendientes' }, { merge: true }));
      await assertSucceeds(getDoc(prefs));
    }
    const ajenas = doc(dbAs(RESTRICTED), 'users', OWNER, 'prefs', 'ui');
    await assertFails(getDoc(ajenas));
    await assertFails(setDoc(ajenas, { chat_inbox_view: 'todos' }));
  });

  it('las preferencias no abren nada más del usuario', async () => {
    const db = dbAs(RESTRICTED);
    await assertFails(setDoc(doc(db, 'users', RESTRICTED, 'prefs', 'otra'), { x: 1 }));
    await assertFails(updateDoc(doc(db, 'users', RESTRICTED), { chat_inbox_view: 'listos' }));
  });

  it('el auto-bootstrap crea un owner de su propia cuenta y nada más', async () => {
    const owner = (uid) => ({
      role: 'owner', ownedAccountId: uid, memberOfAccounts: [uid], mustChangePassword: false,
    });
    await assertSucceeds(setDoc(doc(dbAs('nuevo'), 'users', 'nuevo'), owner('nuevo')));
    await assertFails(setDoc(doc(dbAs('intruso'), 'users', 'intruso'), {
      ...owner('intruso'), memberOfAccounts: [OWNER],
    }));
  });

  // Ver CLAUDE.md, "🆕 Registro". Firebase avisa del usuario nuevo en cuanto lo
  // crea, y la pantalla de registro y AccountContextService creaban el doc a la
  // vez: el segundo `set` era un update rechazado y el botón quedaba cargando.
  describe('registro: el doc nace una sola vez', () => {
    const nuevo = {
      role: 'owner', ownedAccountId: 'nuevo', memberOfAccounts: ['nuevo'], mustChangePassword: false,
    };
    // Lo que hace AccountContextService._createOwnerDoc.
    const createIfAbsent = (db, onRead = async () => {}) => runTransaction(db, async (tx) => {
      const ref = doc(db, 'users', 'nuevo');
      const snap = await tx.get(ref);
      await onRead();
      if (!snap.exists()) tx.set(ref, nuevo);
    });

    it('un segundo `set` es un update y se rechaza', async () => {
      const ref = doc(dbAs('nuevo'), 'users', 'nuevo');
      await assertSucceeds(setDoc(ref, nuevo));
      await assertFails(setDoc(ref, nuevo));
    });

    it('la cuenta no se escribe antes de que exista el doc', async () => {
      // La pantalla de registro lo intentaba primero, y fallaba si ganaba la carrera.
      await assertFails(setDoc(doc(dbAs('nuevo'), 'accounts', 'nuevo'), { email: 'x' }, { merge: true }));
    });

    it('crear-si-falta en transacción: crea, y si ya existe no escribe', async () => {
      await assertSucceeds(createIfAbsent(dbAs('nuevo')));
      await assertSucceeds(createIfAbsent(dbAs('nuevo')));
    });

    it('si otro lo crea entre la lectura y la escritura, la transacción se repite y no falla', async () => {
      let attempts = 0;
      await assertSucceeds(createIfAbsent(dbAs('nuevo'), async () => {
        if (++attempts > 1) return;
        await env.withSecurityRulesDisabled((ctx) => setDoc(doc(ctx.firestore(), 'users', 'nuevo'), nuevo));
      }));
      assert.equal(attempts, 2);
    });
  });
});
