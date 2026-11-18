/// Qué hace el botón atrás del sistema (Android, navegador) en la lista de
/// chats. Ver CLAUDE.md, "⬅️ El botón atrás".
enum BackStep {
  /// Cierra la galería de medios.
  closeVault,

  /// Cierra el chat abierto. Si venías de la galería o de la revisión de
  /// seguimiento, ésa reaparece tal como estaba: estaba viva debajo.
  closeChat,

  /// Revisión de seguimiento al frente: Revisar → Campañas, y desde Campañas
  /// se cierra.
  followupsBack,

  /// Nada que cerrar: el sistema sale de la app (o de la página).
  leave,
}

/// Actúa sobre lo que está arriba en pantalla. Las capas viven en un `Stack`
/// (contenido, revisión, galería), así que el orden de estas reglas es el de lo
/// que tapa a qué:
/// - La galería va arriba de todo, salvo en móvil con un chat abierto desde
///   ella (ahí queda debajo del chat).
/// - El chat cierra en móvil (como su flecha) y en escritorio sólo si hay una
///   revisión detrás. En escritorio un chat sin revisión es la vista normal,
///   sin flecha, y el atrás sale de la app como siempre.
/// - La revisión está al frente cuando no hay chat abierto encima.
BackStep systemBackStep({
  required bool isMobile,
  required bool chatOpen,
  required bool vaultOpen,
  required bool followupsOpen,
}) {
  if (vaultOpen && !(isMobile && chatOpen)) return BackStep.closeVault;
  if (chatOpen && (isMobile || followupsOpen)) return BackStep.closeChat;
  if (followupsOpen && !chatOpen) return BackStep.followupsBack;
  return BackStep.leave;
}

/// Lo que el chat abierto cierra con el atrás ANTES que el chat mismo. Hoy es
/// el selector de respuestas rápidas: con él abierto, el primer atrás lo
/// cierra (como Esc) y el chat, con lo escrito, sigue ahí.
///
/// No es un segundo `PopScope`: Flutter llama al `onPopInvoked` de todos los
/// de la ruta, y un atrás haría dos cosas (cerrar el panel y además el chat).
/// `ChatsScreen` lo consulta cuando el paso es [BackStep.closeChat].
///
/// La vista del chat se registra al montarse y se borra al desmontarse, pero
/// sólo si sigue siendo la registrada: al cambiar de chat la nueva se monta
/// ANTES de que la vieja se desmonte, y la vieja no puede borrar a la nueva.
class ChatBackHandler {
  bool Function()? _handler;

  void attach(bool Function() handler) => _handler = handler;

  void detach(bool Function() handler) {
    if (_handler == handler) _handler = null;
  }

  /// true si el chat se quedó con este atrás.
  bool handle() => _handler?.call() ?? false;
}
