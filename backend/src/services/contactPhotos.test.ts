import { describe, it } from 'node:test';
import assert from 'node:assert/strict';
import {
  classifyPhotoError,
  isPhotoEventJid,
  needsPhotoCheck,
  photoFieldsFromDoc,
  photoHash,
  PhotoQueue,
  profilePhotoPaths,
  PHOTO_FORCED_MIN_GAP_MS,
  PHOTO_TTL_WITH_PHOTO_MS,
  PHOTO_TTL_WITHOUT_PHOTO_MS,
} from './contactPhotos';
import { downloadUrl } from '../utils/storageUrl';

/** Un Boom de Baileys: el código del IQ va en `data`, el statusCode queda en 500. */
function boom(data: number | undefined, statusCode = 500) {
  return Object.assign(new Error('x'), { data, output: { statusCode } });
}

describe('qué significa un fallo de profilePictureUrl', () => {
  it('401 y 404 son "no hay foto visible"', () => {
    assert.equal(classifyPhotoError(boom(401)), 'none');
    assert.equal(classifyPhotoError(boom(404)), 'none');
  });

  it('429 pausa la sesión', () => {
    assert.equal(classifyPhotoError(boom(429)), 'throttled');
    assert.equal(classifyPhotoError(boom(undefined, 429)), 'throttled');
  });

  it('timeout, conexión cerrada, 5xx o un Error cualquiera se reintentan', () => {
    assert.equal(classifyPhotoError(boom(undefined, 408)), 'retry');
    assert.equal(classifyPhotoError(boom(undefined, 428)), 'retry');
    assert.equal(classifyPhotoError(boom(500)), 'retry');
    assert.equal(classifyPhotoError(new Error('red')), 'retry');
    assert.equal(classifyPhotoError(undefined), 'retry');
  });
});

describe('cuándo se vuelve a revisar', () => {
  const now = 1_000_000_000_000;

  it('nunca revisado: sí', () => {
    assert.equal(needsPhotoCheck({ hasPhoto: false }, now), true);
  });

  it('con foto, a los 3 días', () => {
    const fresh = { checkedAtMs: now - PHOTO_TTL_WITH_PHOTO_MS + 1, hasPhoto: true };
    const stale = { checkedAtMs: now - PHOTO_TTL_WITH_PHOTO_MS, hasPhoto: true };
    assert.equal(needsPhotoCheck(fresh, now), false);
    assert.equal(needsPhotoCheck(stale, now), true);
  });

  it('sin foto, a los 7 días: casi siempre está oculta y no va a cambiar mañana', () => {
    const fourDays = { checkedAtMs: now - PHOTO_TTL_WITH_PHOTO_MS - 1, hasPhoto: false };
    const stale = { checkedAtMs: now - PHOTO_TTL_WITHOUT_PHOTO_MS, hasPhoto: false };
    assert.equal(needsPhotoCheck(fourDays, now), false);
    assert.equal(needsPhotoCheck(stale, now), true);
  });

  it('un aviso de cambio se salta el TTL pero no los 10 min', () => {
    const justNow = { checkedAtMs: now - PHOTO_FORCED_MIN_GAP_MS + 1, hasPhoto: true };
    const tenMin = { checkedAtMs: now - PHOTO_FORCED_MIN_GAP_MS, hasPhoto: true };
    assert.equal(needsPhotoCheck(justNow, now, { force: true }), false);
    assert.equal(needsPhotoCheck(tenMin, now, { force: true }), true);
  });
});

describe('lo que se lee del doc del chat', () => {
  const ts = (ms: number) => ({ toMillis: () => ms });

  it('un chat con foto', () => {
    assert.deepEqual(
      photoFieldsFromDoc({
        remoteJid: '123@lid',
        profilePhoto: { token: 'tok', hash: 'abc', checkedAt: ts(42) },
      }),
      { remoteJid: '123@lid', token: 'tok', hash: 'abc', checkedAtMs: 42 },
    );
  });

  it('revisado sin foto: sólo la fecha', () => {
    assert.deepEqual(photoFieldsFromDoc({ profilePhoto: { checkedAt: ts(7) } }), {
      remoteJid: undefined, token: undefined, hash: undefined, checkedAtMs: 7,
    });
  });

  it('nunca revisado o con basura escrita por un cliente: nada', () => {
    const empty = { remoteJid: undefined, token: undefined, hash: undefined, checkedAtMs: undefined };
    assert.deepEqual(photoFieldsFromDoc(undefined), empty);
    assert.deepEqual(photoFieldsFromDoc({ profilePhoto: 'x' }), empty);
    assert.deepEqual(photoFieldsFromDoc({ profilePhoto: { token: 3, checkedAt: 'ayer' } }), empty);
  });
});

describe('la huella del preview', () => {
  it('los mismos bytes dan la misma huella; otros, otra', () => {
    const a = photoHash(new Uint8Array([1, 2, 3]));
    assert.equal(a, photoHash(new Uint8Array([1, 2, 3])));
    assert.notEqual(a, photoHash(new Uint8Array([1, 2, 4])));
    assert.equal(a.length, 16);
  });
});

describe('dónde vive la foto', () => {
  const paths = profilePhotoPaths('accounts', 'uidOwner', '5215512345678', '5215587654321');

  it('dentro de la carpeta del chat, para que /delete-chat la borre', () => {
    assert.ok(paths.thumb.startsWith('accounts/uidOwner/whatsapp_sessions/5215512345678/chats/5215587654321/'));
    assert.ok(paths.thumb.endsWith('/profile/thumb.jpg'));
    assert.ok(paths.full.endsWith('/profile/full.jpg'));
  });

  it('la carpeta termina en "/": la de 5215 no abarca la de 52155…', () => {
    const short = profilePhotoPaths('accounts', 'a', 's', '5215');
    assert.ok(short.dir.endsWith('/'));
    assert.equal(paths.dir.startsWith(short.dir), false);
  });

  // La app arma la misma URL en `contact_photo.dart` (test/contact_photo_test.dart
  // compara contra este mismo texto). Si uno cambia, el otro tiene que cambiar.
  it('la URL es la que arma la app', () => {
    const url = downloadUrl(
      'whathero-73605.firebasestorage.app',
      paths.thumb,
      '0f8e2b7a-1c3d-4e5f-9a6b-7c8d9e0f1a2b',
    );
    assert.equal(
      url,
      'https://firebasestorage.googleapis.com/v0/b/whathero-73605.firebasestorage.app/o/'
        + 'accounts%2FuidOwner%2Fwhatsapp_sessions%2F5215512345678%2Fchats%2F5215587654321%2Fprofile%2Fthumb.jpg'
        + '?alt=media&token=0f8e2b7a-1c3d-4e5f-9a6b-7c8d9e0f1a2b',
    );
  });
});

describe('qué avisos de foto nos importan', () => {
  it('contactos por teléfono o por LID', () => {
    assert.equal(isPhotoEventJid('5215512345678@s.whatsapp.net'), true);
    assert.equal(isPhotoEventJid('123456789012345@lid'), true);
  });

  it('grupos, el hash de respaldo de Baileys y lo vacío, no', () => {
    assert.equal(isPhotoEventJid('120363000000000000@g.us'), false);
    assert.equal(isPhotoEventJid('3a5f0c1d2e'), false);
    assert.equal(isPhotoEventJid(''), false);
    assert.equal(isPhotoEventJid(undefined), false);
  });
});

describe('la cola de una sesión', () => {
  const limits = { maxQueued: 3, minGapMs: 2_000, dailyCap: 2 };
  const day = Date.UTC(2026, 11, 7, 12);

  it('un chat entra una sola vez y el aviso de cambio se le suma', () => {
    const q = new PhotoQueue(limits);
    assert.equal(q.enqueue('a'), true);
    assert.equal(q.enqueue('a', true), false);
    assert.equal(q.size, 1);
    assert.deepEqual(q.take(), { chatId: 'a', force: true });
    assert.equal(q.take(), undefined);
  });

  it('sale en el orden en que entró y descarta lo que no cabe', () => {
    const q = new PhotoQueue(limits);
    q.enqueue('a');
    q.enqueue('b');
    q.enqueue('c');
    assert.equal(q.enqueue('d'), false);
    assert.deepEqual([q.take()?.chatId, q.take()?.chatId, q.take()?.chatId], ['a', 'b', 'c']);
  });

  it('respeta el ritmo entre consultas', () => {
    const q = new PhotoQueue(limits);
    assert.equal(q.msUntilNextLookup(day), 0);
    q.noteLookup(day, { newCheck: true });
    assert.equal(q.msUntilNextLookup(day + 500), 1_500);
    assert.equal(q.msUntilNextLookup(day + 2_000), 0);
  });

  it('el tope diario cuenta revisiones, no consultas, y se reinicia con el día UTC', () => {
    const q = new PhotoQueue(limits);
    q.noteLookup(day, { newCheck: true });
    q.noteLookup(day, { newCheck: false }); // el tamaño completo de la misma revisión
    assert.equal(q.hasDailyBudget(day), true);
    q.noteLookup(day, { newCheck: true });
    assert.equal(q.hasDailyBudget(day), false);
    assert.equal(q.hasDailyBudget(Date.UTC(2026, 11, 8, 0, 0, 1)), true);
  });

  it('la pausa por 429 dura lo que se pidió', () => {
    const q = new PhotoQueue(limits);
    q.pause(day, 60_000);
    assert.equal(q.isPaused(day + 59_999), true);
    assert.equal(q.isPaused(day + 60_000), false);
  });
});
