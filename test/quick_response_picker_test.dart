import 'dart:async';
import 'dart:ui' show TextRange;

import 'package:crm_whatsapp/core/services/quick_responses_catalog.dart';
import 'package:crm_whatsapp/core/utils/quick_responses_location.dart';
import 'package:crm_whatsapp/features/chat/quick_response_picker.dart';
import 'package:flutter_test/flutter_test.dart';

typedef Catalog = List<Map<String, dynamic>>;

Map<String, dynamic> qr(String id, String title, [String text = '']) =>
    {'id': id, 'title': title, 'text': text};

List<String> ids(QuickResponsePicker p) => [for (final m in p.results) m.id];

final testLocation = QuickResponsesLocation.forSession(accountId: 'acc', sessionId: '5215500000001', root: 'accounts');

void main() {
  group('activeSlashToken', () {
    test('al inicio o después de un espacio o salto de línea', () {
      expect(activeSlashToken('/gra', 4), const TextRange(start: 0, end: 4));
      expect(activeSlashToken('hola /gra', 9), const TextRange(start: 5, end: 9));
      expect(activeSlashToken('hola\n/gra', 9), const TextRange(start: 5, end: 9));
    });

    test('"http://", "y/o" y "12/05" no abren el selector', () {
      expect(activeSlashToken('http://', 7), isNull);
      expect(activeSlashToken('y/o', 3), isNull);
      expect(activeSlashToken('el 12/05', 8), isNull);
    });

    test('un espacio después del "/" lo corta', () {
      expect(activeSlashToken('/gra cias', 9), isNull);
    });

    test('cursor fuera del texto: nada', () {
      expect(activeSlashToken('/a', 5), isNull);
      expect(activeSlashToken('/a', -1), isNull);
    });
  });

  group('keepHighlight: el resaltado sigue a la misma respuesta', () {
    test('si se movió de posición, la sigue', () {
      expect(keepHighlight(before: ['a', 'b', 'c'], index: 1, after: ['nueva', 'a', 'b', 'c']), 2);
    });

    test('si se borró, se queda en el mismo índice; si era la última, en la nueva última', () {
      expect(keepHighlight(before: ['a', 'b', 'c'], index: 1, after: ['a', 'c']), 1);
      expect(keepHighlight(before: ['a', 'b', 'c'], index: 2, after: ['a', 'b']), 1);
    });

    test('lista nueva vacía, o no había nada antes → 0', () {
      expect(keepHighlight(before: ['a'], index: 0, after: const []), 0);
      expect(keepHighlight(before: const [], index: 0, after: ['a', 'b']), 0);
    });
  });

  group('QuickResponsePicker', () {
    late StreamController<Catalog> source;
    late QuickResponsesCatalog catalog;
    late QuickResponsePicker picker;

    Future<void> publish(Catalog list) async {
      source.add(list);
      await pumpEventQueue();
    }

    setUp(() async {
      source = StreamController<Catalog>();
      catalog = QuickResponsesCatalog(testLocation, (_) => source.stream)..start();
      await publish([
        qr('a', 'Gracias', 'Muchas gracias por preferirnos'),
        qr('b', 'Dirección', 'Av. Reforma 123'),
        qr('c', 'Promo', 'Con un anticipo apartas tu cita'),
        qr('d', 'Anticipo', 'Se paga por transferencia bancaria'),
      ]);
      picker = QuickResponsePicker(catalog);
    });

    tearDown(() async {
      picker.dispose();
      catalog.dispose();
      await source.close();
    });

    test('sin "/" no hay panel, y escribir normal no avisa a nadie', () {
      var notified = 0;
      picker.addListener(() => notified++);
      picker.composerChanged('hola', 4);
      picker.composerChanged('hola que tal', 12);
      expect(picker.visible, isFalse);
      expect(notified, 0);
    });

    test('"/" solo muestra todas; "/dir" filtra sin acentos', () {
      picker.composerChanged('/', 1);
      expect(picker.visible, isTrue);
      expect(ids(picker), ['a', 'b', 'c', 'd']);

      picker.composerChanged('/dir', 4);
      expect(ids(picker), ['b']);
      expect(picker.filter, 'dir');
    });

    test('el "/" también busca en el contenido: el título primero', () {
      picker.composerChanged('/anticipo', 9);
      expect(ids(picker), ['d', 'c']);
      expect(picker.highlighted!.id, 'd');
    });

    test('"/xyz" sin coincidencias no abre el panel ni se queda con el Enter', () {
      picker.composerChanged('/xyz', 4);
      expect(picker.visible, isFalse);
      expect(picker.hasRows, isFalse);
      expect(picker.highlighted, isNull);
    });

    test('Esc cierra y no reaparece al seguir escribiendo; un "/" nuevo sí abre', () {
      picker.composerChanged('/gr', 3);
      picker.dismiss();
      expect(picker.visible, isFalse);

      picker.composerChanged('/gra', 4);
      expect(picker.visible, isFalse, reason: 'mismo "/": sigue cerrado');

      // Borrar el "/" y volver a escribirlo es otra invocación.
      picker.composerChanged('', 0);
      picker.composerChanged('/', 1);
      expect(picker.visible, isTrue);
    });

    test('un "/" en otra posición es otra invocación aunque el anterior se cerrara', () {
      picker.composerChanged('/gr', 3);
      picker.dismiss();
      picker.composerChanged('/gr hola /', 10);
      expect(picker.visible, isTrue);
    });

    test('release suelta el token: un cambio del catálogo no reabre el panel', () async {
      picker.composerChanged('/gra', 4);
      final token = picker.token;
      picker.release();
      expect(token, const TextRange(start: 0, end: 4));
      expect(picker.token, isNull);

      await publish([qr('a', 'Gracias'), qr('z', 'Gracias 2')]);
      expect(picker.visible, isFalse);
    });

    test('↑/↓ dan la vuelta; el hover mueve el mismo resaltado', () {
      picker.composerChanged('/', 1);
      picker.move(-1);
      expect(picker.highlighted!.id, 'd');
      picker.move(1);
      expect(picker.highlighted!.id, 'a');
      picker.hover(2);
      expect(picker.highlighted!.id, 'c');
    });

    test('un filtro nuevo vuelve arriba y sube listVersion', () {
      picker.composerChanged('/', 1);
      picker.move(2);
      final version = picker.listVersion;
      picker.composerChanged('/a', 2);
      expect(picker.highlight, 0);
      expect(picker.listVersion, greaterThan(version));
    });

    test('el catálogo cambia con el panel abierto: el resaltado sigue a la misma', () async {
      picker.composerChanged('/', 1);
      picker.move(1); // "b"
      final version = picker.listVersion;

      // Otro dispositivo agrega una respuesta arriba.
      await publish([
        qr('n', 'Nueva'),
        qr('a', 'Gracias'),
        qr('b', 'Dirección'),
        qr('c', 'Promo'),
        qr('d', 'Anticipo'),
      ]);
      expect(picker.highlighted!.id, 'b');
      expect(picker.listVersion, version, reason: 'el panel no vuelve arriba');
    });

    test('si el "/" llegó antes que el catálogo, el panel se abre solo al llegar', () async {
      final emptySource = StreamController<Catalog>();
      final lateCatalog = QuickResponsesCatalog(testLocation, (_) => emptySource.stream)..start();
      final p = QuickResponsePicker(lateCatalog);
      p.composerChanged('/', 1);
      expect(p.visible, isFalse);

      emptySource.add([qr('a', 'Gracias')]);
      await pumpEventQueue();
      expect(p.visible, isTrue);
      expect(ids(p), ['a']);

      p.dispose();
      lateCatalog.dispose();
      await emptySource.close();
    });

    group('buscador del panel', () {
      test('abre con lo escrito después del "/" y admite frases', () {
        picker.composerChanged('/trans', 6);
        picker.startSearch();
        expect(picker.searching, isTrue);
        expect(picker.query, 'trans');

        picker.setQuery('transferencia bancaria');
        expect(ids(picker), ['d']);
      });

      test('sin resultados el panel se queda (dice que no hay) y no se queda con el Enter', () {
        picker.composerChanged('/', 1);
        picker.startSearch();
        picker.setQuery('zapato');
        expect(picker.visible, isTrue);
        expect(picker.results, isEmpty);
        expect(picker.hasRows, isFalse);
        expect(picker.highlighted, isNull);
      });

      test('cerrar el buscador vuelve a lo que filtra el "/"', () {
        picker.composerChanged('/gra', 4);
        picker.startSearch();
        picker.setQuery('reforma');
        expect(ids(picker), ['b']);
        picker.stopSearch();
        expect(picker.searching, isFalse);
        expect(ids(picker), ['a']);
      });

      test('volver a escribir en el composer manda sobre la búsqueda', () {
        picker.composerChanged('/', 1);
        picker.startSearch();
        picker.setQuery('reforma');
        picker.composerChanged('/pro', 4);
        expect(picker.searching, isFalse);
        expect(ids(picker), ['c']);
      });

      test('Esc del composer (o el atrás) también cierra el buscador', () {
        picker.composerChanged('/', 1);
        picker.startSearch();
        picker.dismiss();
        expect(picker.visible, isFalse);
        expect(picker.searching, isFalse);
      });

      test('no se abre sin panel visible', () {
        picker.composerChanged('/xyz', 4);
        picker.startSearch();
        expect(picker.searching, isFalse);
      });
    });
  });
}
