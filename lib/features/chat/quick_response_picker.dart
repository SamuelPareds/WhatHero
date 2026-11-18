/// El selector de respuestas rápidas ("/filtro" en el composer): qué se
/// muestra, qué está resaltado y cuándo se abre o se cierra.
///
/// Vive aparte de `MessagesView` por dos razones:
/// - **Rendimiento.** Cada tecla, flecha o hover del selector cambiaba estado
///   de `MessagesView` con `setState`, que redibujaba la conversación entera.
///   Ahora sólo se redibuja el panel (`QuickResponsePickerPanel` escucha este
///   controlador).
/// - **Falla en silencio.** Si el resaltado salta de fila cuando el catálogo
///   cambia en vivo, el Enter inserta (o, con adjunto, abre para enviar) otra
///   plantilla sin que nada lo delate. Tests en
///   `test/quick_response_picker_test.dart`.
library;

import 'dart:ui' show TextRange;

import 'package:flutter/foundation.dart';

import 'package:crm_whatsapp/core/services/quick_responses_catalog.dart';
import 'quick_response_search.dart';

/// El token "/filtro" justo antes del cursor, o null si no hay. El "/" vale si
/// está al inicio o después de un espacio o salto de línea: así "http://" o
/// "y/o" no abren el selector. Un espacio después del "/" lo corta: el filtro
/// es una palabra (las frases van por el buscador del panel).
TextRange? activeSlashToken(String text, int cursor) {
  if (cursor < 0 || cursor > text.length) return null;
  var i = cursor - 1;
  while (i >= 0) {
    final ch = text[i];
    if (ch == ' ' || ch == '\n') return null;
    if (ch == '/') {
      final prevOk = i == 0 || text[i - 1] == ' ' || text[i - 1] == '\n';
      return prevOk ? TextRange(start: i, end: cursor) : null;
    }
    i--;
  }
  return null;
}

/// Dónde queda el resaltado cuando la lista cambia SIN que el operador haya
/// tocado el filtro (llegó una edición de Ajustes o de otro dispositivo).
///
/// Sigue al mismo id, que pudo moverse de posición. Si ya no está, se queda en
/// el mismo índice, acotado al largo nuevo. 0 si no hay nada que resaltar.
int keepHighlight({
  required List<String> before,
  required int index,
  required List<String> after,
}) {
  if (after.isEmpty) return 0;
  if (index >= 0 && index < before.length) {
    final moved = after.indexOf(before[index]);
    if (moved >= 0) return moved;
  }
  return index.clamp(0, after.length - 1);
}

class QuickResponsePicker extends ChangeNotifier {
  QuickResponsePicker(this._catalog)
      : _index = QuickResponseIndex(_catalog.value) {
    _catalog.addListener(_onCatalogChanged);
  }

  final QuickResponsesCatalog _catalog;
  QuickResponseIndex _index;

  TextRange? _token;
  bool _dismissed = false;
  String _filter = '';
  bool _searching = false;
  String _query = '';
  List<QuickResponseMatch> _results = const [];
  int _highlight = 0;
  int _listVersion = 0;
  bool _disposed = false;

  /// El "/filtro" activo en el composer. Se guarda al escribir porque al tocar
  /// el panel el composer puede perder el foco y la selección.
  TextRange? get token => _token;

  /// Lo escrito después del "/".
  String get filter => _filter;

  /// El buscador del panel está abierto (admite frases con espacios).
  bool get searching => _searching;
  String get query => _query;

  List<QuickResponseMatch> get results => _results;
  int get highlight => _highlight;

  /// Sube cuando la lista es otra (filtro o búsqueda nuevos): el panel vuelve
  /// arriba. Un cambio del catálogo no la sube: el panel sigue donde estaba.
  int get listVersion => _listVersion;

  /// El panel se ve. Con el buscador abierto se ve aunque no haya resultados
  /// (dice que no los hay); con el "/" a secas, sólo si hay algo que elegir,
  /// para no estorbar a quien escribe un mensaje que empieza con "/".
  bool get visible =>
      _token != null && !_dismissed && (_searching || _results.isNotEmpty);

  /// Hay filas: las flechas, el Enter y el Tab son del selector.
  bool get hasRows => visible && _results.isNotEmpty;

  QuickResponseMatch? get highlighted => hasRows ? _results[_highlight] : null;

  /// El texto del composer cambió. Sin "/" activo no hace nada (ni avisa): así
  /// escribir un mensaje normal no redibuja nada.
  void composerChanged(String text, int cursor) {
    final token = activeSlashToken(text, cursor);
    if (token == null) {
      if (_token != null || _dismissed || _searching) release();
      return;
    }
    // Un "/" en otra posición es otra invocación: el Esc anterior no la ata.
    if (_token?.start != token.start) _dismissed = false;
    _token = token;
    _filter = text.substring(token.start + 1, token.end);
    // Volver a escribir en el composer manda sobre la búsqueda del panel.
    _searching = false;
    _query = '';
    // Revive el listener si murió por un error; con uno vivo no hace nada.
    _catalog.start();
    _recompute(resetList: true);
  }

  /// Esc o atrás: se cierra pero el "/filtro" queda escrito, y no vuelve a
  /// abrirse solo hasta que el "/" desaparezca o cambie de lugar. Si de verdad
  /// querías mandar ese texto, el Enter ya lo envía.
  void dismiss() {
    if (!visible) return;
    _dismissed = true;
    _searching = false;
    _query = '';
    _changed();
  }

  /// Esta invocación terminó: se eligió una respuesta, se envió el mensaje o
  /// se pasó a modo interno. Suelta el token: si el "/filtro" se quedó escrito
  /// (respuesta con adjunto), una edición remota del catálogo no puede
  /// reabrir el panel solo, y la siguiente tecla lo vuelve a detectar.
  void release() {
    _token = null;
    _dismissed = false;
    _filter = '';
    _searching = false;
    _query = '';
    _results = const [];
    _highlight = 0;
    _changed();
  }

  /// Abre el buscador con lo que ya se había escrito después del "/".
  void startSearch() {
    if (!visible || _searching) return;
    _searching = true;
    _query = _filter;
    _recompute(resetList: true);
  }

  void setQuery(String query) {
    if (!_searching || query == _query) return;
    _query = query;
    _recompute(resetList: true);
  }

  /// Cierra el buscador y vuelve a lo que filtra el "/".
  void stopSearch() {
    if (!_searching) return;
    _searching = false;
    _query = '';
    _recompute(resetList: true);
  }

  /// ↑/↓ con vuelta al otro extremo: en una lista corta llegar al último
  /// subiendo desde el primero es más rápido que recorrerla entera.
  void move(int delta) {
    if (!hasRows) return;
    final n = _results.length;
    _highlight = (_highlight + delta + n) % n;
    _changed();
  }

  /// El hover mueve el MISMO resaltado que las flechas: con dos highlights
  /// independientes no se sabría cuál se lleva el Enter.
  void hover(int index) {
    if (!hasRows || index == _highlight) return;
    if (index < 0 || index >= _results.length) return;
    _highlight = index;
    _changed();
  }

  void _onCatalogChanged() {
    _index = QuickResponseIndex(_catalog.value);
    // Sin token no hay panel que actualizar: se recalcula en el próximo "/".
    if (_token != null) _recompute(resetList: false);
  }

  void _recompute({required bool resetList}) {
    final next = _index.search(_searching ? _query : _filter);
    _highlight = resetList
        ? 0
        : keepHighlight(
            before: [for (final m in _results) m.id],
            index: _highlight,
            after: [for (final m in next) m.id],
          );
    _results = next;
    if (resetList) _listVersion++;
    _changed();
  }

  void _changed() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _catalog.removeListener(_onCatalogChanged);
    super.dispose();
  }
}
