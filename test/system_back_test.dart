import 'package:flutter_test/flutter_test.dart';
import 'package:crm_whatsapp/features/chat/system_back.dart';

// El atrás del sistema (Android, navegador) actúa sobre lo que está arriba en
// pantalla. Antes no había regla: con un chat o la galería abiertos, Android
// sacaba de la app. Y con la revisión de seguimiento como capa, un atrás mal
// ordenado cerraría la revisión que el operador venía a retomar.
BackStep step({
  bool mobile = true,
  bool chat = false,
  bool vault = false,
  bool followups = false,
}) =>
    systemBackStep(isMobile: mobile, chatOpen: chat, vaultOpen: vault, followupsOpen: followups);

void main() {
  group('móvil', () {
    test('en la lista sola, sale de la app (nada que cerrar)', () {
      expect(step(), BackStep.leave);
    });

    test('un chat abierto se cierra, ya no saca de la app', () {
      expect(step(chat: true), BackStep.closeChat);
    });

    test('chat abierto desde la revisión: cierra el chat (la revisión reaparece)', () {
      expect(step(chat: true, followups: true), BackStep.closeChat);
    });

    test('revisión al frente: Revisar → Campañas → cerrar', () {
      expect(step(followups: true), BackStep.followupsBack);
    });

    test('chat abierto desde la galería: cierra el chat (la galería reaparece)', () {
      expect(step(chat: true, vault: true), BackStep.closeChat);
    });

    test('galería al frente: se cierra', () {
      expect(step(vault: true), BackStep.closeVault);
    });
  });

  group('escritorio', () {
    test('un chat sin revisión detrás es la vista normal: sale como siempre', () {
      // Sin flecha en el AppBar, cerrar el chat con el atrás sería un gesto
      // que la pantalla no ofrece en ningún otro lado.
      expect(step(mobile: false, chat: true), BackStep.leave);
      expect(step(mobile: false), BackStep.leave);
    });

    test('con la revisión detrás de un chat, cierra el chat (como la flecha)', () {
      expect(step(mobile: false, chat: true, followups: true), BackStep.closeChat);
    });

    test('revisión al frente: Revisar → Campañas → cerrar', () {
      expect(step(mobile: false, followups: true), BackStep.followupsBack);
    });

    test('la galería va a pantalla completa encima del chat: se cierra primero', () {
      expect(step(mobile: false, chat: true, vault: true), BackStep.closeVault);
      expect(step(mobile: false, chat: true, vault: true, followups: true), BackStep.closeVault);
    });
  });

  group('ChatBackHandler: el chat se queda con el atrás si tiene algo encima', () {
    test('sin chat registrado, el atrás sigue su camino', () {
      expect(ChatBackHandler().handle(), isFalse);
    });

    test('el chat decide: con el selector abierto lo cierra y se queda el atrás', () {
      final handler = ChatBackHandler();
      var open = true;
      bool onBack() {
        if (!open) return false;
        open = false;
        return true;
      }

      handler.attach(onBack);
      expect(handler.handle(), isTrue, reason: 'cierra el selector');
      expect(handler.handle(), isFalse, reason: 'el siguiente atrás cierra el chat');
    });

    test('al cambiar de chat, el viejo al desmontarse no borra al nuevo', () {
      // La vista nueva se monta ANTES de que la vieja se desmonte.
      final handler = ChatBackHandler();
      bool oldChat() => true;
      var newCalls = 0;
      bool newChat() {
        newCalls++;
        return true;
      }

      handler.attach(oldChat);
      handler.attach(newChat);
      handler.detach(oldChat);
      expect(handler.handle(), isTrue);
      expect(newCalls, 1);

      handler.detach(newChat);
      expect(handler.handle(), isFalse);
    });
  });
}
