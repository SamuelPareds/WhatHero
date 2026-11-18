/// Las reglas del selector de respuestas rápidas ("/filtro" en el composer).
///
/// Viven aparte porque fallan en silencio: si el resaltado salta de fila
/// cuando el catálogo cambia en vivo, el Enter inserta (o, con adjunto, abre
/// para enviar) otra plantilla sin que nada lo delate. Tests en
/// `test/quick_response_picker_test.dart`.
library;

/// Las respuestas cuyo título contiene [filter], sin distinguir mayúsculas.
/// Filtro vacío = todas, en el orden del catálogo.
List<Map<String, dynamic>> filterQuickResponses(
  List<Map<String, dynamic>> all,
  String filter,
) {
  final needle = filter.toLowerCase();
  return [
    for (final qr in all)
      if ((qr['title'] as String? ?? '').toLowerCase().contains(needle)) qr,
  ];
}

/// Dónde queda el resaltado cuando la lista cambia SIN que el operador haya
/// tocado el filtro (llegó una edición de Ajustes o de otro dispositivo).
///
/// Sigue al mismo `id`, que pudo moverse de posición. Si esa respuesta ya no
/// está, se queda en el mismo índice, acotado al largo nuevo. 0 si no hay
/// nada que resaltar.
int keepHighlight({
  required List<Map<String, dynamic>> before,
  required int index,
  required List<Map<String, dynamic>> after,
}) {
  if (after.isEmpty) return 0;
  if (index >= 0 && index < before.length) {
    final id = before[index]['id'];
    if (id != null) {
      final moved = after.indexWhere((qr) => qr['id'] == id);
      if (moved >= 0) return moved;
    }
  }
  return index.clamp(0, after.length - 1);
}
