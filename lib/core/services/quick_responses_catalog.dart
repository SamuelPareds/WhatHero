import 'dart:async';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter/foundation.dart';

import '../config.dart';

/// Las respuestas rápidas de una sesión, siempre en memoria y en vivo.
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
/// consulta sobre `quick_responses` es la colección entera (este listener y el
/// `.get()` de Ajustes), así que el caché es la lista completa, quizá un poco
/// vieja, y el snapshot del servidor la corrige segundos después. Si algún día
/// se agrega una consulta FILTRADA sobre `quick_responses`, esto deja de ser
/// cierto: el selector podría abrir con sólo una parte.
class QuickResponsesCatalog extends ValueNotifier<List<Map<String, dynamic>>> {
  /// [listen] abre el stream del catálogo. Inyectable para los tests.
  QuickResponsesCatalog(this._listen) : super(const []);

  factory QuickResponsesCatalog.forSession({
    required String accountId,
    required String sessionId,
  }) {
    final query = FirebaseFirestore.instance
        .collection(accountsCollection)
        .doc(accountId)
        .collection('whatsapp_sessions')
        .doc(sessionId)
        .collection('quick_responses')
        .orderBy('order', descending: false);
    // Sin includeMetadataChanges: sólo importa el contenido, no que el
    // servidor confirme lo que ya teníamos.
    return QuickResponsesCatalog(() => query.snapshots().map((snap) => [
          // La forma que ya consumen el selector y attachmentFromDoc. Se arma
          // una vez por snapshot, no por tecla.
          for (final doc in snap.docs) {...doc.data(), 'id': doc.id},
        ]));
  }

  final Stream<List<Map<String, dynamic>>> Function() _listen;
  StreamSubscription<List<Map<String, dynamic>>>? _sub;
  bool _disposed = false;
  bool _loaded = false;

  /// Ya llegó al menos una versión del catálogo. Distingue "no hay
  /// respuestas" de "todavía no sé": sin esto, la lista de Ajustes diría que
  /// no tienes ninguna mientras carga.
  bool get loaded => _loaded;

  /// Escucha si no hay un listener vivo. Idempotente: el selector lo llama en
  /// cada "/" para revivir un listener que murió por un error.
  void start() {
    if (_disposed || _sub != null) return;
    _sub = _listen().listen(
      (list) {
        _loaded = true;
        value = list;
      },
      onError: (Object e) {
        // Un corte de red no llega aquí (Firestore reconecta solo): esto es
        // un permiso o una consulta inválida. Se conserva lo último conocido
        // y el siguiente "/" vuelve a intentar.
        debugPrint('[QuickResponses] No se pudieron leer las respuestas rápidas: $e');
        _sub = null; // cancelOnError ya la cerró
      },
      cancelOnError: true,
    );
  }

  @override
  void dispose() {
    _disposed = true;
    _sub?.cancel();
    _sub = null;
    super.dispose();
  }
}
