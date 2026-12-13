import 'package:cloud_firestore/cloud_firestore.dart';

/// Una edición del cliente que la API oficial de WhatsApp no muestra: una
/// entrada de `customer_edits` en el doc del chat, que escribe el backend.
///
/// En un número Cloud API normal, Meta avisa que el cliente editó un mensaje
/// pero no dice cuál ni el texto nuevo. El backend deduce cuál fue cuando en
/// los 15 minutos previos hubo uno solo editable ([preview]); si hubo varios,
/// sólo sabe entre qué horas ([from], [to]). Ver CLAUDE.md, "Ediciones y
/// borrados".
class CustomerEdit {
  final DateTime at;
  final String? preview;
  final DateTime? from;
  final DateTime? to;

  const CustomerEdit(this.at, {this.preview, this.from, this.to});
}

/// Lee `customer_edits`, de la más vieja a la más nueva. Ignora entradas rotas.
List<CustomerEdit> parseCustomerEdits(Object? raw) {
  if (raw is! List) return const [];
  DateTime? time(Object? v) => v is Timestamp ? v.toDate() : null;
  final edits = <CustomerEdit>[
    for (final entry in raw)
      if (entry is Map && entry['at'] is Timestamp)
        CustomerEdit(
          (entry['at'] as Timestamp).toDate(),
          preview: entry['preview'] is String && (entry['preview'] as String).isNotEmpty
              ? entry['preview'] as String
              : null,
          from: time(entry['from']),
          to: time(entry['to']),
        ),
  ];
  edits.sort((a, b) => a.at.compareTo(b.at));
  return edits;
}

/// Las ediciones que caen entre dos entradas contiguas del chat. Van por
/// tiempo, como el cambio de número: no son mensajes y no agregan elementos a
/// la lista.
List<CustomerEdit> customerEditsBetween(DateTime older, DateTime newer, List<CustomerEdit> edits) => [
      for (final edit in edits)
        if (older.isBefore(edit.at) && !newer.isBefore(edit.at)) edit,
    ];

/// Las que llegaron después del mensaje más nuevo: se pintan debajo de él.
List<CustomerEdit> customerEditsAfter(DateTime newest, List<CustomerEdit> edits) => [
      for (final edit in edits)
        if (newest.isBefore(edit.at)) edit,
    ];

String _hhmm(DateTime t) =>
    '${t.hour.toString().padLeft(2, '0')}:${t.minute.toString().padLeft(2, '0')}';

/// El texto de la línea en la conversación. Con el mensaje deducido dice que lo
/// que se ve es el original: el operador no debe creer que ya es lo nuevo.
String customerEditLabel(CustomerEdit edit) {
  if (edit.preview != null) {
    return 'El cliente editó «${edit.preview}» · ves el texto original';
  }
  final from = edit.from;
  final to = edit.to;
  if (from != null && to != null) {
    return 'El cliente editó uno de sus mensajes de ${_hhmm(from)} a ${_hhmm(to)} · '
        'la API oficial no muestra el cambio';
  }
  return 'El cliente editó un mensaje · la API oficial no muestra el cambio';
}
