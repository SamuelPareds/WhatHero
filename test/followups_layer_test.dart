import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crm_whatsapp/core/widgets/layer_visibility.dart';
import 'package:crm_whatsapp/features/chat/system_back.dart';

// La revisión de seguimiento es una capa de ChatsScreen, no una ruta: "Ver
// conversación" abre el chat encima y volver la muestra tal como estaba. Antes
// era una ruta, y para mostrar el chat había que cerrarla: el operador volvía
// a la lista y tenía que entrar de nuevo a la campaña, propuesta por propuesta.
//
// ChatsScreen necesita Firebase, así que este arnés arma las capas igual que
// ella (mismo Stack, mismo LayerVisibility, mismo PopScope con systemBackStep)
// y fija lo que esa construcción tiene que garantizar.
class _Harness extends StatefulWidget {
  const _Harness();

  @override
  State<_Harness> createState() => _HarnessState();
}

class _HarnessState extends State<_Harness> {
  bool followupsOpen = false;
  String? chat;
  final nav = GlobalKey<NavigatorState>();

  bool get followupsInFront => followupsOpen && chat == null;

  BackStep get step =>
      systemBackStep(isMobile: true, chatOpen: chat != null, vaultOpen: false, followupsOpen: followupsOpen);

  Future<void> back() async {
    switch (step) {
      case BackStep.closeChat:
        setState(() => chat = null);
      case BackStep.followupsBack:
        final popped = await nav.currentState?.maybePop() ?? false;
        if (!popped && mounted) setState(() => followupsOpen = false);
      case BackStep.closeVault:
      case BackStep.leave:
        break;
    }
  }

  @override
  Widget build(BuildContext context) {
    final content = chat == null
        ? Scaffold(
            body: Column(children: [
              const Text('Lista'),
              TextButton(onPressed: () => setState(() => followupsOpen = true), child: const Text('📣')),
            ]),
          )
        : Scaffold(
            appBar: AppBar(
              leading: IconButton(icon: const Icon(Icons.arrow_back), onPressed: () => setState(() => chat = null)),
              title: Text('Chat $chat'),
            ),
          );
    return PopScope(
      canPop: step == BackStep.leave,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) back();
      },
      child: Stack(
        fit: StackFit.expand,
        children: [
          LayerVisibility(visible: !followupsInFront, child: content),
          if (followupsOpen)
            LayerVisibility(
              key: const ValueKey('followups'),
              visible: followupsInFront,
              child: Navigator(
                key: nav,
                onGenerateRoute: (_) => MaterialPageRoute(
                  builder: (_) => _Campaigns(onOpenChat: (id) => setState(() => chat = id)),
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _Campaigns extends StatelessWidget {
  final ValueChanged<String> onOpenChat;

  const _Campaigns({required this.onOpenChat});

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('Campañas')),
      body: Column(children: [
        const TextField(key: ValueKey('instruction')),
        TextButton(
          onPressed: () => Navigator.of(context).push(
            MaterialPageRoute(builder: (_) => _Review(onOpenChat: onOpenChat)),
          ),
          child: const Text('Abrir revisión'),
        ),
      ]),
    );
  }
}

class _Review extends StatelessWidget {
  final ValueChanged<String> onOpenChat;

  const _Review({required this.onOpenChat});

  @override
  Widget build(BuildContext context) {
    return DefaultTabController(
      length: 2,
      child: Scaffold(
        appBar: AppBar(
          title: const Text('Revisar seguimiento'),
          bottom: const TabBar(tabs: [Tab(text: 'Por revisar'), Tab(text: 'En fila')]),
        ),
        body: TabBarView(children: [
          ListView.builder(
            key: const ValueKey('to_review'),
            itemCount: 60,
            itemExtent: 80,
            itemBuilder: (_, i) => ListTile(
              title: Text('Cliente $i'),
              subtitle: TextButton(onPressed: () => onOpenChat('c$i'), child: Text('Ver conversación $i')),
            ),
          ),
          Center(
            child: TextButton(onPressed: () => onOpenChat('fila'), child: const Text('Ver conversación en fila')),
          ),
        ]),
      ),
    );
  }
}

void main() {
  Future<void> openReview(WidgetTester tester) async {
    await tester.pumpWidget(const MaterialApp(home: _Harness()));
    await tester.tap(find.text('📣'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Abrir revisión'));
    await tester.pumpAndSettle();
    expect(find.text('Revisar seguimiento'), findsOneWidget);
  }

  ScrollPosition reviewScroll(WidgetTester tester) => tester
      .state<ScrollableState>(
        find.descendant(of: find.byKey(const ValueKey('to_review'), skipOffstage: false), matching: find.byType(Scrollable), skipOffstage: false),
      )
      .position;

  testWidgets('volver del chat deja la revisión como estaba: mismo scroll', (tester) async {
    await openReview(tester);
    await tester.drag(find.byKey(const ValueKey('to_review')), const Offset(0, -1200));
    await tester.pumpAndSettle();
    final offset = reviewScroll(tester).pixels;
    expect(offset, greaterThan(0));

    await tester.tap(find.text('Ver conversación 16'));
    await tester.pumpAndSettle();
    expect(find.text('Chat c16'), findsOneWidget);
    // Tapada, pero viva: sigue montada y no se ve.
    expect(find.text('Revisar seguimiento'), findsNothing);
    expect(find.text('Revisar seguimiento', skipOffstage: false), findsOneWidget);

    await tester.tap(find.byIcon(Icons.arrow_back));
    await tester.pumpAndSettle();
    expect(find.text('Revisar seguimiento'), findsOneWidget);
    expect(reviewScroll(tester).pixels, offset);
  });

  testWidgets('volver del chat deja la revisión en la misma pestaña', (tester) async {
    await openReview(tester);
    // Una pestaña que no es la de entrada: volver a la primera sería perderla.
    await tester.tap(find.text('En fila'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Ver conversación en fila'));
    await tester.pumpAndSettle();
    expect(find.text('Chat fila'), findsOneWidget);

    // El atrás del sistema hace lo mismo que la flecha.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Chat fila'), findsNothing);
    final tabs = DefaultTabController.of(tester.element(find.text('Por revisar')));
    expect(tabs.index, 1);
  });

  testWidgets('el atrás del sistema recorre chat → Revisar → Campañas → lista', (tester) async {
    await openReview(tester);
    await tester.tap(find.text('Ver conversación 3'));
    await tester.pumpAndSettle();

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Revisar seguimiento'), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Campañas'), findsOneWidget);
    expect(find.text('Revisar seguimiento', skipOffstage: false), findsNothing);

    // En Campañas, la primera ruta del Navigator anidado, maybePop devuelve
    // false: ésa es la señal para cerrar la capa.
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    expect(find.text('Lista'), findsOneWidget);
    expect(find.text('Campañas', skipOffstage: false), findsNothing);
  });

  testWidgets('lo tapado suelta el foco: no se puede teclear en un campo escondido', (tester) async {
    final node = FocusNode();
    addTearDown(node.dispose);
    Widget layer(bool visible) => MaterialApp(
          home: Scaffold(
            body: LayerVisibility(visible: visible, child: TextField(focusNode: node, autofocus: true)),
          ),
        );

    await tester.pumpWidget(layer(true));
    await tester.pump();
    expect(node.hasFocus, isTrue);

    await tester.pumpWidget(layer(false));
    await tester.pump();
    expect(node.hasFocus, isFalse);
    // Sigue montado (conserva lo escrito), pero no se ve ni recibe toques.
    expect(find.byType(TextField), findsNothing);
    expect(find.byType(TextField, skipOffstage: false), findsOneWidget);
  });
}
