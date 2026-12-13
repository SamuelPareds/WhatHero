import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:crm_whatsapp/features/chat/customer_edits.dart';

// Ediciones del cliente que la API oficial no muestra: Meta avisa que editó,
// pero no cuál ni qué. La línea va por tiempo, como el cambio de número.
void main() {
  final base = DateTime(2026, 12, 12, 10, 30);
  DateTime at(int minutes) => base.add(Duration(minutes: minutes));

  group('parseCustomerEdits', () {
    test('ordena de la más vieja a la más nueva e ignora entradas rotas', () {
      final parsed = parseCustomerEdits([
        {'id': 'b', 'at': Timestamp.fromDate(at(10)), 'preview': 'Mejor el jueves'},
        {'id': 'sin fecha'},
        'basura',
        {'id': 'a', 'at': Timestamp.fromDate(at(5)), 'from': Timestamp.fromDate(at(1)), 'to': Timestamp.fromDate(at(3))},
      ]);
      expect(parsed.map((e) => e.at), [at(5), at(10)]);
      expect(parsed.first.from, at(1));
      expect(parsed.last.preview, 'Mejor el jueves');
    });

    test('sin campo no hay ediciones', () {
      expect(parseCustomerEdits(null), isEmpty);
    });
  });

  group('dónde va la línea', () {
    final edit = CustomerEdit(at(5));

    test('entre el mensaje anterior y el siguiente a la edición', () {
      expect(customerEditsBetween(at(0), at(10), [edit]), [edit]);
    });

    test('dos mensajes del mismo lado no la llevan', () {
      expect(customerEditsBetween(at(0), at(4), [edit]), isEmpty);
      expect(customerEditsBetween(at(6), at(10), [edit]), isEmpty);
    });

    test('una edición posterior al último mensaje va debajo de él, una sola vez', () {
      expect(customerEditsAfter(at(4), [edit]), [edit]);
      expect(customerEditsAfter(at(5), [edit]), isEmpty);
      // Y no se repite entre dos mensajes anteriores a ella.
      expect(customerEditsBetween(at(0), at(4), [edit]), isEmpty);
    });
  });

  group('el texto de la línea', () {
    test('con el mensaje deducido lo cita y avisa que lo que se ve es el original', () {
      expect(
        customerEditLabel(CustomerEdit(at(5), preview: 'Nos vemos el martes')),
        'El cliente editó «Nos vemos el martes» · ves el texto original',
      );
    });

    test('con varios candidatos dice entre qué horas', () {
      expect(
        customerEditLabel(CustomerEdit(at(20), from: at(1), to: at(14))),
        'El cliente editó uno de sus mensajes de 10:31 a 10:44 · la API oficial no muestra el cambio',
      );
    });

    test('sin candidatos no inventa nada', () {
      expect(
        customerEditLabel(CustomerEdit(at(5))),
        'El cliente editó un mensaje · la API oficial no muestra el cambio',
      );
    });
  });
}
