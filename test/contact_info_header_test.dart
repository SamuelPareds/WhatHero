import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crm_whatsapp/core/utils/contact_photo.dart';
import 'package:crm_whatsapp/features/chat/widgets/fullscreen_image.dart';
import 'package:crm_whatsapp/features/settings/contact_info_panel.dart';

// Cada línea del encabezado copia lo suyo. Hubo un tiempo en que un solo
// GestureDetector envolvía nombre y número, y tocar el nombre copiaba el
// teléfono.
void main() {
  late List<String> copied;

  setUp(() {
    copied = [];
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, (call) async {
      if (call.method == 'Clipboard.setData') {
        copied.add((call.arguments as Map)['text'] as String);
      }
      return null;
    });
  });

  tearDown(() {
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(SystemChannels.platform, null);
  });

  Future<void> pumpHeader(
    WidgetTester tester, {
    String phoneNumber = '5215561642726',
    String contactName = 'Ana López',
    String? remoteJid,
    ContactPhoto? photo,
  }) {
    return tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: ContactInfoHeader(
          phoneNumber: phoneNumber,
          contactName: contactName,
          remoteJid: remoteJid,
          photo: photo,
        ),
      ),
    ));
  }

  testWidgets('tocar el nombre copia el nombre', (tester) async {
    await pumpHeader(tester);
    await tester.tap(find.text('Ana López'));
    await tester.pump();
    expect(copied, ['Ana López']);
    expect(find.text('Nombre copiado: Ana López'), findsOneWidget);
  });

  testWidgets('tocar el número copia el número, no el nombre', (tester) async {
    await pumpHeader(tester);
    await tester.tap(find.text('+52 55 6164 2726'));
    await tester.pump();
    expect(copied, ['+525561642726']);
    expect(find.text('Número copiado: +525561642726'), findsOneWidget);
  });

  testWidgets('sin nombre, el número sigue copiándose', (tester) async {
    await pumpHeader(tester, contactName: '');
    await tester.tap(find.text('+52 55 6164 2726'));
    await tester.pump();
    expect(copied, ['+525561642726']);
  });

  testWidgets('un LID sin resolver avisa y no copia nada', (tester) async {
    await pumpHeader(
      tester,
      phoneNumber: '115767152529428',
      remoteJid: '115767152529428@lid',
    );
    expect(find.text('115767152529428'), findsNothing);
    await tester.tap(find.text('WhatsApp no compartió su número'));
    await tester.pump();
    expect(copied, isEmpty);
  });

  // La foto de perfil se abre grande, sin botones de guardar ni copiar: su
  // enlace lleva un token que sirve para siempre a quien lo reciba.
  testWidgets('con foto, tocar el avatar la abre grande', (tester) async {
    await pumpHeader(
      tester,
      photo: const ContactPhoto(
        thumbUrl: 'https://firebasestorage.googleapis.com/v0/b/b/o/thumb',
        fullUrl: 'https://firebasestorage.googleapis.com/v0/b/b/o/full',
      ),
    );
    await tester.tap(find.byKey(const ValueKey('contact-info-avatar')));
    await tester.pumpAndSettle();
    final viewer = tester.widget<FullscreenImage>(find.byType(FullscreenImage));
    expect(viewer.url, 'https://firebasestorage.googleapis.com/v0/b/b/o/full');
    expect(viewer.actions, isEmpty);
  });

  testWidgets('sin foto, tocar el avatar no abre nada', (tester) async {
    await pumpHeader(tester);
    await tester.tap(find.byKey(const ValueKey('contact-info-avatar')));
    await tester.pumpAndSettle();
    expect(find.byType(FullscreenImage), findsNothing);
    expect(copied, isEmpty);
  });
}
