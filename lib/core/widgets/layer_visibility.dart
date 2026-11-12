import 'package:flutter/widgets.dart';

/// Tapa o destapa una capa de un `Stack` sin desmontarla.
///
/// Una pantalla que va como capa y no como ruta (la galería de medios, la
/// revisión de seguimiento) queda viva debajo del chat que se abre desde ella,
/// y al volver aparece tal como estaba: pestaña, scroll, lo escrito. Pero lo
/// que una ruta hace gratis con la pantalla que tapa, la capa lo tiene que
/// hacer a mano. Lo tapado:
/// - no se pinta, no recibe toques, no anima y el lector de pantalla no lo lee
///   (`Offstage`);
/// - **no se queda con el foco** (`ExcludeFocus`). Sin esto, el teclado del
///   buscador de la lista quedaría encima de la revisión, o lo tecleado iría a
///   parar a un campo escondido.
///
/// Envuelve siempre, con `visible` en `true` o `false`: poner y quitar el
/// envoltorio cambiaría el árbol y la capa perdería su estado.
class LayerVisibility extends StatelessWidget {
  final bool visible;
  final Widget child;

  const LayerVisibility({required this.visible, required this.child, super.key});

  @override
  Widget build(BuildContext context) {
    return ExcludeFocus(
      excluding: !visible,
      child: Offstage(offstage: !visible, child: child),
    );
  }
}
