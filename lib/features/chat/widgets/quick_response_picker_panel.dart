import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'package:crm_whatsapp/core.dart';
import 'package:crm_whatsapp/core/utils/quick_response_attachment.dart';
import '../quick_response_picker.dart';
import '../quick_response_search.dart';

/// El panel del selector de respuestas rápidas ("/" en el composer).
///
/// Flota ENCIMA de la conversación, pegado al composer, como en WhatsApp: el
/// historial se queda quieto atrás en vez de encogerse. Crece con lo que haya
/// que mostrar hasta [maxHeight] (la mitad de la pantalla; lo calcula
/// `MessagesView` con el alto disponible).
///
/// Arriba: "Respuestas rápidas", el buscador (título, texto y archivo, sin
/// mayúsculas ni acentos, también frases) y "Editar". El estado vive en
/// [QuickResponsePicker]; este widget sólo lo pinta y le pasa los gestos.
class QuickResponsePickerPanel extends StatefulWidget {
  const QuickResponsePickerPanel({
    required this.picker,
    required this.maxHeight,
    required this.onSelect,
    required this.onEdit,
    required this.onSearchClosed,
    super.key,
  });

  final QuickResponsePicker picker;
  final double maxHeight;

  /// Se eligió una respuesta (toque, o Enter en el buscador).
  final ValueChanged<Map<String, dynamic>> onSelect;

  /// "Editar": abre la lista de respuestas para crear o corregir.
  final VoidCallback onEdit;

  /// Se cerró el buscador (✕ o Esc): el foco vuelve al composer.
  final VoidCallback onSearchClosed;

  static const double headerHeight = 44;
  // Filas de alto fijo: "traer a la vista" es aritmética pura, sin esperar al
  // layout ni sembrar una GlobalKey por fila.
  static const double rowHeight = 52;

  @override
  State<QuickResponsePickerPanel> createState() => _QuickResponsePickerPanelState();
}

class _QuickResponsePickerPanelState extends State<QuickResponsePickerPanel> {
  final ScrollController _scroll = ScrollController();
  final TextEditingController _search = TextEditingController();
  final FocusNode _searchFocus = FocusNode(debugLabel: 'quick-response-search');
  late int _seenListVersion;
  late int _seenHighlight;

  QuickResponsePicker get _picker => widget.picker;

  @override
  void initState() {
    super.initState();
    _seenListVersion = _picker.listVersion;
    _seenHighlight = _picker.highlight;
    _picker.addListener(_onPicker);
  }

  @override
  void didUpdateWidget(QuickResponsePickerPanel old) {
    super.didUpdateWidget(old);
    if (old.picker != widget.picker) {
      old.picker.removeListener(_onPicker);
      widget.picker.addListener(_onPicker);
    }
  }

  @override
  void dispose() {
    _picker.removeListener(_onPicker);
    _scroll.dispose();
    _search.dispose();
    _searchFocus.dispose();
    super.dispose();
  }

  // Efectos del cambio de estado; lo que se pinta lo resuelve el
  // ListenableBuilder del build.
  void _onPicker() {
    // El buscador se cerró desde afuera (se volvió a escribir en el composer,
    // se eligió una respuesta): la próxima vez abre limpio.
    if (!_picker.searching && _search.text.isNotEmpty) _search.clear();

    if (_picker.listVersion != _seenListVersion) {
      _seenListVersion = _picker.listVersion;
      _seenHighlight = _picker.highlight;
      _afterFrame(() {
        if (_scroll.hasClients) _scroll.jumpTo(0);
      });
    } else if (_picker.highlight != _seenHighlight) {
      _seenHighlight = _picker.highlight;
      _afterFrame(_ensureHighlightVisible);
    }
  }

  void _afterFrame(VoidCallback action) {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) action();
    });
  }

  void _ensureHighlightVisible() {
    if (!_scroll.hasClients) return;
    const row = QuickResponsePickerPanel.rowHeight;
    final top = _picker.highlight * row;
    final bottom = top + row;
    final offset = _scroll.offset;
    final viewport = _scroll.position.viewportDimension;
    double? target;
    if (top < offset) {
      target = top;
    } else if (bottom > offset + viewport) {
      target = bottom - viewport;
    }
    if (target == null) return;
    // jumpTo, no animateTo: mantener pulsada la flecha dispara repeticiones a
    // ~30/s y las animaciones encoladas se sentirían como un arrastre pastoso.
    _scroll.jumpTo(target.clamp(0.0, _scroll.position.maxScrollExtent));
  }

  void _openSearch() {
    _picker.startSearch();
    if (!_picker.searching) return;
    _search.text = _picker.query;
    _search.selection = TextSelection.collapsed(offset: _search.text.length);
    // El campo existe recién en el próximo frame.
    _afterFrame(() {
      if (_picker.searching) _searchFocus.requestFocus();
    });
  }

  void _closeSearch() {
    _picker.stopSearch();
    widget.onSearchClosed();
  }

  KeyEventResult _onSearchKey(FocusNode node, KeyEvent event) {
    final key = event.logicalKey;
    final isPress = event is KeyDownEvent;
    final isPressOrRepeat = isPress || event is KeyRepeatEvent;
    if (isPressOrRepeat && key == LogicalKeyboardKey.arrowDown) {
      _picker.move(1);
      return KeyEventResult.handled;
    }
    if (isPressOrRepeat && key == LogicalKeyboardKey.arrowUp) {
      _picker.move(-1);
      return KeyEventResult.handled;
    }
    if (isPress && key == LogicalKeyboardKey.escape) {
      _closeSearch();
      return KeyEventResult.handled;
    }
    if (isPress && key == LogicalKeyboardKey.enter) {
      final match = _picker.highlighted;
      if (match != null) widget.onSelect(match.response);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _picker,
      builder: (context, _) {
        if (!_picker.visible) return const SizedBox.shrink();
        // En un alto mínimo (celular horizontal con teclado) el encabezado no
        // cabe: se ve la lista sola, que es lo que se elige.
        final showHeader = widget.maxHeight >=
            QuickResponsePickerPanel.headerHeight + QuickResponsePickerPanel.rowHeight;
        return GestureDetector(
          // La conversación cierra el teclado con un toque en cualquier parte
          // vacía; un toque en el panel (el encabezado, el borde) no debe.
          behavior: HitTestBehavior.opaque,
          onTap: () {},
          child: Container(
            constraints: BoxConstraints(maxHeight: widget.maxHeight),
            decoration: BoxDecoration(
              color: surfaceDark,
              borderRadius: const BorderRadius.vertical(top: Radius.circular(14)),
              border: Border(top: BorderSide(color: primaryAqua.withValues(alpha: 0.25))),
              boxShadow: [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.35),
                  blurRadius: 16,
                  offset: const Offset(0, -4),
                ),
              ],
            ),
            clipBehavior: Clip.antiAlias,
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                if (showHeader) ...[
                  _header(),
                  Divider(height: 1, color: primaryAqua.withValues(alpha: 0.12)),
                ],
                Flexible(
                  child: _picker.results.isEmpty ? _empty() : _list(),
                ),
              ],
            ),
          ),
        );
      },
    );
  }

  Widget _header() {
    return SizedBox(
      height: QuickResponsePickerPanel.headerHeight,
      child: Padding(
        padding: const EdgeInsets.only(left: 14, right: 4),
        child: Row(
          children: [
            if (_picker.searching)
              Expanded(child: _searchField())
            else ...[
              Expanded(
                child: Text(
                  'Respuestas rápidas',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: TextStyle(
                    color: lightText.withValues(alpha: 0.75),
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                tooltip: 'Buscar en título y contenido',
                icon: const Icon(Icons.search, size: 20),
                color: lightText,
                visualDensity: VisualDensity.compact,
                onPressed: _openSearch,
              ),
            ],
            TextButton(
              onPressed: widget.onEdit,
              style: TextButton.styleFrom(
                foregroundColor: primaryAqua,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                minimumSize: const Size(0, 36),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text(
                'Editar',
                style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _searchField() {
    return Focus(
      onKeyEvent: _onSearchKey,
      child: TextField(
        controller: _search,
        focusNode: _searchFocus,
        onChanged: _picker.setQuery,
        textInputAction: TextInputAction.search,
        style: const TextStyle(color: white, fontSize: 14),
        cursorColor: primaryAqua,
        decoration: InputDecoration(
          isDense: true,
          hintText: 'Buscar en título y contenido',
          hintStyle: TextStyle(color: lightText.withValues(alpha: 0.5), fontSize: 14),
          prefixIcon: Icon(Icons.search, size: 18, color: lightText.withValues(alpha: 0.7)),
          prefixIconConstraints: const BoxConstraints(minWidth: 28, minHeight: 32),
          suffixIcon: IconButton(
            tooltip: 'Cerrar búsqueda',
            icon: const Icon(Icons.close, size: 18),
            color: lightText,
            visualDensity: VisualDensity.compact,
            onPressed: _closeSearch,
          ),
          suffixIconConstraints: const BoxConstraints(minWidth: 36, minHeight: 32),
          border: InputBorder.none,
          contentPadding: const EdgeInsets.symmetric(vertical: 10),
        ),
      ),
    );
  }

  Widget _empty() {
    final query = _picker.query.trim();
    return SizedBox(
      height: QuickResponsePickerPanel.rowHeight,
      child: Center(
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 16),
          child: Text(
            query.isEmpty
                ? 'Todavía no hay respuestas rápidas'
                : 'Ninguna respuesta tiene «$query»',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: TextStyle(color: lightText.withValues(alpha: 0.6), fontSize: 13),
          ),
        ),
      ),
    );
  }

  Widget _list() {
    final results = _picker.results;
    return ListView.builder(
      controller: _scroll,
      padding: EdgeInsets.zero,
      shrinkWrap: true,
      itemExtent: QuickResponsePickerPanel.rowHeight,
      itemCount: results.length,
      itemBuilder: (_, idx) => _row(results[idx], idx, idx == results.length - 1),
    );
  }

  Widget _row(QuickResponseMatch match, int idx, bool isLast) {
    final qr = match.response;
    final selected = idx == _picker.highlight;
    final title = qr['title'] as String? ?? '';
    final text = qr['text'] as String? ?? '';
    final attach = attachmentFromDoc(qr);

    // Encontrada por su contenido: la vista previa empieza cerca de lo que
    // coincidió, si no el operador no entiende por qué apareció.
    final preview = match.text != null
        ? previewSnippet(text, match.text)
        : match.file != null
            ? (text: attach.name, highlight: match.file)
            : previewSnippet(text, null);

    const hlStyle = TextStyle(color: white, backgroundColor: Color(0x4006B6D4));
    return MouseRegion(
      onEnter: (_) {
        // El hover no desplaza la lista: sólo lo hacen las flechas.
        _seenHighlight = idx;
        _picker.hover(idx);
      },
      child: InkWell(
        // Sin foco propio: el toque no debe quitárselo al composer.
        canRequestFocus: false,
        onTap: () => widget.onSelect(qr),
        child: Container(
          padding: const EdgeInsets.fromLTRB(12, 6, 12, 6),
          decoration: BoxDecoration(
            color: selected ? primaryAqua.withValues(alpha: 0.12) : null,
            border: Border(
              left: BorderSide(color: selected ? primaryAqua : Colors.transparent, width: 2),
              bottom: BorderSide(
                color: isLast ? Colors.transparent : primaryAqua.withValues(alpha: 0.08),
              ),
            ),
          ),
          child: Row(
            children: [
              Expanded(
                child: Column(
                  mainAxisAlignment: MainAxisAlignment.center,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text.rich(
                      _highlighted(
                        title,
                        match.title,
                        const TextStyle(
                          color: primaryAqua,
                          fontWeight: FontWeight.w600,
                          fontSize: 13.5,
                        ),
                        hlStyle,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (preview.text.trim().isNotEmpty)
                      Padding(
                        padding: const EdgeInsets.only(top: 3),
                        child: Text.rich(
                          _highlighted(
                            preview.text,
                            preview.highlight,
                            TextStyle(color: lightText.withValues(alpha: 0.6), fontSize: 12),
                            hlStyle,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                ),
              ),
              if (attach.kind != QrAttachKind.none) ...[
                const SizedBox(width: 6),
                Icon(
                  switch (attach.kind) {
                    QrAttachKind.image => Icons.image,
                    QrAttachKind.video => Icons.videocam,
                    QrAttachKind.document || QrAttachKind.none => Icons.description,
                  },
                  size: 16,
                  color: primaryAqua.withValues(alpha: 0.6),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  TextSpan _highlighted(String s, MatchRange? r, TextStyle base, TextStyle hl) {
    if (r == null || r.start < 0 || r.end > s.length || r.start >= r.end) {
      return TextSpan(text: s, style: base);
    }
    return TextSpan(
      style: base,
      children: [
        TextSpan(text: s.substring(0, r.start)),
        TextSpan(text: s.substring(r.start, r.end), style: hl),
        TextSpan(text: s.substring(r.end)),
      ],
    );
  }
}
