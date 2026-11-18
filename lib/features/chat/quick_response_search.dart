/// Buscar respuestas rápidas sin que importen mayúsculas ni acentos.
///
/// Con muchas respuestas guardadas, nadie se acuerda del título exacto. Por
/// eso la búsqueda mira el título, el texto y el nombre del archivo adjunto, y
/// "dirección", "DIRECCION" y "direccion" son lo mismo. La usan el "/" del
/// composer, el buscador del selector y la lista de Ajustes, así que las tres
/// encuentran lo mismo.
///
/// Es lógica silenciosa cuando falla: si se rompe, no hay error, sólo "no
/// existe". Las reglas viven en `test/quick_response_search_test.dart`.
library;

import 'package:crm_whatsapp/core/utils/quick_response_attachment.dart';

/// Un rango `[start, end)` dentro del texto ORIGINAL (no del plegado), listo
/// para resaltarlo en pantalla.
typedef MatchRange = ({int start, int end});

/// Texto preparado para comparar, y de qué posición del original salió cada
/// unidad. Plegar quita acentos y junta espacios, así que las posiciones no
/// coinciden: [origin] es lo que permite resaltar en el texto que se ve.
class FoldedText {
  final String text;
  final List<int> origin;
  const FoldedText._(this.text, this.origin);

  static const empty = FoldedText._('', []);

  /// Dónde aparece [needle] (ya plegado), en posiciones del original.
  MatchRange? find(String needle) {
    if (needle.isEmpty) return null;
    final at = text.indexOf(needle);
    if (at < 0) return null;
    return (start: origin[at], end: origin[at + needle.length - 1] + 1);
  }
}

/// Minúsculas, sin acentos (también los combinados de un texto NFD, el que
/// llega al pegar desde algunos teclados) y con cualquier racha de espacios o
/// saltos de línea convertida en un espacio. La ñ se pliega a n: buscar
/// "diseno" tiene que encontrar "diseño".
FoldedText foldForSearch(String s) {
  if (s.isEmpty) return FoldedText.empty;
  final out = StringBuffer();
  final origin = <int>[];
  var lastWasSpace = true; // así tampoco quedan espacios al inicio
  for (var i = 0; i < s.length; i++) {
    final unit = s.codeUnitAt(i);
    if (_isCombiningMark(unit)) continue;
    if (_isSpace(unit)) {
      if (!lastWasSpace) {
        out.writeCharCode(0x20);
        origin.add(i);
        lastWasSpace = true;
      }
      continue;
    }
    lastWasSpace = false;
    // ASCII sin crear Strings: es casi todo el texto.
    if (unit < 0x80) {
      out.writeCharCode(unit >= 0x41 && unit <= 0x5A ? unit + 0x20 : unit);
      origin.add(i);
      continue;
    }
    for (final lower in String.fromCharCode(unit).toLowerCase().codeUnits) {
      // 'İ'.toLowerCase() es 'i' + un punto combinado: el punto se va.
      if (_isCombiningMark(lower)) continue;
      out.writeCharCode(_fold[lower] ?? lower);
      origin.add(i);
    }
  }
  // Sin espacio al final: "anticipo " (con el espacio que deja el teclado del
  // celular) tiene que encontrar un texto que termina en "anticipo".
  var text = out.toString();
  if (text.endsWith(' ')) {
    text = text.substring(0, text.length - 1);
    origin.removeLast();
  }
  return FoldedText._(text, origin);
}

bool _isCombiningMark(int u) => u >= 0x0300 && u <= 0x036F;

bool _isSpace(int u) =>
    u == 0x20 ||
    (u >= 0x09 && u <= 0x0D) ||
    u == 0xA0 ||
    u == 0x1680 ||
    (u >= 0x2000 && u <= 0x200A) ||
    u == 0x2028 ||
    u == 0x2029 ||
    u == 0x202F ||
    u == 0x205F ||
    u == 0x3000;

// Letras latinas con marca → la letra base. Entra ya en minúscula.
const Map<int, int> _fold = {
  0xE0: 0x61, 0xE1: 0x61, 0xE2: 0x61, 0xE3: 0x61, 0xE4: 0x61, 0xE5: 0x61, // à á â ã ä å
  0x101: 0x61, 0x103: 0x61, 0x105: 0x61, // ā ă ą
  0xE7: 0x63, 0x107: 0x63, 0x109: 0x63, 0x10B: 0x63, 0x10D: 0x63, // ç ć ĉ ċ č
  0x111: 0x64, // đ
  0xE8: 0x65, 0xE9: 0x65, 0xEA: 0x65, 0xEB: 0x65, // è é ê ë
  0x113: 0x65, 0x115: 0x65, 0x117: 0x65, 0x119: 0x65, 0x11B: 0x65, // ē ĕ ė ę ě
  0xEC: 0x69, 0xED: 0x69, 0xEE: 0x69, 0xEF: 0x69, // ì í î ï
  0x129: 0x69, 0x12B: 0x69, 0x12D: 0x69, 0x12F: 0x69, 0x131: 0x69, // ĩ ī ĭ į ı
  0x142: 0x6C, // ł
  0xF1: 0x6E, 0x144: 0x6E, 0x146: 0x6E, 0x148: 0x6E, // ñ ń ņ ň
  0xF2: 0x6F, 0xF3: 0x6F, 0xF4: 0x6F, 0xF5: 0x6F, 0xF6: 0x6F, 0xF8: 0x6F, // ò ó ô õ ö ø
  0x14D: 0x6F, 0x14F: 0x6F, 0x151: 0x6F, // ō ŏ ő
  0x15B: 0x73, 0x161: 0x73, // ś š
  0xF9: 0x75, 0xFA: 0x75, 0xFB: 0x75, 0xFC: 0x75, // ù ú û ü
  0x169: 0x75, 0x16B: 0x75, 0x16D: 0x75, 0x16F: 0x75, 0x171: 0x75, 0x173: 0x75, // ũ ū ŭ ů ű ų
  0xFD: 0x79, 0xFF: 0x79, // ý ÿ
  0x17A: 0x7A, 0x17C: 0x7A, 0x17E: 0x7A, // ź ż ž
};

/// Una respuesta que coincide, con dónde coincide (para resaltarlo).
class QuickResponseMatch {
  /// El doc tal como lo publica el catálogo (`{...data, 'id': id}`).
  final Map<String, dynamic> response;
  final MatchRange? title;
  final MatchRange? text;
  final MatchRange? file;

  const QuickResponseMatch(this.response, {this.title, this.text, this.file});

  String get id => response['id'] as String? ?? '';
}

/// El catálogo ya plegado. Se arma una vez por versión del catálogo: buscar
/// por tecla sólo pliega la consulta.
class QuickResponseIndex {
  QuickResponseIndex(List<Map<String, dynamic>> catalog)
      : _entries = [
          for (final qr in catalog)
            (
              response: qr,
              title: foldForSearch(qr['title'] as String? ?? ''),
              text: foldForSearch(qr['text'] as String? ?? ''),
              // "catalogo.pdf" o "demo.mp4" tienen que encontrar su respuesta.
              file: foldForSearch(attachmentFromDoc(qr).name),
            ),
        ];

  final List<
      ({
        Map<String, dynamic> response,
        FoldedText title,
        FoldedText text,
        FoldedText file,
      })> _entries;

  /// Las que contienen [query] (una palabra o una frase) en el título, el
  /// texto o el nombre del archivo. Primero las que lo tienen en el título:
  /// es lo que el operador busca casi siempre, y su Enter de siempre sigue
  /// eligiendo lo mismo. Dentro de cada grupo, el orden del catálogo.
  /// Consulta vacía = todas.
  List<QuickResponseMatch> search(String query) {
    final needle = foldForSearch(query).text;
    if (needle.isEmpty) {
      return [for (final e in _entries) QuickResponseMatch(e.response)];
    }
    final byTitle = <QuickResponseMatch>[];
    final byContent = <QuickResponseMatch>[];
    for (final e in _entries) {
      final title = e.title.find(needle);
      final text = e.text.find(needle);
      final file = e.file.find(needle);
      if (title == null && text == null && file == null) continue;
      final match =
          QuickResponseMatch(e.response, title: title, text: text, file: file);
      (title != null ? byTitle : byContent).add(match);
    }
    return [...byTitle, ...byContent];
  }
}

/// La línea de vista previa de una fila: el texto en una línea y, si la
/// coincidencia está más adelante de lo que cabe, recortado para que empiece
/// cerca de ella. Sin eso, una respuesta encontrada por su contenido
/// mostraría el saludo del inicio y nadie entendería por qué apareció.
///
/// Devuelve el texto a mostrar y el rango a resaltar en él (o null).
({String text, MatchRange? highlight}) previewSnippet(
  String text,
  MatchRange? match, {
  int lead = 24,
}) {
  // Uno por uno, para que las posiciones del match sigan valiendo.
  final flat = text.replaceAll(RegExp(r'[\r\n\t]'), ' ');
  if (match == null) return (text: flat, highlight: null);
  if (match.start <= lead) return (text: flat, highlight: match);
  var from = match.start - lead;
  // Empezar en una palabra entera, si hay un espacio antes del match.
  final space = flat.indexOf(' ', from);
  if (space >= 0 && space < match.start) from = space + 1;
  const ellipsis = '…';
  final shift = ellipsis.length - from;
  return (
    text: '$ellipsis${flat.substring(from)}',
    highlight: (start: match.start + shift, end: match.end + shift),
  );
}
