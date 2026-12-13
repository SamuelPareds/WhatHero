import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crm_whatsapp/features/chat/widgets/message_bubble.dart';

// La API oficial de WhatsApp no deja editar ni borrar para todos lo enviado.
// El menú lo dice en vez de esconderlo: quien viene de QR creía que era una
// falla de WhatHero.
void main() {
  Widget bubble({required bool isCloudApi, bool fromMe = true}) => MaterialApp(
        home: Scaffold(
          body: MessageBubble(
            text: 'Te confirmo la cita del jueves',
            fromMe: fromMe,
            isCloudApi: isCloudApi,
            timestamp: DateTime(2026, 12, 12, 10, 30),
            messageId: 'wamid.1',
            chatPhone: '5215511111111',
            sessionKey: 'sk',
            accountId: 'acc',
            sessionPhone: '5215500000000',
          ),
        ),
      );

  Future<void> openMenu(WidgetTester tester) async {
    await tester.longPress(find.text('Te confirmo la cita del jueves'));
    await tester.pumpAndSettle();
  }

  testWidgets('Cloud API: un mensaje propio explica que no se puede editar ni borrar para todos', (tester) async {
    await tester.pumpWidget(bubble(isCloudApi: true));
    await openMenu(tester);

    expect(find.text('Editar y eliminar para todos'), findsOneWidget);
    expect(find.text('La API oficial de WhatsApp no lo permite'), findsOneWidget);
    final tile = tester.widget<ListTile>(
      find.ancestor(of: find.text('Editar y eliminar para todos'), matching: find.byType(ListTile)),
    );
    expect(tile.enabled, isFalse);
    expect(find.text('Editar'), findsNothing);
    expect(find.text('Eliminar para todos'), findsNothing);
  });

  testWidgets('Cloud API: un mensaje del cliente no lleva la explicación', (tester) async {
    await tester.pumpWidget(bubble(isCloudApi: true, fromMe: false));
    await openMenu(tester);
    expect(find.text('Editar y eliminar para todos'), findsNothing);
  });

  testWidgets('QR: siguen Editar y Eliminar para todos, sin la explicación', (tester) async {
    await tester.pumpWidget(bubble(isCloudApi: false));
    await openMenu(tester);
    expect(find.text('Editar'), findsOneWidget);
    expect(find.text('Eliminar para todos'), findsOneWidget);
    expect(find.text('Editar y eliminar para todos'), findsNothing);
  });
}
