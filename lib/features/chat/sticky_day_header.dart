import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:crm_whatsapp/core/theme.dart';

// La fecha que flota arriba de la conversación mientras se desliza, como en
// WhatsApp. Sin ella, para saber de qué día era un mensaje en medio de un día
// largo había que subir hasta encontrar su separador. Vive aparte de
// MessagesView para poder probarlo sin Firestore:
// test/sticky_day_header_test.dart.
//
// No es un encabezado "pegajoso" de verdad (SliverPersistentHeader dentro de
// un SliverMainAxisGroup por día): la lista es `reverse: true`, así que un
// encabezado fijado se pegaría ABAJO, y partirla en grupos cambiaría los
// índices de los que depende el salto a un mensaje (jump_to_message.dart).
// Es una píldora encima de la lista que mira qué día pasa por debajo.

/// Días de calendario entre [date] y hoy (0 = hoy, 1 = ayer).
///
/// Se cuenta en UTC: en un país con horario de verano, la medianoche del día
/// del cambio está a 23 h de la anterior, y `difference().inDays` entre dos
/// medianoches locales daba 0. Un mensaje de ayer decía "Hoy".
int calendarDaysAgo(DateTime date, {DateTime? now}) {
  final n = now ?? DateTime.now();
  return DateTime.utc(n.year, n.month, n.day)
      .difference(DateTime.utc(date.year, date.month, date.day))
      .inDays;
}

const _weekdays = ['lun', 'mar', 'mié', 'jue', 'vie', 'sáb', 'dom'];
const _months = [
  'ene', 'feb', 'mar', 'abr', 'may', 'jun',
  'jul', 'ago', 'sep', 'oct', 'nov', 'dic',
];

/// Etiqueta de un día de la conversación: 'Hoy', 'Ayer', 'sáb 7 de nov' y,
/// si es de otro año, 'mié 31 de dic de 2025'.
///
/// El día de la semana va siempre: en un negocio "me escribió el sábado" dice
/// más que "07-11-2026".
String formatDayLabel(DateTime date, {DateTime? now}) {
  final n = now ?? DateTime.now();
  final ago = calendarDaysAgo(date, now: n);
  // Un reloj atrasado puede dejar un mensaje en "mañana": sigue siendo hoy.
  if (ago <= 0) return 'Hoy';
  if (ago == 1) return 'Ayer';
  final label =
      '${_weekdays[date.weekday - 1]} ${date.day} de ${_months[date.month - 1]}';
  return date.year == n.year ? label : '$label de ${date.year}';
}

/// Lo que ocupa un ítem o un separador de día, en px desde el borde superior
/// de la lista.
typedef DaySpan = ({DateTime day, double top, double bottom});

/// Qué día muestra la fecha flotante, o null si no debe verse.
///
/// * Decide el ítem que cruza [line] (la altura de la píldora).
/// * Si un separador real asoma en `[0, clearance)`, la píldora sobra: ya se
///   ve ése. Dos fechas apiladas arriba es justo lo que hay que evitar.
/// * Si no hay ítem bajo la línea (el hueco arriba de un chat corto, el
///   spinner de "cargar más"), no hay nada que fechar.
DateTime? stickyDayAt({
  required Iterable<DaySpan> items,
  required Iterable<DaySpan> separators,
  required double line,
  required double clearance,
}) {
  for (final s in separators) {
    if (s.bottom > 0 && s.top < clearance) return null;
  }
  for (final i in items) {
    if (i.top <= line && line < i.bottom) return i.day;
  }
  return null;
}

/// Ítems y separadores de día construidos ahora mismo. Lo alimenta
/// [DayProbe]; lo lee [StickyDayHeader] mientras la lista se mueve.
class StickyDayTracker {
  final Set<_DayProbeState> _items = {};
  final Set<_DayProbeState> _separators = {};

  Set<_DayProbeState> _setFor(DayProbe w) =>
      w.isSeparator ? _separators : _items;

  Iterable<DaySpan> _spans(Set<_DayProbeState> probes, RenderBox list) sync* {
    for (final p in probes) {
      final box = p.context.findRenderObject();
      if (box is! RenderBox || !box.attached || !box.hasSize) continue;
      final top = box.localToGlobal(Offset.zero, ancestor: list).dy;
      // Un ítem en keep-alive fuera de pantalla tiene transformación nula y
      // da NaN: no está en ningún lado.
      if (!top.isFinite) continue;
      yield (day: p.widget.day, top: top, bottom: top + box.size.height);
    }
  }
}

/// Registra en [tracker] un ítem de la conversación (o, con [isSeparator], el
/// chip de un separador de día) y el día al que pertenece. Se da de baja en
/// `deactivate`, como IndexProbe.
class DayProbe extends StatefulWidget {
  final DateTime day;
  final StickyDayTracker tracker;
  final bool isSeparator;
  final Widget child;

  const DayProbe({
    required this.day,
    required this.tracker,
    required this.child,
    this.isSeparator = false,
    super.key,
  });

  @override
  State<DayProbe> createState() => _DayProbeState();
}

class _DayProbeState extends State<DayProbe> {
  @override
  void initState() {
    super.initState();
    widget.tracker._setFor(widget).add(this);
  }

  @override
  void didUpdateWidget(DayProbe old) {
    super.didUpdateWidget(old);
    if (old.tracker != widget.tracker || old.isSeparator != widget.isSeparator) {
      old.tracker._setFor(old).remove(this);
      widget.tracker._setFor(widget).add(this);
    }
  }

  @override
  void activate() {
    super.activate();
    widget.tracker._setFor(widget).add(this);
  }

  @override
  void deactivate() {
    widget.tracker._setFor(widget).remove(this);
    super.deactivate();
  }

  @override
  Widget build(BuildContext context) => widget.child;
}

/// El chip con la fecha. Es el mismo para el separador de la lista y para la
/// fecha flotante: cuando uno reemplaza al otro arriba, no cambia de forma.
class DayChip extends StatelessWidget {
  final String label;
  // La flotante va encima de las burbujas: más opaca y con sombra.
  final bool floating;

  const DayChip({required this.label, this.floating = false, super.key});

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
      decoration: BoxDecoration(
        color: darkBg.withValues(alpha: floating ? 0.94 : 0.85),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: primaryAqua.withValues(alpha: 0.15)),
        boxShadow: floating
            ? [
                BoxShadow(
                  color: Colors.black.withValues(alpha: 0.3),
                  blurRadius: 6,
                  offset: const Offset(0, 2),
                ),
              ]
            : null,
      ),
      child: Text(
        label,
        style: const TextStyle(
          color: lightText,
          fontSize: 12,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}

/// Separador de día dentro de la lista: va arriba del primer mensaje de cada
/// día.
class DaySeparator extends StatelessWidget {
  final DateTime day;
  final StickyDayTracker tracker;

  const DaySeparator({required this.day, required this.tracker, super.key});

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 12),
      child: Center(
        child: DayProbe(
          day: day,
          tracker: tracker,
          isSeparator: true,
          child: DayChip(label: formatDayLabel(day)),
        ),
      ),
    );
  }
}

/// Pone la fecha flotante encima de [child], la lista de la conversación.
///
/// Aparece al deslizar y se va [linger] después del último movimiento, como
/// en WhatsApp: quieta taparía siempre la parte de arriba de la burbuja
/// superior. También aparece en los saltos (cita, buscador), y así dice de qué
/// día es el mensaje al que llegaste.
class StickyDayHeader extends StatefulWidget {
  final StickyDayTracker tracker;
  final Widget child;
  final Duration linger;

  const StickyDayHeader({
    required this.tracker,
    required this.child,
    this.linger = const Duration(milliseconds: 1800),
    super.key,
  });

  /// Lo que se desvanece. Para los tests.
  @visibleForTesting
  static const pillKey = ValueKey('sticky-day-pill');

  @override
  State<StickyDayHeader> createState() => _StickyDayHeaderState();
}

class _StickyDayHeaderState extends State<StickyDayHeader> {
  static const double _top = 8;
  // Alto de la píldora mientras todavía no se midió.
  static const double _fallbackHeight = 26;

  final GlobalKey _chipKey = GlobalKey();
  bool _active = false;
  DateTime? _day;
  // El último día mostrado: al desvanecerse, la píldora conserva su texto en
  // vez de encogerse vacía.
  DateTime? _shownDay;
  Timer? _hideTimer;
  bool _measureScheduled = false;

  @override
  void dispose() {
    _hideTimer?.cancel();
    super.dispose();
  }

  bool _onScroll(ScrollNotification n) {
    // Sólo la conversación: no un scroll horizontal dentro de una burbuja.
    if (n.depth != 0 || n.metrics.axis != Axis.vertical) return false;
    // UserScrollNotification avisa cambios de dirección, también el "idle"
    // del final: no es movimiento.
    if (n is UserScrollNotification) return false;
    // Se reinicia con cada movimiento, sin depender de que llegue el
    // ScrollEnd: si la lista se reemplaza a medio scroll, puede no llegar.
    _hideTimer?.cancel();
    _hideTimer = Timer(widget.linger, _hide);
    _scheduleMeasure();
    return false;
  }

  void _hide() {
    if (mounted && _active) setState(() => _active = false);
  }

  // Se mide después del frame: la notificación llega antes de que la lista se
  // acomode en su nueva posición. Y nada de setState durante la notificación,
  // que puede llegar en medio de un layout.
  void _scheduleMeasure() {
    if (_measureScheduled) return;
    _measureScheduled = true;
    SchedulerBinding.instance.addPostFrameCallback((_) {
      _measureScheduled = false;
      if (!mounted || !(_hideTimer?.isActive ?? false)) return;
      final day = _measure();
      if (day == _day && _active) return;
      setState(() {
        _active = true;
        _day = day;
        if (day != null) _shownDay = day;
      });
    });
    SchedulerBinding.instance.ensureVisualUpdate();
  }

  DateTime? _measure() {
    final list = context.findRenderObject();
    if (list is! RenderBox || !list.hasSize) return null;
    final chip = _chipKey.currentContext?.findRenderObject();
    final height =
        chip is RenderBox && chip.hasSize ? chip.size.height : _fallbackHeight;
    final t = widget.tracker;
    return stickyDayAt(
      items: t._spans(t._items, list),
      separators: t._spans(t._separators, list),
      line: _top + height / 2,
      clearance: _top + height + 6,
    );
  }

  @override
  Widget build(BuildContext context) {
    final shown = _shownDay;
    return NotificationListener<ScrollNotification>(
      onNotification: _onScroll,
      child: Stack(
        children: [
          widget.child,
          Positioned(
            top: _top,
            left: 0,
            right: 0,
            // Los toques pasan a la burbuja de abajo, y el lector de pantalla
            // ya lee el separador de la lista: ésta es una copia.
            child: IgnorePointer(
              child: ExcludeSemantics(
                child: Center(
                  child: AnimatedOpacity(
                    key: StickyDayHeader.pillKey,
                    opacity: _active && _day != null ? 1 : 0,
                    duration: const Duration(milliseconds: 160),
                    child: DayChip(
                      key: _chipKey,
                      label: shown == null ? '' : formatDayLabel(shown),
                      floating: true,
                    ),
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
