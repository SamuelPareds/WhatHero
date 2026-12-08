import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crm_whatsapp/features/chat/widgets/chat_header_title.dart';

// En celular el encabezado es la única entrada a la info del contacto (el ⓘ
// se quitó por ancho). El ancho a 360 dp lo fija test/chat_nav_stepper_test.dart.
void main() {
  Widget host({required VoidCallback onTap}) => MaterialApp(
    home: Scaffold(
      appBar: AppBar(
        title: ChatHeaderTitle(
          name: 'Ana López',
          initial: 'A',
          subtitle: const Text('tu turno'),
          onTap: onTap,
        ),
      ),
    ),
  );

  testWidgets('tocar el nombre abre la info del contacto', (tester) async {
    var taps = 0;
    await tester.pumpWidget(host(onTap: () => taps++));
    await tester.tap(find.text('Ana López'));
    expect(taps, 1);
  });

  testWidgets('tocar la foto también', (tester) async {
    var taps = 0;
    await tester.pumpWidget(host(onTap: () => taps++));
    await tester.tap(find.text('A'));
    expect(taps, 1);
  });

  testWidgets('sin foto muestra la inicial y el subtítulo', (tester) async {
    await tester.pumpWidget(host(onTap: () {}));
    expect(find.text('A'), findsOneWidget);
    expect(find.text('tu turno'), findsOneWidget);
    expect(find.byType(Image), findsNothing);
  });
}
