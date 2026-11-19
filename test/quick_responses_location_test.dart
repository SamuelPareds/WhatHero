import 'package:crm_whatsapp/core/utils/quick_responses_location.dart';
import 'package:crm_whatsapp/features/settings/share_quick_responses_sheet.dart';
import 'package:flutter_test/flutter_test.dart';

// Las carpetas tienen que coincidir con las que arma el backend
// (quickResponseCatalogs.ts: sessionQuickResponsesPrefix y
// catalogStoragePrefix), que copia los adjuntos al compartir y al dejar de
// compartir.
void main() {
  group('dónde viven las respuestas de una línea', () {
    test('sin compartir: su colección y su carpeta de siempre', () {
      final at = QuickResponsesLocation.forSession(accountId: 'acc', sessionId: '52155', root: 'accounts');
      expect(at.collectionPath, 'accounts/acc/whatsapp_sessions/52155/quick_responses');
      expect(at.storageFolder, 'accounts/acc/whatsapp_sessions/52155/quick_responses');
      expect(at.inCatalog, isFalse);
    });

    test('compartiendo: el catálogo, con sus adjuntos fuera de la carpeta de la sesión', () {
      final at = QuickResponsesLocation.forSession(
        accountId: 'acc',
        sessionId: '52155',
        catalogId: 'cat1',
        root: 'accounts_dev',
      );
      expect(at.collectionPath, 'accounts_dev/acc/quick_response_catalogs/cat1/items');
      expect(at.storageFolder, 'accounts_dev/acc/quick_response_catalogs/cat1');
      // Eliminar una línea borra su carpeta entera: la foto compartida no puede vivir ahí.
      expect(at.storageFolder.contains('/whatsapp_sessions/'), isFalse);
      expect(at.catalogId, 'cat1');
    });

    test('dos líneas del mismo catálogo leen lo mismo; un id vacío es "sin catálogo"', () {
      final a = QuickResponsesLocation.forSession(accountId: 'acc', sessionId: 'A', catalogId: 'cat1', root: 'accounts');
      final b = QuickResponsesLocation.forSession(accountId: 'acc', sessionId: 'B', catalogId: 'cat1', root: 'accounts');
      expect(a, b);
      final empty = QuickResponsesLocation.forSession(accountId: 'acc', sessionId: 'A', catalogId: '', root: 'accounts');
      expect(empty.inCatalog, isFalse);
    });

    test('el puntero sale del doc de sesión, y sólo si es un id', () {
      expect(quickResponsesCatalogOf({'quick_responses_catalog': 'cat1'}), 'cat1');
      expect(quickResponsesCatalogOf({'quick_responses_catalog': ''}), isNull);
      expect(quickResponsesCatalogOf({'quick_responses_catalog': 3}), isNull);
      expect(quickResponsesCatalogOf(null), isNull);
    });
  });

  group('con quién comparte', () {
    final at = QuickResponsesLocation.forSession(accountId: 'acc', sessionId: 'A', catalogId: 'cat1', root: 'accounts');
    const lines = [
      QuickResponsesLine(id: 'A', name: 'Matriz', catalogId: 'cat1'),
      QuickResponsesLine(id: 'B', name: 'Sucursal 2', catalogId: 'cat1'),
      QuickResponsesLine(id: 'C', name: 'Otra', catalogId: 'cat2'),
      QuickResponsesLine(id: 'D', name: 'Sola'),
    ];

    test('las otras líneas del mismo catálogo, sin la propia', () {
      expect(sharedLines(at, 'A', lines).map((l) => l.id), ['B']);
    });

    test('sin catálogo no comparte con nadie, aunque otra línea tampoco tenga', () {
      final own = QuickResponsesLocation.forSession(accountId: 'acc', sessionId: 'D', root: 'accounts');
      expect(sharedLines(own, 'D', lines), isEmpty);
    });

    test('el rótulo nombra las que se ven y cuenta las que no', () {
      expect(sharedWithLabel(['Sucursal 2']), '«Sucursal 2»');
      expect(sharedWithLabel(['A', 'B']), '«A» y «B»');
      expect(sharedWithLabel(['A', 'B', 'C']), '«A», «B» y «C»');
      expect(sharedWithLabel(['A'], hidden: 1), '«A» y 1 línea más');
      expect(sharedWithLabel([], hidden: 2), '2 líneas más');
      expect(sharedWithLabel([]), '');
    });
  });

  group('el resumen antes de compartir', () {
    test('dice qué trae cada línea, qué no se duplica y cuántas quedan', () {
      final plan = SharePlan.fromJson({
        'joining': ['B'],
        'perSession': [
          {'sessionId': 'B', 'total': 12, 'duplicates': 3, 'sameTitle': 1},
        ],
        'finalTotal': 39,
        'outdatedDevices': 2,
      });
      final lines = sharePlanSummary(plan, (id) => id == 'B' ? 'Sucursal 2' : id, 2);
      expect(lines, [
        '«Sucursal 2»: 12 respuestas · 3 repetidas no se duplican · 1 tiene el mismo título que otra (quedan las dos).',
        'Quedan 39 respuestas, las mismas en las 2 líneas.',
      ]);
      expect(plan.outdatedDevices, 2);
    });

    test('una línea vacía también se puede sumar: trae 0', () {
      final plan = SharePlan.fromJson({
        'perSession': [
          {'sessionId': 'A', 'total': 30, 'duplicates': 0, 'sameTitle': 0},
          {'sessionId': 'B', 'total': 0, 'duplicates': 0, 'sameTitle': 0},
        ],
        'finalTotal': 30,
      });
      final lines = sharePlanSummary(plan, (id) => id, 2);
      expect(lines.first, '«A»: 30 respuestas.');
      expect(lines[1], '«B»: 0 respuestas.');
      expect(plan.outdatedDevices, 0);
    });
  });
}
