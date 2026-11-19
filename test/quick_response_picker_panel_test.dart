import 'dart:async';

import 'package:crm_whatsapp/core/services/quick_responses_catalog.dart';
import 'package:crm_whatsapp/core/utils/quick_responses_location.dart';
import 'package:crm_whatsapp/features/chat/quick_response_picker.dart';
import 'package:crm_whatsapp/features/chat/widgets/quick_response_picker_panel.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

typedef Catalog = List<Map<String, dynamic>>;

Map<String, dynamic> qr(String id, String title, [String text = '']) =>
    {'id': id, 'title': title, 'text': text};

final testLocation = QuickResponsesLocation.forSession(accountId: 'acc', sessionId: '5215500000001', root: 'accounts');

void main() {
  late StreamController<Catalog> source;
  late QuickResponsesCatalog catalog;
  late QuickResponsePicker picker;
  late List<String> selected;
  late int edits;
  late int searchClosed;

  Future<void> pumpPanel(WidgetTester tester, {double maxHeight = 400, double width = 360}) async {
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Align(
          alignment: Alignment.bottomCenter,
          child: SizedBox(
            width: width,
            child: QuickResponsePickerPanel(
              picker: picker,
              maxHeight: maxHeight,
              onSelect: (r) => selected.add(r['id'] as String),
              onEdit: () => edits++,
              onSearchClosed: () => searchClosed++,
            ),
          ),
        ),
      ),
    ));
  }

  Future<void> load(WidgetTester tester, Catalog list) async {
    await tester.runAsync(() async {
      source.add(list);
      await pumpEventQueue();
    });
    await tester.pump();
  }

  setUp(() {
    source = StreamController<Catalog>();
    catalog = QuickResponsesCatalog(testLocation, (_) => source.stream)..start();
    picker = QuickResponsePicker(catalog);
    selected = [];
    edits = 0;
    searchClosed = 0;
  });

  tearDown(() {
    picker.dispose();
    catalog.dispose();
    source.close();
  });

  final sample = [
    qr('a', 'Gracias', '¡Muchas gracias por preferirnos! Esperamos poder atenderte pronto.'),
    qr('b', 'Dirección', 'Estamos en Av. Reforma 123, CDMX.'),
    qr('c', 'Promo', 'Hola, para apartar tu cita en la promoción pedimos un anticipo de \$500.'),
  ];

  testWidgets('sin "/" no pinta nada', (tester) async {
    await pumpPanel(tester);
    await load(tester, sample);
    expect(find.text('Respuestas rápidas'), findsNothing);
  });

  testWidgets('con "/": encabezado con buscar y Editar, y las respuestas', (tester) async {
    await pumpPanel(tester);
    await load(tester, sample);
    picker.composerChanged('/', 1);
    await tester.pump();

    expect(find.text('Respuestas rápidas'), findsOneWidget);
    expect(find.text('Editar'), findsOneWidget);
    expect(find.byTooltip('Buscar en título y contenido'), findsOneWidget);
    expect(find.textContaining('Gracias'), findsWidgets);
    expect(find.textContaining('Dirección'), findsOneWidget);
  });

  testWidgets('Editar avisa; tocar una fila la elige', (tester) async {
    await pumpPanel(tester);
    await load(tester, sample);
    picker.composerChanged('/', 1);
    await tester.pump();

    await tester.tap(find.text('Editar'));
    expect(edits, 1);

    await tester.tap(find.textContaining('Dirección'));
    expect(selected, ['b']);
  });

  testWidgets('el buscador abre con lo escrito, encuentra por contenido y sin acentos', (tester) async {
    await pumpPanel(tester);
    await load(tester, sample);
    picker.composerChanged('/antic', 6);
    await tester.pump();

    await tester.tap(find.byTooltip('Buscar en título y contenido'));
    await tester.pump();
    await tester.pump();

    final field = find.byType(TextField);
    expect(field, findsOneWidget);
    expect(tester.widget<TextField>(field).controller!.text, 'antic');
    expect(tester.widget<TextField>(field).focusNode!.hasFocus, isTrue);

    await tester.enterText(field, 'PROMOCION');
    await tester.pump();
    // La vista previa arranca cerca de lo que coincidió.
    expect(find.textContaining('promoción', findRichText: true), findsOneWidget);

    await tester.enterText(field, 'zapato');
    await tester.pump();
    expect(find.text('Ninguna respuesta tiene «zapato»'), findsOneWidget);
  });

  testWidgets('en el buscador: ↓ y Enter eligen; Esc lo cierra y devuelve el foco', (tester) async {
    await pumpPanel(tester);
    await load(tester, sample);
    picker.composerChanged('/', 1);
    await tester.pump();
    await tester.tap(find.byTooltip('Buscar en título y contenido'));
    await tester.pump();
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(selected, ['b']);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pump();
    expect(picker.searching, isFalse);
    expect(searchClosed, 1);
    expect(find.text('Respuestas rápidas'), findsOneWidget);
  });

  testWidgets('Enter sin resultados no elige nada', (tester) async {
    await pumpPanel(tester);
    await load(tester, sample);
    picker.composerChanged('/', 1);
    await tester.pump();
    await tester.tap(find.byTooltip('Buscar en título y contenido'));
    await tester.pump();
    await tester.pump();
    await tester.enterText(find.byType(TextField), 'zapato');
    await tester.pump();

    await tester.sendKeyEvent(LogicalKeyboardKey.enter);
    expect(selected, isEmpty);
  });

  testWidgets('con muchas respuestas crece hasta maxHeight y scrollea, sin desbordar a 360dp', (tester) async {
    await pumpPanel(tester, maxHeight: 300);
    await load(tester, [
      for (var i = 0; i < 40; i++)
        qr('$i', 'Respuesta con un título larguísimo que no cabe en una línea número $i',
            'Texto también muy largo para ver que la vista previa se corta bien $i'),
    ]);
    picker.composerChanged('/', 1);
    await tester.pump();

    expect(tester.takeException(), isNull);
    final size = tester.getSize(find.byType(QuickResponsePickerPanel));
    expect(size.height, lessThanOrEqualTo(300));
    expect(size.height, greaterThan(250), reason: 'con 40 respuestas usa todo el alto');

    // ↓ hasta el fondo: la fila resaltada se trae a la vista.
    for (var i = 0; i < 39; i++) {
      picker.move(1);
    }
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('número 39'), findsOneWidget);
  });

  testWidgets('con pocas respuestas mide sólo lo que necesita', (tester) async {
    await pumpPanel(tester, maxHeight: 400);
    await load(tester, sample);
    picker.composerChanged('/', 1);
    await tester.pump();
    final size = tester.getSize(find.byType(QuickResponsePickerPanel));
    expect(
      size.height,
      closeTo(QuickResponsePickerPanel.headerHeight + 1 + 3 * QuickResponsePickerPanel.rowHeight, 2),
    );
  });

  testWidgets('en un alto mínimo se ve la lista sola, sin desbordar', (tester) async {
    await pumpPanel(tester, maxHeight: 60);
    await load(tester, sample);
    picker.composerChanged('/', 1);
    await tester.pump();
    expect(tester.takeException(), isNull);
    expect(find.text('Respuestas rápidas'), findsNothing);
    expect(find.textContaining('Gracias'), findsWidgets);
  });
}
