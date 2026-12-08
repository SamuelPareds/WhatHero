import 'package:flutter/material.dart';
import 'package:crm_whatsapp/core/theme.dart';

/// Abre una imagen a pantalla completa, con zoom. La ruta no es opaca: lo que
/// queda debajo sigue "en pantalla" (la presencia del equipo te sigue viendo
/// en el chat).
void openFullscreenImage(
  BuildContext context,
  String url, {
  List<Widget> actions = const [],
}) {
  Navigator.of(context).push(
    PageRouteBuilder(
      opaque: false,
      barrierColor: Colors.black,
      pageBuilder: (_, __, ___) => FullscreenImage(url: url, actions: actions),
    ),
  );
}

// Visor fullscreen con zoom/pan. Sin deps extra: usamos el InteractiveViewer
// que ya viene en Flutter.
class FullscreenImage extends StatelessWidget {
  final String url;

  // Acciones del AppBar. Van por parámetro y no armadas acá adentro porque el
  // visor no sabe qué está mostrando: quien lo abre decide si hay botones
  // (los stickers y las fotos de perfil no los llevan).
  final List<Widget> actions;

  const FullscreenImage({
    required this.url,
    this.actions = const [],
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: Colors.black,
      appBar: AppBar(
        backgroundColor: Colors.transparent,
        elevation: 0,
        iconTheme: const IconThemeData(color: Colors.white),
        actions: actions,
      ),
      body: Center(
        child: InteractiveViewer(
          minScale: 0.5,
          maxScale: 4,
          child: Image.network(
            url,
            fit: BoxFit.contain,
            loadingBuilder: (_, child, progress) {
              if (progress == null) return child;
              return const CircularProgressIndicator(
                valueColor: AlwaysStoppedAnimation<Color>(primaryAqua),
              );
            },
            errorBuilder: (_, __, ___) => const Text(
              'No se pudo cargar la imagen',
              style: TextStyle(color: Colors.white70),
            ),
          ),
        ),
      ),
    );
  }
}
