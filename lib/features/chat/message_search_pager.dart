/// Recorrido paginado del buscador de mensajes (`message_index`).
///
/// Firestore resuelve una sola palabra (`array-contains` del token más largo),
/// ordenada de lo más nuevo a lo más viejo. La frase completa se filtra aquí,
/// en el cliente. Antes se pedían 50 y ya: con palabras comunes ("hola" tiene
/// miles) solo salían los mensajes de los últimos días, y una frase podía no
/// encontrar nada aunque existiera más atrás. Ver CLAUDE.md, "🔎 Buscador de
/// mensajes".
///
/// No sabe de Firestore: recibe la función que lee una página, para probarlo
/// con páginas falsas (test/message_search_pager_test.dart).
library;

/// Lo que dejó una tanda de búsqueda.
class SearchBatch<T> {
  const SearchBatch({
    required this.hits,
    required this.cursor,
    required this.exhausted,
    required this.searchedUntil,
  });

  /// Las coincidencias de esta tanda, de la más nueva a la más vieja.
  final List<T> hits;

  /// El último doc leído: la siguiente tanda sigue desde ahí. null si no se
  /// leyó nada (se conserva el cursor anterior).
  final T? cursor;

  /// Ya se leyó todo el índice de esa palabra: no hay más atrás.
  final bool exhausted;

  /// Fecha del mensaje más viejo revisado (coincidiera o no). Es hasta dónde
  /// llegó la búsqueda.
  final DateTime? searchedUntil;
}

/// Lee páginas de [pageSize] desde [after] hasta juntar [minHits]
/// coincidencias, acabarse el índice o leer [maxPages] páginas. El tope es el
/// costo máximo de un toque: 4 × 50 = 200 lecturas.
///
/// Una palabra suelta casi siempre se resuelve en una página (todo lo leído
/// coincide). Una frase rara sigue leyendo hasta llenar o topar, y quien busca
/// decide si sigue más atrás.
///
/// [stillWanted] corta el recorrido si la búsqueda ya cambió, para no pagar
/// lecturas de una consulta que nadie va a ver.
Future<SearchBatch<T>> collectSearchHits<T>({
  required Future<List<T>> Function(T? after, int limit) fetchPage,
  required bool Function(T item) matches,
  required DateTime? Function(T item) timeOf,
  T? after,
  bool Function()? stillWanted,
  int pageSize = 50,
  int minHits = 20,
  int maxPages = 4,
}) async {
  final hits = <T>[];
  var cursor = after;
  DateTime? until;
  for (var page = 0; page < maxPages; page++) {
    final items = await fetchPage(cursor, pageSize);
    for (final item in items) {
      if (matches(item)) hits.add(item);
    }
    if (items.isNotEmpty) {
      cursor = items.last;
      until = timeOf(items.last) ?? until;
    }
    if (items.length < pageSize) {
      return SearchBatch(
          hits: hits, cursor: cursor, exhausted: true, searchedUntil: until);
    }
    if (hits.length >= minHits) break;
    if (stillWanted != null && !stillWanted()) break;
  }
  return SearchBatch(
      hits: hits, cursor: cursor, exhausted: false, searchedUntil: until);
}
