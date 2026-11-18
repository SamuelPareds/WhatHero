import 'package:crm_whatsapp/features/chat/quick_response_picker.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> qr(String id, [String? title]) =>
    {'id': id, if (title != null) 'title': title};

List<String?> ids(List<Map<String, dynamic>> list) =>
    [for (final q in list) q['id'] as String?];

void main() {
  group('filterQuickResponses', () {
    final all = [qr('a', 'Precios'), qr('b', 'Horario'), qr('c', 'Promo precios')];

    test('el título contiene el filtro, sin distinguir mayúsculas', () {
      expect(ids(filterQuickResponses(all, 'PRECIO')), ['a', 'c']);
      expect(ids(filterQuickResponses(all, 'hor')), ['b']);
    });

    test('filtro vacío = todas, en el orden del catálogo', () {
      expect(ids(filterQuickResponses(all, '')), ['a', 'b', 'c']);
    });

    test('una respuesta sin título sólo aparece con el filtro vacío', () {
      final withUntitled = [...all, qr('d')];
      expect(ids(filterQuickResponses(withUntitled, '')), ['a', 'b', 'c', 'd']);
      expect(ids(filterQuickResponses(withUntitled, 'p')), ['a', 'c']);
    });

    test('sin coincidencias, lista vacía', () {
      expect(filterQuickResponses(all, 'xyz'), isEmpty);
    });
  });

  group('keepHighlight: el resaltado sigue a la misma respuesta', () {
    test('si la respuesta resaltada se movió de posición, la sigue', () {
      // Resaltada "b" (índice 1); llega una nueva arriba y "b" baja al 2.
      final before = [qr('a'), qr('b'), qr('c')];
      final after = [qr('nueva'), qr('a'), qr('b'), qr('c')];
      expect(keepHighlight(before: before, index: 1, after: after), 2);
    });

    test('si se editó sin moverse, se queda donde estaba', () {
      final before = [qr('a', 'Precios'), qr('b', 'Horario')];
      final after = [qr('a', 'Precios'), qr('b', 'Horario de verano')];
      expect(keepHighlight(before: before, index: 1, after: after), 1);
    });

    test('si se borró, se queda en el mismo índice', () {
      final before = [qr('a'), qr('b'), qr('c')];
      final after = [qr('a'), qr('c')];
      expect(keepHighlight(before: before, index: 1, after: after), 1);
    });

    test('si se borró la última, queda en la nueva última', () {
      final before = [qr('a'), qr('b'), qr('c')];
      final after = [qr('a'), qr('b')];
      expect(keepHighlight(before: before, index: 2, after: after), 1);
    });

    test('lista nueva vacía → 0', () {
      expect(keepHighlight(before: [qr('a')], index: 0, after: const []), 0);
    });

    test('el panel estaba cerrado (nada resaltado) → arriba', () {
      // El "/" llegó antes que el catálogo: no había lista previa.
      expect(keepHighlight(before: const [], index: 0, after: [qr('a'), qr('b')]), 0);
    });
  });
}
