import 'dart:async';

import 'package:flutter/foundation.dart';

import '../utils/quick_responses_location.dart';

/// Las respuestas rápidas de una sesión, siempre en memoria y en vivo.
///
/// Escucha donde diga su [location]: la colección propia de la línea o el
/// catálogo que comparte con otras. Si eso cambia (el owner compartió o dejó
/// de compartir), `ChatsScreen` llama a [retarget] y el "/" pasa a mostrar lo
/// nuevo sin reabrir la sesión. Ver CLAUDE.md, "🔗 Respuestas rápidas
/// compartidas".
///
/// El selector "/" del composer leía el catálogo con un `.get()` en cada
/// apertura, y ese `.get()` espera al servidor aunque el caché ya tenga los
/// docs: con mala red, el operador esperaba un viaje de ida y vuelta por cada
/// "/". Ahora hay un listener por sesión (su dueño es `ChatsScreen`, una por
/// sesión) que arranca al abrirla, y el selector sólo filtra lo que ya está
/// aquí. En móvil el primer snapshot sale del caché persistente, así que
/// funciona hasta sin red. Ver CLAUDE.md, "⚡ Respuestas rápidas".
///
/// **Sin `holdCacheUntilServer`, a propósito.** La lista de chats lo necesita
/// porque su caché es un subconjunto que dejó otro listener. Aquí la única
/// consulta sobre `quick_responses` (y sobre los items de un catálogo) es la
/// colección entera (este listener y el `.get()` del editor), así que el caché
/// es la lista completa, quizá un poco vieja, y el snapshot del servidor la
/// corrige segundos después. Si algún día se agrega una consulta FILTRADA
/// sobre cualquiera de las dos, esto deja de ser cierto: el selector podría
/// abrir con sólo una parte.
class QuickResponsesCatalog extends ValueNotifier<List<Map<String, dynamic>>> {
  /// [listenAt] abre el stream del catálogo en una ubicación. Inyectable para
  /// los tests.
  QuickResponsesCatalog(this._location, this._listenAt) : super(const []);

  factory QuickResponsesCatalog.at(QuickResponsesLocation location) {
    return QuickResponsesCatalog(location, (loc) {
      // Sin includeMetadataChanges: sólo importa el contenido, no que el
      // servidor confirme lo que ya teníamos.
      final query = loc.collection.orderBy('order', descending: false);
      return query.snapshots().map((snap) => [
            // La forma que ya consumen el selector y attachmentFromDoc. Se arma
            // una vez por snapshot, no por tecla.
            for (final doc in snap.docs) {...doc.data(), 'id': doc.id},
          ]);
    });
  }

  final Stream<List<Map<String, dynamic>>> Function(QuickResponsesLocation) _listenAt;
  QuickResponsesLocation _location;
  StreamSubscription<List<Map<String, dynamic>>>? _sub;
  bool _disposed = false;
  bool _loaded = false;
  // Alguien pidió escuchar: un retarget vuelve a escuchar solo.
  bool _wanted = false;

  /// Dónde se leen y se escriben hoy las respuestas de esta línea.
  QuickResponsesLocation get location => _location;

  /// Las líneas que el usuario ve, en vivo (las pone `ChatsScreen` desde el
  /// dispatcher). El editor las usa para decir con quién se comparte, y el
  /// owner para elegir con quién compartir.
  final ValueNotifier<List<QuickResponsesLine>> lines = ValueNotifier(const []);

  /// Ya llegó al menos una versión del catálogo. Distingue "no hay
  /// respuestas" de "todavía no sé": sin esto, la lista de Ajustes diría que
  /// no tienes ninguna mientras carga.
  bool get loaded => _loaded;

  /// Escucha si no hay un listener vivo. Idempotente: el selector lo llama en
  /// cada "/" para revivir un listener que murió por un error.
  void start() {
    if (_disposed) return;
    _wanted = true;
    if (_sub != null) return;
    final at = _location;
    _sub = _listenAt(at).listen(
      (list) {
        if (at != _location) return; // llegó tarde, de la ubicación anterior
        _loaded = true;
        value = list;
      },
      onError: (Object e) {
        // Un corte de red no llega aquí (Firestore reconecta solo): esto es
        // un permiso o una consulta inválida. Se conserva lo último conocido
        // y el siguiente "/" vuelve a intentar.
        debugPrint('[QuickResponses] No se pudieron leer las respuestas rápidas ($at): $e');
        if (at == _location) _sub = null; // cancelOnError ya la cerró
      },
      cancelOnError: true,
    );
  }

  /// Las respuestas de la línea se mudaron (compartir o dejar de compartir).
  /// Suelta lo de antes, se vacía y vuelve a escuchar en [next]. Lo de antes
  /// no se conserva a propósito: eran las de otra lista, y el "/" no puede
  /// ofrecer una respuesta que ya no existe donde se va a guardar.
  void retarget(QuickResponsesLocation next) {
    if (_disposed || next == _location) return;
    _location = next;
    _sub?.cancel();
    _sub = null;
    _loaded = false;
    value = const [];
    // Aunque la lista ya estuviera vacía: el editor abierto tiene que enterarse
    // de que la ubicación cambió.
    notifyListeners();
    if (_wanted) start();
  }

  @override
  void dispose() {
    _disposed = true;
    _sub?.cancel();
    _sub = null;
    lines.dispose();
    super.dispose();
  }
}
