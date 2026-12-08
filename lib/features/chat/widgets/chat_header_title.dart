import 'package:flutter/material.dart';
import 'package:crm_whatsapp/core/widgets/contact_avatar.dart';

/// El título del chat abierto: foto (o inicial), nombre y el subtítulo de la
/// IA. Tocarlo abre la info del contacto, como en WhatsApp. En celular es la
/// única entrada: el ⓘ se quitó para que el nombre quepa junto a las flechas
/// de la cola (test/chat_nav_stepper_test.dart fija ese ancho a 360 dp).
class ChatHeaderTitle extends StatelessWidget {
  static const double avatarSize = 34;

  final String name;
  final String initial;
  final String? photoUrl;
  final Widget subtitle;
  final VoidCallback onTap;

  const ChatHeaderTitle({
    required this.name,
    required this.initial,
    required this.subtitle,
    required this.onTap,
    this.photoUrl,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    return Tooltip(
      message: 'Info. del contacto',
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(8),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              ContactAvatar(
                initial: initial,
                photoUrl: photoUrl,
                size: avatarSize,
              ),
              const SizedBox(width: 10),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      name,
                      key: const ValueKey('chat-header-name'),
                      style: const TextStyle(fontWeight: FontWeight.bold),
                      overflow: TextOverflow.ellipsis,
                      maxLines: 1,
                    ),
                    subtitle,
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}
