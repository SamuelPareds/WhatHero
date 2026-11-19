import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'package:crm_whatsapp/core.dart';
import 'package:crm_whatsapp/core/services/account_context_service.dart';
import 'package:crm_whatsapp/core/services/api_client.dart';
import 'package:crm_whatsapp/core/utils/phone_input.dart';
import 'package:crm_whatsapp/core/utils/quick_responses_location.dart';
import 'package:crm_whatsapp/core/utils/session_deletion.dart';
import 'package:crm_whatsapp/core/utils/session_phone.dart';

const _danger = Color(0xFFEF4444);

/// Pide confirmación y elimina la sesión (sólo el owner).
///
/// Devuelve `null` si se canceló; si no, si WhatHero alcanzó a cerrarse en el
/// WhatsApp del teléfono. Con la sesión caída no hay por dónde avisarle a
/// WhatsApp, y el owner tiene que quitarla él de Dispositivos vinculados.
///
/// El backend responde en cuanto cortó todo (sockets, IA, credenciales) y
/// purga en segundo plano: la tarjeta queda en "Eliminando…" unos minutos y
/// desaparece sola. Ver CLAUDE.md, "🗑️ Eliminar una sesión".
///
/// Si la línea comparte sus respuestas rápidas con otras
/// ([quickResponsesCatalogId]), pregunta qué hacer con ellas. Por defecto se
/// quedan en las otras líneas: borrarlas también de allá deja a otra
/// sucursal sin respuestas, y tiene que ser una elección explícita.
Future<bool?> showDeleteSessionDialog(
  BuildContext context, {
  required String accountId,
  required String sessionId,
  required String alias,
  required String phone,
  String? quickResponsesCatalogId,
}) {
  return showDialog<bool>(
    context: context,
    barrierDismissible: false,
    builder: (_) => DeleteSessionDialog(
      accountId: accountId,
      sessionId: sessionId,
      alias: alias,
      phone: phone,
      quickResponsesCatalogId: quickResponsesCatalogId,
    ),
  );
}

@visibleForTesting
class DeleteSessionDialog extends StatefulWidget {
  final String accountId;
  final String sessionId;
  final String alias;
  final String phone;
  final String? quickResponsesCatalogId;

  /// Las otras líneas que usan el mismo catálogo. Inyectable para los tests;
  /// por defecto lee las sesiones visibles (el owner las ve todas).
  final Future<List<String>> Function()? loadSharedWith;

  const DeleteSessionDialog({
    required this.accountId,
    required this.sessionId,
    required this.alias,
    required this.phone,
    this.quickResponsesCatalogId,
    this.loadSharedWith,
    super.key,
  });

  @override
  State<DeleteSessionDialog> createState() => _DeleteSessionDialogState();
}

class _DeleteSessionDialogState extends State<DeleteSessionDialog> {
  final _controller = TextEditingController();
  bool _deleting = false;
  String? _error;

  // Con quién comparte sus respuestas rápidas. null = todavía no se sabe.
  List<String>? _sharedWith;
  // Borrarlas también de las otras líneas. Por defecto no.
  bool _deleteShared = false;

  bool get _sharing => (_sharedWith ?? const []).isNotEmpty;

  // Sin saber todavía si comparte, no se elimina: la elección tiene que verse.
  bool get _ready => widget.quickResponsesCatalogId == null || _sharedWith != null;

  bool get _confirmed => deleteConfirmationMatches(_controller.text, widget.phone);

  @override
  void initState() {
    super.initState();
    _controller.addListener(() => setState(() {}));
    if (widget.quickResponsesCatalogId != null) _loadSharedWith();
  }

  Future<void> _loadSharedWith() async {
    List<String> names;
    try {
      names = await (widget.loadSharedWith ?? _readSharedWith)();
    } catch (e) {
      // Sin la lista se elimina con el default: se quedan en las otras líneas.
      debugPrint('[Eliminar] No se pudo saber con quién comparte respuestas rápidas: $e');
      names = const [];
    }
    if (mounted) setState(() => _sharedWith = names);
  }

  Future<List<String>> _readSharedWith() async {
    final catalogId = widget.quickResponsesCatalogId;
    final snap = await AccountContextService().visibleSessionsQuery(widget.accountId).get();
    return [
      for (final doc in snap.docs)
        if (doc.id != widget.sessionId &&
            !isSessionDeleting(doc.data()) &&
            quickResponsesCatalogOf(doc.data()) == catalogId)
          sessionDisplayName(doc.data(), doc.id),
    ];
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  Future<void> _delete() async {
    setState(() {
      _deleting = true;
      _error = null;
    });
    try {
      final res = await http
          .post(
            Uri.parse('$backendUrl/sessions/delete'),
            headers: await authHeaders(),
            body: jsonEncode({
              'accountId': widget.accountId,
              'sessionId': widget.sessionId,
              // Sólo cuenta si comparte; el backend toma cualquier otra cosa como 'keep'.
              'quickResponses': _sharing && _deleteShared ? 'delete' : 'keep',
            }),
          )
          // El logout ante WhatsApp puede tardar hasta 5 s por socket.
          .timeout(const Duration(seconds: 30));
      if (!mounted) return;
      if (res.statusCode == 202) {
        final body = jsonDecode(res.body) as Map<String, dynamic>;
        Navigator.of(context).pop(body['loggedOut'] == true);
        return;
      }
      final body = jsonDecode(res.body);
      setState(() {
        _error = (body is Map ? body['error'] as String? : null) ?? 'Error ${res.statusCode}';
        _deleting = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _error = 'Sin respuesta del servidor. Revisa tu conexión y vuelve a intentarlo.';
        _deleting = false;
      });
    }
  }

  // Las respuestas rápidas compartidas: se quedan en las otras líneas o se
  // borran también allá. La primera está marcada.
  List<Widget> _sharedChoice() {
    final label = sharedWithLabel(_sharedWith!);
    return [
      const SizedBox(height: 12),
      Text(
        'Sus respuestas rápidas las comparte con $label:',
        style: const TextStyle(color: white, fontSize: 14),
      ),
      const SizedBox(height: 6),
      _Choice(
        selected: !_deleteShared,
        enabled: !_deleting,
        text: 'Dejarlas en $label',
        onTap: () => setState(() => _deleteShared = false),
      ),
      _Choice(
        selected: _deleteShared,
        enabled: !_deleting,
        text: 'Borrarlas también de $label',
        danger: true,
        onTap: () => setState(() => _deleteShared = true),
      ),
      if (_deleteShared)
        Padding(
          padding: const EdgeInsets.only(left: 32, top: 2),
          child: Text(
            '$label se queda sin respuestas rápidas.',
            style: const TextStyle(color: _danger, fontSize: 12, height: 1.3),
          ),
        ),
    ];
  }

  @override
  Widget build(BuildContext context) {
    final digits = deleteConfirmationDigits(widget.phone);
    return AlertDialog(
      backgroundColor: surfaceDark,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
      title: const Text('¿Eliminar esta sesión?', style: TextStyle(color: white, fontWeight: FontWeight.bold)),
      content: SingleChildScrollView(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(widget.alias, style: const TextStyle(color: white, fontWeight: FontWeight.bold)),
            Text(displayPhone(widget.phone), style: const TextStyle(color: lightText, fontSize: 13)),
            const SizedBox(height: 16),
            const Text('Se borra de WhatHero para siempre:', style: TextStyle(color: white, fontSize: 14)),
            const SizedBox(height: 8),
            const _Bullet('Todos los chats y mensajes, con sus fotos, videos, audios y documentos.'),
            _Bullet(_sharing
                ? 'Notas, etiquetas y mensajes internos del equipo.'
                : 'Notas, etiquetas, respuestas rápidas y mensajes internos del equipo.'),
            const _Bullet('El asistente de IA (con sus API keys), las reglas, los recordatorios y los seguimientos.'),
            const _Bullet('Los permisos de tu equipo sobre esta sesión.'),
            if (_sharing) ..._sharedChoice(),
            const SizedBox(height: 12),
            const Text(
              'WhatHero también se cierra en el WhatsApp del teléfono. Tus chats en el teléfono no se tocan.',
              style: TextStyle(color: lightText, fontSize: 13, height: 1.4),
            ),
            const SizedBox(height: 12),
            const Text(
              'Esta acción no se puede deshacer.',
              style: TextStyle(color: _danger, fontWeight: FontWeight.bold, fontSize: 13),
            ),
            const SizedBox(height: 20),
            Text(
              'Para confirmar, escribe los últimos 4 dígitos del número ($digits):',
              style: const TextStyle(color: white, fontSize: 13),
            ),
            const SizedBox(height: 8),
            TextField(
              controller: _controller,
              enabled: !_deleting,
              keyboardType: TextInputType.number,
              style: const TextStyle(color: white, letterSpacing: 4),
              onSubmitted: (_) {
                if (_confirmed && !_deleting) _delete();
              },
              decoration: InputDecoration(
                hintText: '····',
                hintStyle: const TextStyle(color: lightText),
                filled: true,
                fillColor: darkBg,
                border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 12),
              ),
            ),
            if (_error != null) ...[
              const SizedBox(height: 12),
              Text(_error!, style: TextStyle(color: Colors.red.shade300, fontSize: 13)),
            ],
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: _deleting ? null : () => Navigator.of(context).pop(),
          child: Text('Cancelar', style: TextStyle(color: lightText.withValues(alpha: 0.7))),
        ),
        ElevatedButton(
          style: ElevatedButton.styleFrom(
            backgroundColor: _danger,
            foregroundColor: white,
            disabledBackgroundColor: _danger.withValues(alpha: 0.25),
            disabledForegroundColor: white.withValues(alpha: 0.5),
            shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
          ),
          onPressed: _confirmed && _ready && !_deleting ? _delete : null,
          child: _deleting
              ? const SizedBox(
                  width: 18,
                  height: 18,
                  child: CircularProgressIndicator(strokeWidth: 2, valueColor: AlwaysStoppedAnimation(white)),
                )
              : const Text('Eliminar para siempre', style: TextStyle(fontWeight: FontWeight.w600)),
        ),
      ],
    );
  }
}

class _Choice extends StatelessWidget {
  final bool selected;
  final bool enabled;
  final bool danger;
  final String text;
  final VoidCallback onTap;

  const _Choice({
    required this.selected,
    required this.enabled,
    required this.text,
    required this.onTap,
    this.danger = false,
  });

  @override
  Widget build(BuildContext context) {
    final color = selected ? (danger ? _danger : primaryAqua) : lightText;
    return InkWell(
      onTap: enabled ? onTap : null,
      borderRadius: BorderRadius.circular(8),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 6),
        child: Row(
          children: [
            Icon(selected ? Icons.radio_button_checked : Icons.radio_button_unchecked, size: 20, color: color),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                text,
                style: TextStyle(color: selected ? white : lightText, fontSize: 13, height: 1.3),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _Bullet extends StatelessWidget {
  final String text;
  const _Bullet(this.text);

  @override
  Widget build(BuildContext context) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          const Text('•  ', style: TextStyle(color: lightText, fontSize: 13)),
          Expanded(child: Text(text, style: const TextStyle(color: lightText, fontSize: 13, height: 1.4))),
        ],
      ),
    );
  }
}
