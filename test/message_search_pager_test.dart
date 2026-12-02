import 'package:crm_whatsapp/features/chat/message_search_pager.dart';
import 'package:flutter_test/flutter_test.dart';

// Un "índice" falso, de lo más nuevo a lo más viejo: el mensaje i es de hace
// i horas. `phraseEvery` marca cuáles contienen la frase buscada.
typedef _Entry = ({int i, bool hasPhrase});

class _FakeIndex {
  _FakeIndex(int count, {int phraseEvery = 1})
      : entries = [
          for (var i = 0; i < count; i++)
            (i: i, hasPhrase: i % phraseEvery == 0),
        ];

  final List<_Entry> entries;
  int reads = 0;
  int pages = 0;

  Future<List<_Entry>> fetch(_Entry? after, int limit) async {
    pages++;
    final from = after == null ? 0 : after.i + 1;
    final page = entries.skip(from).take(limit).toList();
    reads += page.length;
    return page;
  }

  Future<SearchBatch<_Entry>> collect(_Entry? after,
          {bool Function()? stillWanted}) =>
      collectSearchHits<_Entry>(
        fetchPage: fetch,
        matches: (e) => e.hasPhrase,
        timeOf: (e) => DateTime(2026, 12, 1).subtract(Duration(hours: e.i)),
        after: after,
        stillWanted: stillWanted,
      );
}

void main() {
  test('una palabra común se resuelve en una página', () async {
    final index = _FakeIndex(7354);
    final batch = await index.collect(null);
    expect(index.pages, 1);
    expect(batch.hits.length, 50);
    expect(batch.exhausted, isFalse);
    expect(batch.cursor!.i, 49);
    expect(batch.searchedUntil, DateTime(2026, 12, 1).subtract(const Duration(hours: 49)));
  });

  test('una frase rara lee hasta 4 páginas y deja seguir más atrás', () async {
    final index = _FakeIndex(5000, phraseEvery: 100);
    final batch = await index.collect(null);
    expect(index.pages, 4);
    expect(index.reads, 200);
    expect(batch.hits.map((e) => e.i), [0, 100]);
    expect(batch.exhausted, isFalse);
    expect(batch.cursor!.i, 199);
  });

  test('al acabarse el índice queda agotada', () async {
    final index = _FakeIndex(16);
    final batch = await index.collect(null);
    expect(batch.hits.length, 16);
    expect(batch.exhausted, isTrue);
  });

  test('un índice que termina justo en el borde de la página se agota con la siguiente', () async {
    final index = _FakeIndex(50);
    final first = await index.collect(null);
    expect(first.exhausted, isFalse);
    final second = await index.collect(first.cursor);
    expect(second.hits, isEmpty);
    expect(second.exhausted, isTrue);
    // Sin nada leído, el cursor sigue donde estaba.
    expect(second.cursor!.i, 49);
  });

  test('la siguiente tanda sigue desde el cursor sin repetir', () async {
    final index = _FakeIndex(130);
    final first = await index.collect(null);
    final second = await index.collect(first.cursor);
    final third = await index.collect(second.cursor);
    final all = [...first.hits, ...second.hits, ...third.hits].map((e) => e.i);
    expect(all, List.generate(130, (i) => i));
    expect(third.exhausted, isTrue);
  });

  test('si la búsqueda cambió, deja de leer', () async {
    final index = _FakeIndex(5000, phraseEvery: 1000);
    await index.collect(null, stillWanted: () => false);
    expect(index.pages, 1);
  });
}
