import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crm_whatsapp/core.dart';
import 'package:crm_whatsapp/features/chat/widgets/delivery_tick.dart';
import 'package:crm_whatsapp/features/chat/widgets/message_bubble.dart';

// La palomita de un saliente sale de los acuses reales (Meta en Cloud API,
// Baileys en QR). La burbuja, el sticker y la lista usan el mismo DeliveryTick:
// si uno se separa, el operador ve "leído" en un lado y "entregado" en otro.
void main() {
  Icon tickIcon(WidgetTester tester) => tester.widget<Icon>(
        find.descendant(of: find.byType(DeliveryTick), matching: find.byType(Icon)),
      );

  group('DeliveryTick', () {
    Future<Icon> pumpTick(WidgetTester tester, String? status) async {
      await tester.pumpWidget(MaterialApp(home: DeliveryTick(status: status)));
      return tickIcon(tester);
    }

    testWidgets('sin acuse (o sent) es la ✓ sola', (tester) async {
      expect((await pumpTick(tester, null)).icon, Icons.done);
      expect((await pumpTick(tester, 'sent')).icon, Icons.done);
      // Un estado que no conocemos no promete nada.
      expect((await pumpTick(tester, 'played')).icon, Icons.done);
    });

    testWidgets('entregado es ✓✓ gris y leído es ✓✓ aqua', (tester) async {
      final delivered = await pumpTick(tester, 'delivered');
      expect(delivered.icon, Icons.done_all);
      expect(delivered.color, isNot(primaryAqua));

      final read = await pumpTick(tester, 'read');
      expect(read.icon, Icons.done_all);
      expect(read.color, primaryAqua);
    });

    testWidgets('no entregado es ⓘ rojo', (tester) async {
      final failed = await pumpTick(tester, 'failed');
      expect(failed.icon, Icons.error_outline);
      expect(failed.color, deliveryFailedRed);
    });
  });

  group('la burbuja', () {
    Widget bubble({
      bool fromMe = true,
      String? deliveryStatus,
      String? sendStatus,
      String? mediaType,
    }) =>
        MaterialApp(
          home: Scaffold(
            body: MessageBubble(
              text: mediaType == null ? 'Te confirmo la cita del jueves' : '',
              fromMe: fromMe,
              timestamp: DateTime(2026, 12, 7, 10, 30),
              messageId: 'm1',
              chatPhone: '5215511111111',
              sessionKey: 'sk',
              accountId: 'acc',
              sessionPhone: '5215500000000',
              sendStatus: sendStatus,
              deliveryStatus: deliveryStatus,
              mediaType: mediaType,
            ),
          ),
        );

    testWidgets('un saliente leído lleva ✓✓ aqua (QR y Cloud API por igual)', (tester) async {
      await tester.pumpWidget(bubble(deliveryStatus: 'read'));
      expect(tickIcon(tester).icon, Icons.done_all);
      expect(tickIcon(tester).color, primaryAqua);
    });

    testWidgets('un saliente sin acuse lleva la ✓ sola', (tester) async {
      await tester.pumpWidget(bubble());
      expect(tickIcon(tester).icon, Icons.done);
    });

    testWidgets('en vuelo manda el relojito, no la palomita', (tester) async {
      await tester.pumpWidget(bubble(sendStatus: 'pending'));
      expect(find.byIcon(Icons.schedule), findsOneWidget);
      expect(find.byType(DeliveryTick), findsNothing);
    });

    testWidgets('un entrante no lleva palomita', (tester) async {
      await tester.pumpWidget(bubble(fromMe: false, deliveryStatus: 'read'));
      expect(find.byType(DeliveryTick), findsNothing);
    });

    testWidgets('el sticker también muestra el acuse (antes era siempre ✓)', (tester) async {
      await tester.pumpWidget(bubble(mediaType: 'sticker', deliveryStatus: 'delivered'));
      expect(tickIcon(tester).icon, Icons.done_all);
      expect(tickIcon(tester).color, isNot(primaryAqua));
    });
  });

  group('chatListDeliveryStatus (la palomita de la lista)', () {
    Map<String, dynamic> chat({
      bool? fromMe = true,
      String lastId = 'm2',
      Object? delivery = const {'id': 'm2', 'status': 'read', 'ts': 1},
    }) =>
        {
          'lastMessageId': lastId,
          'lastMessageFromMe': fromMe,
          if (delivery != null) 'lastMessageDelivery': delivery,
        };

    test('el acuse del último mensaje', () {
      expect(chatListDeliveryStatus(chat()), 'read');
    });

    test('un mensaje nuevo no hereda el ✓✓ del anterior', () {
      expect(chatListDeliveryStatus(chat(lastId: 'm3')), isNull);
    });

    test('si el último lo mandó el cliente, nada', () {
      expect(chatListDeliveryStatus(chat(fromMe: false)), isNull);
      expect(chatListDeliveryStatus(chat(fromMe: null)), isNull);
    });

    test('chats sin el campo o con basura: la ✓ sola', () {
      expect(chatListDeliveryStatus(chat(delivery: null)), isNull);
      expect(chatListDeliveryStatus(chat(delivery: 'read')), isNull);
      expect(chatListDeliveryStatus(chat(delivery: const {'id': 'm2'})), isNull);
      expect(chatListDeliveryStatus(null), isNull);
    });
  });
}
