import 'package:flutter_test/flutter_test.dart';
import 'package:crm_whatsapp/core/utils/contact_photo.dart';

// La URL de la foto se arma aquí con la ruta que usa el backend al subirla
// (profilePhotoPaths en backend/src/services/contactPhotos.ts). Si las dos se
// separan, ninguna foto carga y no hay error que lo diga: sólo iniciales.
void main() {
  const token = '0f8e2b7a-1c3d-4e5f-9a6b-7c8d9e0f1a2b';
  const bucket = 'whathero-73605.firebasestorage.app';

  group('contactPhotoUrl', () {
    test('es la misma URL que sube el backend (contactPhotos.test.ts)', () {
      expect(
        contactPhotoUrl(
          bucket: bucket,
          root: 'accounts',
          accountId: 'uidOwner',
          sessionId: '5215512345678',
          chatId: '5215587654321',
          token: token,
        ),
        'https://firebasestorage.googleapis.com/v0/b/whathero-73605.firebasestorage.app/o/'
        'accounts%2FuidOwner%2Fwhatsapp_sessions%2F5215512345678%2Fchats%2F5215587654321%2Fprofile%2Fthumb.jpg'
        '?alt=media&token=0f8e2b7a-1c3d-4e5f-9a6b-7c8d9e0f1a2b',
      );
    });

    test('la grande sólo cambia el nombre del archivo', () {
      final thumb = contactPhotoUrl(
        bucket: bucket,
        root: 'accounts_dev',
        accountId: 'a',
        sessionId: 's',
        chatId: 'c',
        token: token,
      );
      final full = contactPhotoUrl(
        bucket: bucket,
        root: 'accounts_dev',
        accountId: 'a',
        sessionId: 's',
        chatId: 'c',
        token: token,
        full: true,
      );
      expect(full, thumb.replaceFirst('thumb.jpg', 'full.jpg'));
    });
  });

  group('contactPhotoToken', () {
    test('el token que escribe el backend', () {
      expect(
        contactPhotoToken({
          'profilePhoto': {'token': token, 'hash': 'abc'},
        }),
        token,
      );
    });

    test('revisado sin foto, nunca revisado o sin doc: no hay foto', () {
      expect(
        contactPhotoToken({
          'profilePhoto': {'checkedAt': 1},
        }),
        isNull,
      );
      expect(contactPhotoToken({'contactName': 'Ana'}), isNull);
      expect(contactPhotoToken(null), isNull);
    });

    test('lo que escriba un cliente a mano no se cuela en la URL', () {
      expect(
        contactPhotoToken({
          'profilePhoto': {'token': 'abc&x=1'},
        }),
        isNull,
      );
      expect(
        contactPhotoToken({
          'profilePhoto': {'token': 'https://otro.sitio/foto.jpg'},
        }),
        isNull,
      );
      expect(contactPhotoToken({'profilePhoto': 'x'}), isNull);
    });
  });

  group('contactPhotoOf', () {
    Map<String, dynamic> withPhoto() => {
      'profilePhoto': {'token': token},
    };

    test('arma las dos URLs con el id del doc', () {
      final photo = contactPhotoOf(
        chatData: withPhoto(),
        root: 'accounts',
        accountId: 'a',
        sessionId: 's',
        chatId: '5215587654321',
        bucket: bucket,
      )!;
      expect(
        photo.thumbUrl,
        contains('%2Fchats%2F5215587654321%2Fprofile%2Fthumb.jpg'),
      );
      expect(photo.fullUrl, contains('%2Fprofile%2Ffull.jpg'));
    });

    test('sin bucket (tests de widgets, sin Firebase) no hay foto', () {
      expect(
        contactPhotoOf(
          chatData: withPhoto(),
          root: 'accounts',
          accountId: 'a',
          sessionId: 's',
          chatId: 'c',
        ),
        isNull,
      );
    });

    test('sin sesión o sin chat no hay foto', () {
      expect(
        contactPhotoOf(
          chatData: withPhoto(),
          root: 'accounts',
          accountId: 'a',
          sessionId: '',
          chatId: 'c',
          bucket: bucket,
        ),
        isNull,
      );
    });
  });

  group('avatarInitial', () {
    test('la primera letra en mayúscula', () {
      expect(avatarInitial('ana López'), 'A');
      expect(avatarInitial('  Óscar'), 'Ó');
    });

    test('un emoji o un número cuentan como una letra', () {
      expect(avatarInitial('👩‍⚕️ Dra. Ana'), '👩‍⚕️');
      expect(avatarInitial('5215512345678'), '5');
    });

    test('un nombre vacío no revienta', () {
      expect(avatarInitial(''), '?');
      expect(avatarInitial('   '), '?');
    });
  });
}
