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
