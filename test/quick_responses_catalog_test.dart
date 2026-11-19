import 'dart:async';

import 'package:crm_whatsapp/core/services/quick_responses_catalog.dart';
import 'package:crm_whatsapp/core/utils/quick_responses_location.dart';
import 'package:flutter_test/flutter_test.dart';

typedef Catalog = List<Map<String, dynamic>>;

final own = QuickResponsesLocation.forSession(accountId: 'acc', sessionId: '5215500000001', root: 'accounts');
final shared = QuickResponsesLocation.forSession(
  accountId: 'acc',
  sessionId: '5215500000001',
  catalogId: 'cat1',
  root: 'accounts',
);

void main() {
  late List<({QuickResponsesLocation at, StreamController<Catalog> c})> opened;
  late QuickResponsesCatalog catalog;

  setUp(() {
    opened = [];
    catalog = QuickResponsesCatalog(own, (at) {
      final c = StreamController<Catalog>();
      opened.add((at: at, c: c));
      return c.stream;
    });
  });

  tearDown(() {
    for (final o in opened) {
      o.c.close();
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

    opened.single.c.add([{'id': 'a', 'title': 'Precios'}]);
    await pumpEventQueue();
    expect(catalog.value.map((q) => q['id']), ['a']);

    opened.single.c.add([{'id': 'a'}, {'id': 'b'}]);
    await pumpEventQueue();
    expect(catalog.value.map((q) => q['id']), ['a', 'b']);
    expect(notified, 2);
  });

  test('loaded distingue "todavía no sé" de "no hay respuestas"', () async {
    catalog.start();
    expect(catalog.loaded, isFalse);
    opened.single.c.add(const []);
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
    opened.single.c.add([{'id': 'a'}]);
    await pumpEventQueue();

    opened.single.c.addError(Exception('permission-denied'));
    await pumpEventQueue();
    expect(catalog.value.map((q) => q['id']), ['a']);

    catalog.start();
    expect(opened, hasLength(2));
    opened.last.c.add([{'id': 'a'}, {'id': 'b'}]);
    await pumpEventQueue();
    expect(catalog.value.map((q) => q['id']), ['a', 'b']);
  });

  test('tras dispose deja de escuchar y start() no hace nada', () async {
    catalog.start();
    final first = opened.single.c;
    catalog.dispose();
    expect(first.hasListener, isFalse);

    catalog.start();
    expect(opened, hasLength(1));
  });

  group('las respuestas se mudan (compartir o dejar de compartir)', () {
    test('la misma ubicación no hace nada: ni corta el listener ni vacía la lista', () async {
      catalog.start();
      opened.single.c.add([{'id': 'a'}]);
      await pumpEventQueue();

      catalog.retarget(QuickResponsesLocation.forSession(
        accountId: 'acc',
        sessionId: '5215500000001',
        root: 'accounts',
      ));
      expect(opened, hasLength(1));
      expect(opened.single.c.hasListener, isTrue);
      expect(catalog.value.map((q) => q['id']), ['a']);
      expect(catalog.loaded, isTrue);
    });

    test('otra ubicación suelta la vieja, se vacía, avisa y escucha la nueva', () async {
      catalog.start();
      opened.single.c.add([{'id': 'a'}]);
      await pumpEventQueue();
      var notified = 0;
      catalog.addListener(() => notified++);

      catalog.retarget(shared);
      expect(catalog.location, shared);
      expect(opened.first.c.hasListener, isFalse);
      expect(opened.last.at, shared);
      // El "/" no puede ofrecer una respuesta que ya no existe donde se guarda.
      expect(catalog.value, isEmpty);
      expect(catalog.loaded, isFalse);
      expect(notified, greaterThan(0));

      opened.last.c.add([{'id': 'b'}]);
      await pumpEventQueue();
      expect(catalog.value.map((q) => q['id']), ['b']);
      expect(catalog.loaded, isTrue);
    });

    test('avisa aunque la lista ya estuviera vacía: el editor abierto tiene que enterarse', () async {
      catalog.start();
      opened.single.c.add(const []);
      await pumpEventQueue();
      var notified = 0;
      catalog.addListener(() => notified++);

      catalog.retarget(shared);
      expect(notified, 1);
    });

    test('si nadie pidió escuchar, mudarse no abre un listener', () {
      catalog.retarget(shared);
      expect(opened, isEmpty);
      catalog.start();
      expect(opened.single.at, shared);
    });

    test('un error de la ubicación vieja no tumba el listener de la nueva', () async {
      catalog.start();
      final old = opened.single.c;
      catalog.retarget(shared);
      old.addError(Exception('permission-denied'));
      await pumpEventQueue();

      catalog.start(); // no debe abrir otro: el de la nueva sigue vivo
      expect(opened, hasLength(2));
    });
  });
}
