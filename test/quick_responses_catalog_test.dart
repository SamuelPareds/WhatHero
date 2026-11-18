import 'dart:async';

import 'package:crm_whatsapp/core/services/quick_responses_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

typedef Catalog = List<Map<String, dynamic>>;

void main() {
  late List<StreamController<Catalog>> opened;
  late QuickResponsesCatalog catalog;

  setUp(() {
    opened = [];
    catalog = QuickResponsesCatalog(() {
      final c = StreamController<Catalog>();
      opened.add(c);
      return c.stream;
    });
  });

  tearDown(() {
    for (final c in opened) {
      c.close();
    }
  });

  test('arranca vacío y no escucha hasta start()', () {
    expect(catalog.value, isEmpty);
    expect(opened, isEmpty);
  });

  test('publica cada versión del catálogo y avisa', () async {
    var notified = 0;
    catalog.addListener(() => notified++);
    catalog.start();

    opened.single.add([{'id': 'a', 'title': 'Precios'}]);
    await pumpEventQueue();
    expect(catalog.value.map((q) => q['id']), ['a']);

    opened.single.add([{'id': 'a'}, {'id': 'b'}]);
    await pumpEventQueue();
    expect(catalog.value.map((q) => q['id']), ['a', 'b']);
    expect(notified, 2);
  });

  test('loaded distingue "todavía no sé" de "no hay respuestas"', () async {
    catalog.start();
    expect(catalog.loaded, isFalse);
    opened.single.add(const []);
    await pumpEventQueue();
    expect(catalog.loaded, isTrue);
    expect(catalog.value, isEmpty);
  });

  test('start() repetido no abre un segundo listener', () {
    catalog.start();
    catalog.start();
    catalog.start();
    expect(opened, hasLength(1));
  });

  test('un error conserva lo último conocido y el siguiente start() vuelve a escuchar', () async {
    catalog.start();
    opened.single.add([{'id': 'a'}]);
    await pumpEventQueue();

    opened.single.addError(Exception('permission-denied'));
    await pumpEventQueue();
    expect(catalog.value.map((q) => q['id']), ['a']);

    catalog.start();
    expect(opened, hasLength(2));
    opened.last.add([{'id': 'a'}, {'id': 'b'}]);
    await pumpEventQueue();
    expect(catalog.value.map((q) => q['id']), ['a', 'b']);
  });

  test('tras dispose deja de escuchar y start() no hace nada', () async {
    catalog.start();
    final first = opened.single;
    catalog.dispose();
    expect(first.hasListener, isFalse);

    catalog.start();
    expect(opened, hasLength(1));
  });
}
