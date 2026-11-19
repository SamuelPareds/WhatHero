import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

import '../config.dart';

/// Dónde viven las respuestas rápidas de una línea. **Es el único lugar que
/// arma esas rutas**: el selector "/", el editor y sus adjuntos salen de aquí.
///
/// - Sin compartir: `whatsapp_sessions/{sid}/quick_responses`, como siempre.
/// - Compartiendo: `quick_response_catalogs/{cid}/items`, el catálogo que usan
///   todas las líneas del grupo. Su colección propia queda vacía y las reglas
///   no dejan escribir ahí: una ruta armada a mano en otro lado escribiría
///   donde nadie mira (o recibiría un PERMISSION_DENIED).
///
/// Los adjuntos de un catálogo van fuera de la carpeta de la sesión a
/// propósito: eliminar una línea borra su carpeta entera, y la foto compartida
/// se rompería en las demás. Las mismas carpetas arma el backend
/// (`quickResponseCatalogs.ts`). Ver CLAUDE.md, "🔗 Respuestas rápidas
/// compartidas".
@immutable
class QuickResponsesLocation {
  const QuickResponsesLocation._(this.collectionPath, this.storageFolder, this.catalogId);

  factory QuickResponsesLocation.forSession({
    required String accountId,
    required String sessionId,
    String? catalogId,
    String? root,
  }) {
    final base = '${root ?? accountsCollection}/$accountId';
    if (catalogId != null && catalogId.isNotEmpty) {
      final catalog = '$base/quick_response_catalogs/$catalogId';
      return QuickResponsesLocation._('$catalog/items', catalog, catalogId);
    }
    final own = '$base/whatsapp_sessions/$sessionId/quick_responses';
    return QuickResponsesLocation._(own, own, null);
  }

  /// La colección de respuestas (para `FirebaseFirestore.collection`).
  final String collectionPath;

  /// La carpeta de Storage de sus adjuntos, sin barra final.
  final String storageFolder;

  /// El catálogo compartido, o null si la línea usa la suya.
  final String? catalogId;

  bool get inCatalog => catalogId != null;

  CollectionReference<Map<String, dynamic>> get collection =>
      FirebaseFirestore.instance.collection(collectionPath);

  /// El doc del catálogo (qué líneas lo usan), o null sin catálogo.
  DocumentReference<Map<String, dynamic>>? get catalogDoc =>
      inCatalog ? FirebaseFirestore.instance.doc(storageFolder) : null;

  @override
  bool operator ==(Object other) =>
      other is QuickResponsesLocation && other.collectionPath == collectionPath;

  @override
  int get hashCode => collectionPath.hashCode;

  @override
  String toString() => 'QuickResponsesLocation($collectionPath)';
}

/// `quick_responses_catalog` del doc de sesión. Lo escribe sólo el backend.
String? quickResponsesCatalogOf(Map<String, dynamic>? sessionData) {
  final id = sessionData?['quick_responses_catalog'];
  return id is String && id.isNotEmpty ? id : null;
}

/// Una línea que el usuario ve, con el catálogo que usa. Es lo mínimo que el
/// editor necesita para decir con quién comparte.
@immutable
class QuickResponsesLine {
  const QuickResponsesLine({required this.id, required this.name, this.catalogId});

  final String id;
  final String name;
  final String? catalogId;

  @override
  bool operator ==(Object other) =>
      other is QuickResponsesLine && other.id == id && other.name == name && other.catalogId == catalogId;

  @override
  int get hashCode => Object.hash(id, name, catalogId);
}

/// Las otras líneas visibles que usan el mismo catálogo que [sessionId].
List<QuickResponsesLine> sharedLines(
  QuickResponsesLocation location,
  String sessionId,
  List<QuickResponsesLine> lines,
) {
  final catalogId = location.catalogId;
  if (catalogId == null) return const [];
  return [
    for (final l in lines)
      if (l.id != sessionId && l.catalogId == catalogId) l,
  ];
}

/// «A» · «A» y «B» · «A», «B» y «C». [hidden] son líneas del grupo que este
/// usuario no ve (un miembro restringido): se cuentan sin nombrarlas.
String sharedWithLabel(List<String> names, {int hidden = 0}) {
  final parts = [for (final n in names) '«$n»'];
  if (hidden > 0) parts.add(hidden == 1 ? '1 línea más' : '$hidden líneas más');
  if (parts.isEmpty) return '';
  if (parts.length == 1) return parts.single;
  return '${parts.sublist(0, parts.length - 1).join(', ')} y ${parts.last}';
}
