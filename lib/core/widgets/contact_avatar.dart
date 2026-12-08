import 'package:flutter/material.dart';
import 'package:crm_whatsapp/core/theme.dart';

/// El avatar de un contacto: su foto de perfil de WhatsApp si la tenemos, y si
/// no, su inicial. La inicial siempre está debajo: mientras la foto carga, si
/// falla (sin red, token reemplazado) o si el contacto la oculta, se ve ella.
///
/// `lowResUrl` se pinta mientras llega `photoUrl` (la info del contacto pone
/// la foto chica, que ya está en memoria por la lista, debajo de la grande).
class ContactAvatar extends StatelessWidget {
  final String initial;
  final double size;
  final String? photoUrl;
  final String? lowResUrl;

  /// Cuadrado con esquinas redondeadas (la info del contacto) en vez de círculo.
  final bool rounded;

  /// Ancho al que se decodifica `photoUrl`. Sólo para la foto grande: en la
  /// chica, decodificar a otro tamaño la guardaría dos veces en memoria y en
  /// móvil (sin caché de disco) la bajaría dos veces.
  final int? decodeWidth;

  const ContactAvatar({
    required this.initial,
    required this.size,
    this.photoUrl,
    this.lowResUrl,
    this.rounded = false,
    this.decodeWidth,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final radius = BorderRadius.circular(rounded ? size / 4 : size / 2);
    return ClipRRect(
      borderRadius: radius,
      child: SizedBox(
        width: size,
        height: size,
        child: Stack(
          fit: StackFit.expand,
          children: [
            ColoredBox(
              color: primaryAqua.withValues(alpha: 0.2),
              child: Center(
                child: Text(
                  initial,
                  style: TextStyle(
                    color: primaryAqua,
                    fontWeight: FontWeight.w700,
                    fontSize: size * (rounded ? 0.45 : 0.385),
                  ),
                ),
              ),
            ),
            if (lowResUrl != null) _photo(lowResUrl!, null),
            if (photoUrl != null) _photo(photoUrl!, decodeWidth),
          ],
        ),
      ),
    );
  }

  Widget _photo(String url, int? cacheWidth) {
    return Image.network(
      url,
      fit: BoxFit.cover,
      cacheWidth: cacheWidth,
      // Al cambiar el token se sigue viendo la foto anterior hasta que llega
      // la nueva, en vez de parpadear a la inicial.
      gaplessPlayback: true,
      // Aparece suave la primera vez; desde memoria (scroll) sale de golpe.
      frameBuilder: (context, child, frame, wasSynchronouslyLoaded) {
        if (wasSynchronouslyLoaded) return child;
        return AnimatedOpacity(
          opacity: frame == null ? 0 : 1,
          duration: const Duration(milliseconds: 200),
          child: child,
        );
      },
      errorBuilder: (_, __, ___) => const SizedBox.shrink(),
    );
  }
}
