import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:http/http.dart' as http;

import 'package:crm_whatsapp/core.dart';
import 'package:crm_whatsapp/core/services/api_client.dart';
import 'package:crm_whatsapp/core/services/quick_responses_catalog.dart';
import 'package:crm_whatsapp/core/utils/phone_input.dart';
import 'package:crm_whatsapp/core/utils/quick_responses_location.dart';

/// Compartir las respuestas rápidas de una línea con otras (sólo el owner).
///
/// Las líneas que comparten usan UN catálogo: lo que se cambia en una se ve en
/// todas al instante. Al unirse, las respuestas de cada línea se juntan sin
/// duplicados; al dejar de compartir, la línea se lleva una copia. Lo decide y
/// lo hace el backend (`/quick-responses/share`, `/quick-responses/unshare`):
/// aquí sólo se elige, se muestra el plan que devuelve y se confirma. Ver
/// CLAUDE.md, "🔗 Respuestas rápidas compartidas".
Future<void> showShareQuickResponsesSheet(
  BuildContext context, {
  required String accountId,
  required String sessionId,
  required QuickResponsesCatalog catalog,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    backgroundColor: Colors.transparent,
    builder: (_) => ShareQuickResponsesSheet(
      accountId: accountId,
      sessionId: sessionId,
      catalog: catalog,
    ),
  );
}

/// Lo que devuelve el backend antes de confirmar (`dryRun`).
class SharePlan {
  const SharePlan({
    required this.joining,
    required this.perSession,
    required this.finalTotal,
    required this.outdatedDevices,
  });

  factory SharePlan.fromJson(Map<String, dynamic> json) => SharePlan(
        joining: [for (final id in (json['joining'] as List? ?? const [])) '$id'],
        perSession: [
          for (final s in (json['perSession'] as List? ?? const []))
            if (s is Map)
              (
                sessionId: '${s['sessionId']}',
                total: (s['total'] as num?)?.toInt() ?? 0,
                duplicates: (s['duplicates'] as num?)?.toInt() ?? 0,
                sameTitle: (s['sameTitle'] as num?)?.toInt() ?? 0,
              ),
        ],
        finalTotal: (json['finalTotal'] as num?)?.toInt() ?? 0,
        outdatedDevices: (json['outdatedDevices'] as num?)?.toInt() ?? 0,
      );

  final List<String> joining;
  final List<({String sessionId, int total, int duplicates, int sameTitle})> perSession;
  final int finalTotal;
  final int outdatedDevices;
}

String _plural(int n, String one, String many) => n == 1 ? '1 $one' : '$n $many';

/// El resumen que el owner lee antes de confirmar, una línea por renglón.
/// [nameOf] traduce el id de una sesión a su nombre; [lineCount] es cuántas
/// líneas quedarán compartiendo.
List<String> sharePlanSummary(SharePlan plan, String Function(String id) nameOf, int lineCount) {
  final lines = <String>[];
  for (final s in plan.perSession) {
    final parts = <String>[_plural(s.total, 'respuesta', 'respuestas')];
    if (s.duplicates > 0) {
      parts.add('${_plural(s.duplicates, 'repetida', 'repetidas')} no se duplica${s.duplicates == 1 ? '' : 'n'}');
    }
    if (s.sameTitle > 0) {
      parts.add(s.sameTitle == 1
          ? '1 tiene el mismo título que otra (quedan las dos)'
          : '${s.sameTitle} tienen el mismo título que otras (quedan las dos)');
    }
    lines.add('«${nameOf(s.sessionId)}»: ${parts.join(' · ')}.');
  }
  lines.add('Quedan ${_plural(plan.finalTotal, 'respuesta', 'respuestas')}, las mismas en las $lineCount líneas.');
  return lines;
}

class ShareQuickResponsesSheet extends StatefulWidget {
  const ShareQuickResponsesSheet({
    required this.accountId,
    required this.sessionId,
    required this.catalog,
    super.key,
  });

  final String accountId;
  final String sessionId;
  final QuickResponsesCatalog catalog;

  @override
  State<ShareQuickResponsesSheet> createState() => _ShareQuickResponsesSheetState();
}

class _ShareQuickResponsesSheetState extends State<ShareQuickResponsesSheet> {
  final Set<String> _selected = {};
  SharePlan? _plan;
  bool _busy = false;
  String? _error;

  String _nameOf(String id) {
    for (final l in widget.catalog.lines.value) {
      if (l.id == id) return l.name;
    }
    return displayPhone(id);
  }

  void _toggle(String id, bool on) {
    setState(() {
      on ? _selected.add(id) : _selected.remove(id);
      _plan = null; // otra selección, otro plan
      _error = null;
    });
  }

  Future<Map<String, dynamic>?> _post(String path, Map<String, dynamic> body) async {
    setState(() {
      _busy = true;
      _error = null;
    });
    try {
      final res = await http
          .post(Uri.parse('$backendUrl$path'), headers: await authHeaders(), body: jsonEncode(body))
          // Copiar decenas de respuestas con sus adjuntos tarda segundos.
          .timeout(const Duration(seconds: 60));
      if (!mounted) return null;
      final decoded = jsonDecode(res.body);
      if (res.statusCode == 200 && decoded is Map<String, dynamic> && decoded['ok'] == true) {
        setState(() => _busy = false);
        return decoded;
      }
      setState(() {
        _busy = false;
        _error = (decoded is Map ? decoded['error'] as String? : null) ?? 'Error ${res.statusCode}';
      });
    } catch (_) {
      if (!mounted) return null;
      setState(() {
        _busy = false;
        _error = 'Sin respuesta del servidor. Revisa tu conexión y vuelve a intentarlo.';
      });
    }
    return null;
  }

  Future<void> _preview() async {
    final result = await _post('/quick-responses/share', {
      'accountId': widget.accountId,
      'fromSessionId': widget.sessionId,
      'sessionIds': _selected.toList(),
      'dryRun': true,
    });
    if (result != null && mounted) setState(() => _plan = SharePlan.fromJson(result));
  }

  Future<void> _share() async {
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final result = await _post('/quick-responses/share', {
      'accountId': widget.accountId,
      'fromSessionId': widget.sessionId,
      'sessionIds': _selected.toList(),
    });
    if (result == null) return;
    navigator.pop();
    messenger.showSnackBar(SnackBar(
      content: Text(result['pending'] == true
          ? 'Se están juntando las respuestas: aparecen solas en unos segundos.'
          : 'Listo: estas líneas ya comparten sus respuestas rápidas.'),
    ));
  }

  Future<void> _unshare(QuickResponsesLine line) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        backgroundColor: surfaceDark,
        title: Text('¿Dejar de compartir «${line.name}»?', style: const TextStyle(color: white)),
        content: Text(
          '«${line.name}» se queda con una copia de las respuestas de hoy, y desde '
          'ahí se editan por separado. Las demás líneas siguen compartiendo.',
          style: const TextStyle(color: lightText, height: 1.4),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(ctx, false),
            child: const Text('Cancelar', style: TextStyle(color: lightText)),
          ),
          TextButton(
            onPressed: () => Navigator.pop(ctx, true),
            child: const Text('Dejar de compartir', style: TextStyle(color: primaryAqua)),
          ),
        ],
      ),
    );
    if (ok != true || !mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    final navigator = Navigator.of(context);
    final result = await _post('/quick-responses/unshare', {
      'accountId': widget.accountId,
      'sessionId': line.id,
    });
    if (result == null) return;
    navigator.pop();
    messenger.showSnackBar(SnackBar(
      content: Text('«${line.name}» ya no comparte: se quedó con una copia de las respuestas.'),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final maxHeight = MediaQuery.of(context).size.height * 0.85;
    return Container(
      constraints: BoxConstraints(maxHeight: maxHeight),
      decoration: const BoxDecoration(
        color: darkBg,
        borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
      ),
      child: SafeArea(
        top: false,
        child: ValueListenableBuilder<List<QuickResponsesLine>>(
          valueListenable: widget.catalog.lines,
          builder: (context, lines, _) {
            final location = widget.catalog.location;
            final me = lines.where((l) => l.id == widget.sessionId).firstOrNull;
            final members = sharedLines(location, widget.sessionId, lines);
            final candidates = [
              for (final l in lines)
                if (l.id != widget.sessionId && !members.contains(l)) l,
            ];
            final plan = _plan;
            final lineCount = {widget.sessionId, ...members.map((m) => m.id), ..._selected}.length;

            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(20, 16, 8, 4),
                  child: Row(
                    children: [
                      const Expanded(
                        child: Text(
                          'Compartir respuestas rápidas',
                          style: TextStyle(color: white, fontSize: 18, fontWeight: FontWeight.bold),
                        ),
                      ),
                      IconButton(
                        onPressed: _busy ? null : () => Navigator.pop(context),
                        icon: const Icon(Icons.close, color: lightText),
                        tooltip: 'Cerrar',
                      ),
                    ],
                  ),
                ),
                Flexible(
                  child: ListView(
                    shrinkWrap: true,
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 12),
                    children: [
                      const Text(
                        'Las líneas que comparten usan las mismas respuestas: lo que cambies '
                        'en una se ve en todas al instante. Puedes dejar de compartir cuando '
                        'quieras y cada línea se queda con una copia.',
                        style: TextStyle(color: lightText, fontSize: 13, height: 1.4),
                      ),
                      if (members.isNotEmpty) ...[
                        const _SectionTitle('Comparte con'),
                        for (final m in members)
                          _LineRow(
                            name: m.name,
                            trailing: TextButton(
                              onPressed: _busy ? null : () => _unshare(m),
                              child: const Text('Dejar de compartir', style: TextStyle(color: lightText)),
                            ),
                          ),
                        if (me != null)
                          Align(
                            alignment: Alignment.centerLeft,
                            child: TextButton.icon(
                              onPressed: _busy ? null : () => _unshare(me),
                              icon: const Icon(Icons.link_off, size: 16, color: lightText),
                              label: Text(
                                'Que «${me.name}» deje de compartir',
                                style: const TextStyle(color: lightText),
                              ),
                            ),
                          ),
                      ],
                      if (candidates.isNotEmpty) ...[
                        _SectionTitle(members.isEmpty ? 'Compartir con' : 'Agregar líneas'),
                        for (final c in candidates)
                          CheckboxListTile(
                            contentPadding: EdgeInsets.zero,
                            controlAffinity: ListTileControlAffinity.leading,
                            activeColor: primaryAqua,
                            value: _selected.contains(c.id),
                            // v1: una línea que ya comparte con otras primero
                            // tiene que dejar de compartir allá.
                            onChanged: _busy || c.catalogId != null ? null : (v) => _toggle(c.id, v == true),
                            title: Text(c.name, style: const TextStyle(color: white)),
                            subtitle: c.catalogId != null
                                ? const Text(
                                    'Ya comparte con otras líneas: deja de compartir allá primero.',
                                    style: TextStyle(color: lightText, fontSize: 12),
                                  )
                                : null,
                          ),
                      ],
                      if (plan != null) ...[
                        const SizedBox(height: 8),
                        _PlanCard(
                          lines: sharePlanSummary(plan, _nameOf, lineCount),
                          outdatedDevices: plan.outdatedDevices,
                        ),
                      ],
                      if (_error != null) ...[
                        const SizedBox(height: 12),
                        Text(_error!, style: TextStyle(color: Colors.red.shade300, fontSize: 13)),
                      ],
                    ],
                  ),
                ),
                if (candidates.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.fromLTRB(20, 0, 20, 16),
                    child: ElevatedButton(
                      style: ElevatedButton.styleFrom(
                        backgroundColor: primaryAqua,
                        foregroundColor: darkBg,
                        padding: const EdgeInsets.symmetric(vertical: 14),
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
                      ),
                      onPressed: _busy || _selected.isEmpty ? null : (plan == null ? _preview : _share),
                      child: _busy
                          ? const SizedBox(
                              width: 18,
                              height: 18,
                              child: CircularProgressIndicator(strokeWidth: 2, color: darkBg),
                            )
                          : Text(
                              plan == null ? 'Revisar' : 'Compartir',
                              style: const TextStyle(fontWeight: FontWeight.w700),
                            ),
                    ),
                  ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _SectionTitle extends StatelessWidget {
  const _SectionTitle(this.text);
  final String text;

  @override
  Widget build(BuildContext context) => Padding(
        padding: const EdgeInsets.only(top: 20, bottom: 4),
        child: Text(text, style: const TextStyle(color: white, fontWeight: FontWeight.w600)),
      );
}

class _LineRow extends StatelessWidget {
  const _LineRow({required this.name, required this.trailing});
  final String name;
  final Widget trailing;

  @override
  Widget build(BuildContext context) => Row(
        children: [
          const Icon(Icons.link, size: 18, color: primaryAqua),
          const SizedBox(width: 10),
          Expanded(child: Text(name, style: const TextStyle(color: white))),
          trailing,
        ],
      );
}

class _PlanCard extends StatelessWidget {
  const _PlanCard({required this.lines, required this.outdatedDevices});
  final List<String> lines;
  final int outdatedDevices;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: primaryAqua.withValues(alpha: 0.06),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: primaryAqua.withValues(alpha: 0.2)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          for (final l in lines)
            Padding(
              padding: const EdgeInsets.only(bottom: 6),
              child: Text(l, style: const TextStyle(color: lightText, fontSize: 13, height: 1.4)),
            ),
          if (outdatedDevices > 0)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Icon(Icons.warning_amber_rounded, size: 16, color: Colors.orangeAccent),
                  const SizedBox(width: 6),
                  Expanded(
                    child: Text(
                      outdatedDevices == 1
                          ? '1 dispositivo del equipo usa una versión anterior de WhatHero: no verá '
                              'estas respuestas hasta actualizar la app.'
                          : '$outdatedDevices dispositivos del equipo usan una versión anterior de '
                              'WhatHero: no verán estas respuestas hasta actualizar la app.',
                      style: const TextStyle(color: Colors.orangeAccent, fontSize: 13, height: 1.4),
                    ),
                  ),
                ],
              ),
            ),
        ],
      ),
    );
  }
}
