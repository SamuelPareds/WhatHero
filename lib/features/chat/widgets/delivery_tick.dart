import 'package:flutter/material.dart';
import 'package:crm_whatsapp/core.dart';

/// Rojo de "no se entregó" (el mismo de la burbuja que no salió).
const deliveryFailedRed = Color(0xFFF87171);

/// La palomita de un saliente, igual que en WhatsApp:
///   ✓ gris      → salió (WhatsApp lo aceptó; también si no sabemos más)
///   ✓✓ gris     → entregado al teléfono del cliente
///   ✓✓ aqua     → leído (o el audio se escuchó)
///   ⓘ rojo      → no se entregó (hoy sólo lo avisa Cloud API)
///
/// `status` es el `deliveryStatus` del doc del mensaje, o el de
/// `lastMessageDelivery` del chat en la lista. Lo escribe el backend con los
/// acuses de Meta (Cloud API) y de Baileys (QR), sólo hacia adelante: ver
/// CLAUDE.md, "✓ Dirección y entrega del mensaje". La burbuja, el sticker y
/// la lista usan este mismo widget para que nunca digan cosas distintas.
class DeliveryTick extends StatelessWidget {
  const DeliveryTick({super.key, required this.status, this.size = 14});

  final String? status;
  final double size;

  @override
  Widget build(BuildContext context) {
    final grey = lightText.withValues(alpha: 0.7);
    return switch (status) {
      'read' => Icon(Icons.done_all, size: size, color: primaryAqua, semanticLabel: 'Leído'),
      'delivered' => Icon(Icons.done_all, size: size, color: grey, semanticLabel: 'Entregado'),
      'failed' => Icon(Icons.error_outline, size: size, color: deliveryFailedRed, semanticLabel: 'No se entregó'),
      _ => Icon(Icons.done, size: size, color: grey, semanticLabel: 'Enviado'),
    };
  }
}

/// El estado que la lista de chats pinta junto al preview. `null` = la ✓ sola.
///
/// `lastMessageDelivery` lleva el `id` del mensaje al que pertenece y sólo
/// cuenta si sigue siendo el último: así un mensaje nuevo nunca hereda el ✓✓
/// del anterior, aunque su propio acuse todavía no llegue.
String? chatListDeliveryStatus(Map<String, dynamic>? chatData) {
  if (chatData?['lastMessageFromMe'] != true) return null;
  final delivery = chatData?['lastMessageDelivery'];
  if (delivery is! Map) return null;
  final id = delivery['id'];
  if (id == null || id != chatData?['lastMessageId']) return null;
  final status = delivery['status'];
  return status is String ? status : null;
}
