import 'dart:async';

import 'package:crm_whatsapp/features/settings/delete_session_dialog.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

// Eliminar una línea que comparte sus respuestas rápidas pregunta qué hacer
// con ellas. Por defecto se quedan en las otras líneas: borrarlas también deja
// a otra sucursal sin respuestas, y tiene que ser una elección explícita.
void main() {
  const phone = '5215512345678';

  Future<void> pump(
    WidgetTester tester, {
    String? catalogId,
    Future<List<String>> Function()? loadSharedWith,
  }) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: DeleteSessionDialog(
          accountId: 'acc',
          sessionId: phone,
          alias: 'Matriz',
          phone: phone,
          quickResponsesCatalogId: catalogId,
          loadSharedWith: loadSharedWith,
        ),
      ),
    ));
    await tester.pump();
  }

  ElevatedButton deleteButton(WidgetTester tester) =>
      tester.widget<ElevatedButton>(find.widgetWithText(ElevatedButton, 'Eliminar para siempre'));

  testWidgets('sin compartir no pregunta nada: las respuestas se borran con la línea', (tester) async {
    await pump(tester);
    expect(find.textContaining('respuestas rápidas y mensajes internos'), findsOneWidget);
    expect(find.textContaining('Dejarlas en'), findsNothing);
  });

  testWidgets('compartiendo, "Dejarlas" viene marcado; "Borrarlas también" avisa qué pasa', (tester) async {
    await pump(tester, catalogId: 'cat1', loadSharedWith: () async => ['Sucursal 2']);
    await tester.pump();

    expect(find.text('Notas, etiquetas y mensajes internos del equipo.'), findsOneWidget);
    expect(find.text('Dejarlas en «Sucursal 2»'), findsOneWidget);
    final keep = find.ancestor(of: find.text('Dejarlas en «Sucursal 2»'), matching: find.byType(Row));
    expect(find.descendant(of: keep, matching: find.byIcon(Icons.radio_button_checked)), findsOneWidget);
    expect(find.textContaining('se queda sin respuestas rápidas'), findsNothing);

    await tester.tap(find.text('Borrarlas también de «Sucursal 2»'));
    await tester.pump();
    expect(find.text('«Sucursal 2» se queda sin respuestas rápidas.'), findsOneWidget);
  });

  testWidgets('no deja eliminar hasta saber con quién comparte', (tester) async {
    final names = Completer<List<String>>();
    await pump(tester, catalogId: 'cat1', loadSharedWith: () => names.future);
    await tester.enterText(find.byType(TextField), '5678');
    await tester.pump();
    expect(deleteButton(tester).onPressed, isNull);

    names.complete(['Sucursal 2']);
    await tester.pump();
    await tester.pump();
    expect(deleteButton(tester).onPressed, isNotNull);
  });

  testWidgets('un catálogo de una sola línea es "sin compartir": no pregunta', (tester) async {
    await pump(tester, catalogId: 'cat1', loadSharedWith: () async => const []);
    await tester.pump();
    expect(find.textContaining('Dejarlas en'), findsNothing);
    expect(find.textContaining('respuestas rápidas y mensajes internos'), findsOneWidget);
  });

  testWidgets('si no se puede saber con quién comparte, se elimina con el default (se quedan)', (tester) async {
    await pump(tester, catalogId: 'cat1', loadSharedWith: () async => throw Exception('offline'));
    await tester.pump();
    await tester.enterText(find.byType(TextField), '5678');
    await tester.pump();
    expect(find.textContaining('Borrarlas también'), findsNothing);
    expect(deleteButton(tester).onPressed, isNotNull);
  });
}
