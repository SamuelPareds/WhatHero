import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crm_whatsapp/features/chat/sticky_day_header.dart';

// La fecha flotante de la conversación (sticky_day_header.dart). Lo que no
// puede pasar: dos fechas apiladas arriba, una fecha que no es la del mensaje
// que tiene debajo, o una píldora que se queda pegada para siempre.
void main() {
  group('formatDayLabel', () {
    // Miércoles 18 de noviembre de 2026.
    final now = DateTime(2026, 11, 18, 10, 30);

    test('hoy y ayer van por calendario, no por horas', () {
      expect(formatDayLabel(DateTime(2026, 11, 18, 0, 1), now: now), 'Hoy');
      expect(formatDayLabel(DateTime(2026, 11, 17, 23, 59), now: now), 'Ayer');
      // A las 00:05, lo de hace diez minutos ya es de ayer.
      expect(
        formatDayLabel(DateTime(2026, 11, 17, 23, 55),
            now: DateTime(2026, 11, 18, 0, 5)),
        'Ayer',
      );
    });

    test('lo de antes lleva día de la semana, como WhatsApp', () {
      expect(formatDayLabel(DateTime(2026, 11, 16), now: now), 'lun 16 de nov');
      expect(formatDayLabel(DateTime(2026, 11, 11), now: now), 'mié 11 de nov');
      expect(formatDayLabel(DateTime(2026, 11, 7), now: now), 'sáb 7 de nov');
      expect(formatDayLabel(DateTime(2026, 1, 4), now: now), 'dom 4 de ene');
    });

    test('de otro año dice el año', () {
      expect(formatDayLabel(DateTime(2025, 12, 31), now: now),
          'mié 31 de dic de 2025');
      // El 2 de enero, lo del 31 de diciembre ya es de otro año.
      expect(
        formatDayLabel(DateTime(2026, 12, 31), now: DateTime(2027, 1, 2)),
        'jue 31 de dic de 2026',
      );
    });

    test('un reloj atrasado no da "mañana"', () {
      expect(formatDayLabel(DateTime(2026, 11, 19, 8), now: now), 'Hoy');
    });

    test('el cambio de horario no convierte ayer en hoy', () {
      // 8-mar-2026 empieza el horario de verano en EE. UU.: entre las dos
      // medianoches locales hay 23 h y `inDays` daba 0. Se cuenta por fecha.
      expect(
        calendarDaysAgo(DateTime(2026, 3, 8, 23), now: DateTime(2026, 3, 9, 0, 30)),
        1,
      );
      expect(
        calendarDaysAgo(DateTime(2026, 10, 31), now: DateTime(2026, 11, 2)),
        2,
      );
    });
  });

  group('stickyDayAt', () {
    final d1 = DateTime(2026, 11, 7);
    final d2 = DateTime(2026, 11, 11);
    DaySpan span(DateTime day, double top, double bottom) =>
        (day: day, top: top, bottom: bottom);

    test('el ítem que pasa por la línea decide el día', () {
      expect(
        stickyDayAt(
          items: [span(d1, -80, 10), span(d2, 10, 90)],
          separators: const [],
          line: 21,
          clearance: 40,
        ),
        d2,
      );
    });

    test('con un separador real asomado arriba, la flotante no se ve', () {
      // El separador va arriba del primer mensaje del día, con 12 px de aire:
      // el ítem de d2 empieza 12 px antes que su chip.
      DateTime? withSeparatorAt(double top) => stickyDayAt(
            items: [span(d1, top - 212, top - 12), span(d2, top - 12, top + 200)],
            separators: [span(d2, top, top + 26)],
            line: 21,
            clearance: 40,
          );
      // Más abajo de la zona: manda el día de arriba.
      expect(withSeparatorAt(60), d1);
      // Entrando por abajo de la píldora.
      expect(withSeparatorAt(34), isNull);
      // Justo donde va la píldora.
      expect(withSeparatorAt(8), isNull);
      // Saliendo por arriba, todavía con un borde visible.
      expect(withSeparatorAt(-24), isNull);
      // Ya se fue: vuelve la flotante, ahora con su día.
      expect(withSeparatorAt(-26), d2);
    });

    test('un separador más abajo no estorba', () {
      expect(
        stickyDayAt(
          items: [span(d1, -80, 200)],
          separators: [span(d2, 212, 238)],
          line: 21,
          clearance: 40,
        ),
        d1,
      );
    });

    test('sin mensaje bajo la línea no hay fecha', () {
      // Chat corto: arriba sólo hay fondo.
      expect(
        stickyDayAt(
            items: [span(d1, 300, 360)], separators: const [], line: 21, clearance: 40),
        isNull,
      );
      expect(
        stickyDayAt(items: const [], separators: const [], line: 21, clearance: 40),
        isNull,
      );
    });
  });

  group('StickyDayHeader en una conversación', () {
    // Cuatro días de 2024 (con año, así la etiqueta no depende de hoy), con
    // mensajes de alturas mezcladas como en un chat con fotos.
    const perDay = 25;
    final days = [
      DateTime(2024, 3, 4),
      DateTime(2024, 3, 5),
      DateTime(2024, 3, 9),
      DateTime(2024, 3, 12),
    ];
    final total = perDay * days.length;
    // Índice 0 = el más nuevo (abajo), como en MessagesView.
    DateTime dayOf(int i) => days[days.length - 1 - i ~/ perDay];
    double heightOf(int i) => 44 + (i * 37) % 160;
    bool firstOfDay(int i) => i == total - 1 || dayOf(i) != dayOf(i + 1);

    late ScrollController controller;
    late StickyDayTracker tracker;

    Widget chat() => MaterialApp(
          home: Scaffold(
            body: StickyDayHeader(
              tracker: tracker,
              child: ListView.builder(
                controller: controller,
                reverse: true,
                padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 16),
                itemCount: total,
                itemBuilder: (context, i) => DayProbe(
                  day: dayOf(i),
                  tracker: tracker,
                  child: Column(
                    key: ValueKey('item-$i'),
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (firstOfDay(i)) DaySeparator(day: dayOf(i), tracker: tracker),
                      SizedBox(height: heightOf(i), child: Text('m$i')),
                    ],
                  ),
                ),
              ),
            ),
          ),
        );

    setUp(() {
      controller = ScrollController();
      tracker = StickyDayTracker();
    });

    double pillOpacity(WidgetTester tester) => tester
        .widget<AnimatedOpacity>(find.byKey(StickyDayHeader.pillKey))
        .opacity;

    String pillText(WidgetTester tester) => tester
        .widget<Text>(find.descendant(
            of: find.byKey(StickyDayHeader.pillKey), matching: find.byType(Text)))
        .data!;

    // Lo que se ve en pantalla, medido por el framework y no por el código
    // que se prueba: qué mensaje está bajo la píldora y qué separadores
    // asoman en su zona.
    ({DateTime? dayUnderPill, bool separatorInZone}) screen(WidgetTester tester) {
      final pill = tester.getRect(find.byKey(StickyDayHeader.pillKey));
      final listTop = tester.getTopLeft(find.byType(ListView)).dy;
      DateTime? under;
      for (var i = 0; i < total; i++) {
        final f = find.byKey(ValueKey('item-$i'));
        if (f.evaluate().isEmpty) continue;
        final r = tester.getRect(f);
        if (r.top <= pill.center.dy && pill.center.dy < r.bottom) under = dayOf(i);
      }
      final inZone = find
          .descendant(of: find.byType(DaySeparator), matching: find.byType(DayChip))
          .evaluate()
          .map((e) => tester.getRect(find.byWidget(e.widget)))
          .any((r) => r.bottom > listTop && r.top < pill.bottom + 6);
      return (dayUnderPill: under, separatorInZone: inZone);
    }

    testWidgets('quieta, sin haber deslizado, no se ve', (tester) async {
      await tester.pumpWidget(chat());
      expect(pillOpacity(tester), 0);
    });

    testWidgets(
        'en cada posición: dice el día del mensaje de abajo, o se esconde '
        'si el separador real está ahí', (tester) async {
      tester.view.physicalSize = const Size(400, 700);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(chat());

      var shownSomething = false;
      var hidBySeparator = false;
      final labels = <String>{};
      // Recorre la conversación entera de abajo arriba. Empieza ya movida: en
      // el 0, sin haber deslizado, no tiene que verse.
      for (var offset = 23.0;; offset += 23) {
        final max = controller.position.maxScrollExtent;
        controller.jumpTo(offset.clamp(0, max));
        await tester.pump(); // el frame del scroll
        await tester.pump(); // el de la píldora, medida tras el anterior

        final s = screen(tester);
        if (pillOpacity(tester) == 1) {
          shownSomething = true;
          expect(s.separatorInZone, isFalse,
              reason: 'dos fechas apiladas arriba en offset $offset');
          expect(pillText(tester), formatDayLabel(s.dayUnderPill!),
              reason: 'fecha equivocada en offset $offset');
          labels.add(pillText(tester));
        } else {
          expect(s.separatorInZone || s.dayUnderPill == null, isTrue,
              reason: 'se escondió sin motivo en offset $offset');
          if (s.separatorInZone) hidBySeparator = true;
        }
        if (offset >= max) break;
      }
      expect(shownSomething, isTrue);
      expect(hidBySeparator, isTrue);
      // Pasó por los cuatro días.
      expect(labels, {for (final d in days) formatDayLabel(d)});
    });

    testWidgets('se va sola al dejar de deslizar', (tester) async {
      await tester.pumpWidget(chat());
      await tester.drag(find.byType(ListView), const Offset(0, 900));
      await tester.pump();
      await tester.pump();
      expect(pillOpacity(tester), 1);

      await tester.pumpAndSettle();
      // Todavía dentro del margen para leerla.
      await tester.pump(const Duration(milliseconds: 1000));
      expect(pillOpacity(tester), 1);

      await tester.pump(const Duration(milliseconds: 1500));
      expect(pillOpacity(tester), 0);
      // Conserva su texto al desvanecerse: no se encoge vacía.
      expect(pillText(tester), isNotEmpty);
    });

    testWidgets('volver a deslizar la trae de vuelta', (tester) async {
      await tester.pumpWidget(chat());
      await tester.drag(find.byType(ListView), const Offset(0, 900));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 3));
      expect(pillOpacity(tester), 0);

      await tester.drag(find.byType(ListView), const Offset(0, 400));
      await tester.pump();
      await tester.pump();
      expect(pillOpacity(tester), 1);
    });

    testWidgets('no intercepta los toques a la burbuja de abajo',
        (tester) async {
      await tester.pumpWidget(chat());
      await tester.drag(find.byType(ListView), const Offset(0, 900));
      await tester.pump();
      await tester.pump();
      expect(pillOpacity(tester), 1);
      final ignorePointer = find.ancestor(
          of: find.byKey(StickyDayHeader.pillKey),
          matching: find.byType(IgnorePointer));
      expect(
          tester.widgetList<IgnorePointer>(ignorePointer).any((w) => w.ignoring),
          isTrue);
    });
  });
}
