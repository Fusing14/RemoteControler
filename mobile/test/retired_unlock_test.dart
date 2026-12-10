import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_controler_mobile/ui/widgets/deck/power_sheet.dart';

void main() {
  testWidgets('El deck conserva el bloqueo local del PC', (tester) async {
    await tester.pumpWidget(const MaterialApp(
        home: Scaffold(
      body: PowerSheet(host: 'Estudio'),
    )));
    expect(find.text('Bloquear PC'), findsOneWidget);
    expect(find.text('Desbloquear PC'), findsNothing);
  });
}
