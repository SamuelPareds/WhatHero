import 'package:crm_whatsapp/features/chat/quick_response_search.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> qr(String id, String title, [String text = '', Map<String, dynamic>? extra]) =>
    {'id': id, 'title': title, 'text': text, ...?extra};

List<String> ids(List<QuickResponseMatch> list) => [for (final m in list) m.id];

String cut(String s, MatchRange? r) => r == null ? '' : s.substring(r.start, r.end);

void main() {
  group('foldForSearch: mayúsculas y acentos no importan', () {
    test('minúsculas y sin acentos', () {
      expect(foldForSearch('Dirección ÁREA Pingüino').text, 'direccion area pinguino');
    });

    test('la ñ se pliega a n: "diseno" encuentra "diseño"', () {
      expect(foldForSearch('Diseño Año').text, 'diseno ano');
    });

    test('acentos combinados (texto NFD pegado) también se van', () {
      // "café" escrito como "cafe" + U+0301.
      expect(foldForSearch('café').text, 'cafe');
    });

    test('saltos de línea, tabuladores y rachas de espacios = un espacio', () {
      expect(foldForSearch('  hola\n\n  mundo\t !  ').text, 'hola mundo !');
    });

    test('la posición original de cada letra sobrevive al plegado', () {
      const s = 'Á  b';
      final f = foldForSearch(s);
      expect(f.text, 'a b');
      expect(f.origin, [0, 1, 3]);
    });
  });

  group('search', () {
    final catalog = [
      qr('a', 'Gracias', '¡Muchas gracias por preferirnos!'),
      qr('b', 'Dirección', 'Estamos en Av. Reforma 123, CDMX.'),
      qr('c', 'Promo', 'Con un anticipo de \$500 apartas tu cita.'),
      qr('d', 'Anticipo', 'El anticipo se paga por transferencia.'),
      qr('e', 'Catálogo', '', {
        'documentUrl': 'https://x/catalogo.pdf',
        'documentName': 'Catálogo Otoño.pdf',
      }),
    ];
    final index = QuickResponseIndex(catalog);

    test('consulta vacía = todas, en el orden del catálogo', () {
      expect(ids(index.search('')), ['a', 'b', 'c', 'd', 'e']);
      expect(ids(index.search('   ')), ['a', 'b', 'c', 'd', 'e']);
    });

    test('sin acentos ni mayúsculas en la consulta ni en lo guardado', () {
      expect(ids(index.search('DIRECCION')), ['b']);
      expect(ids(index.search('dirección')), ['b']);
    });

    test('encuentra por el contenido, no sólo por el título', () {
      expect(ids(index.search('reforma')), ['b']);
    });

    test('primero las que lo tienen en el título; luego las que lo mencionan', () {
      // "Anticipo" (d) por título va antes que "Promo" (c), que sólo lo
      // menciona, aunque en el catálogo esté después.
      expect(ids(index.search('anticipo')), ['d', 'c']);
    });

    test('una frase con espacios, aunque el texto tenga saltos de línea', () {
      final withBreaks = QuickResponseIndex([
        qr('x', 'Pago', 'Puedes pagar por\ntransferencia   bancaria o en efectivo'),
      ]);
      expect(ids(withBreaks.search('transferencia bancaria')), ['x']);
      expect(ids(withBreaks.search('pagar por transferencia')), ['x']);
    });

    test('el nombre del archivo adjunto también cuenta', () {
      expect(ids(index.search('otono')), ['e']);
    });

    test('nada coincide → vacío', () {
      expect(index.search('zapato'), isEmpty);
    });

    test('el espacio que deja el teclado al final no estorba', () {
      expect(ids(index.search('preferirnos ')), ['a']);
    });

    test('el rango resaltado apunta al texto original, con sus acentos', () {
      final m = index.search('direccion').single;
      expect(cut('Dirección', m.title), 'Dirección');

      final pago = QuickResponseIndex([qr('p', 'Pago', 'Pagos por TRANSFERENCIA bancaria')])
          .search('transferencia bancaria')
          .single;
      expect(cut('Pagos por TRANSFERENCIA bancaria', pago.text), 'TRANSFERENCIA bancaria');
    });

    test('con texto NFD, el resaltado incluye el acento combinado', () {
      const text = 'Un café gratis';
      final m = QuickResponseIndex([qr('n', 'Promo', text)]).search('cafe gratis').single;
      expect(cut(text, m.text), 'café gratis');
    });
  });

  group('previewSnippet: la vista previa muestra por qué apareció', () {
    test('sin coincidencia en el texto: el texto en una línea', () {
      final p = previewSnippet('Hola\nmundo', null);
      expect(p.text, 'Hola mundo');
      expect(p.highlight, isNull);
    });

    test('coincidencia al inicio: no se recorta', () {
      const text = 'Anticipo de 500';
      final p = previewSnippet(text, (start: 0, end: 8));
      expect(p.text, text);
      expect(cut(p.text, p.highlight), 'Anticipo');
    });

    test('coincidencia lejos: empieza cerca de ella, en palabra entera, con …', () {
      const text = 'Hola, gracias por escribirnos. Para apartar tu cita pedimos un anticipo de 500.';
      final at = text.indexOf('anticipo');
      final p = previewSnippet(text, (start: at, end: at + 'anticipo'.length));
      expect(p.text.startsWith('…'), isTrue);
      expect(p.text.contains('anticipo de 500.'), isTrue);
      expect(cut(p.text, p.highlight), 'anticipo');
      // No empieza a media palabra.
      expect(p.text[1], isNot(' '));
      expect(text.contains(' ${p.text.substring(1).split(' ').first} '), isTrue);
    });
  });
}
