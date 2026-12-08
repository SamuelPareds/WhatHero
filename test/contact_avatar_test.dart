import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crm_whatsapp/core/widgets/contact_avatar.dart';

// La inicial vive siempre debajo de la foto: si la foto no carga (sin red,
// token reemplazado, contacto que la ocultó) el avatar no queda vacío.
void main() {
  Widget host(Widget child) => MaterialApp(
    home: Scaffold(body: Center(child: child)),
  );

  testWidgets('sin foto es la inicial', (tester) async {
    await tester.pumpWidget(host(const ContactAvatar(initial: 'A', size: 52)));
    expect(find.text('A'), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });

  testWidgets('con foto, la imagen va encima de la inicial', (tester) async {
    await tester.pumpWidget(
      host(
        const ContactAvatar(
          initial: 'A',
          size: 52,
          photoUrl:
              'https://firebasestorage.googleapis.com/v0/b/b/o/x?alt=media',
        ),
      ),
    );
    expect(find.byType(Image), findsOneWidget);
    expect(find.text('A'), findsOneWidget);
  });

  testWidgets('si la foto falla, se sigue viendo la inicial', (tester) async {
    // En los tests de widgets toda petición de red responde 400.
    await tester.pumpWidget(
      host(
        const ContactAvatar(
          initial: 'A',
          size: 80,
          rounded: true,
          lowResUrl: 'https://firebasestorage.googleapis.com/v0/b/b/o/thumb',
          photoUrl: 'https://firebasestorage.googleapis.com/v0/b/b/o/full',
          decodeWidth: 160,
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(find.text('A'), findsOneWidget);
  });

  testWidgets('mide lo que se le pide', (tester) async {
    await tester.pumpWidget(host(const ContactAvatar(initial: 'A', size: 34)));
    expect(tester.getSize(find.byType(ContactAvatar)), const Size(34, 34));
  });
}
