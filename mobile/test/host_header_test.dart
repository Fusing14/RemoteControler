import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_controler_mobile/transport/control_client.dart';
import 'package:remote_controler_mobile/ui/widgets/deck/deck_header.dart';

void main() {
  testWidgets('Nombre del PC, reconexión y selector accesible', (tester) async {
    var opened = false;
    await tester.pumpWidget(MaterialApp(
        home: Scaffold(
            body: CustomScrollView(slivers: [
      DeckHeaderBar(
          connectionState: DeckConnectionState.reconnecting,
          currentEndpoint: 'Estudio',
          isLandscape: false,
          onOpenHostsManager: () => opened = true,
          onReconnect: () {},
          onMenuActionSelected: (_) {}),
    ]))));
    expect(find.text('Estudio · Reconectando'), findsOneWidget);
    await tester.tap(find.byTooltip('Mis Ordenadores'));
    expect(opened, isTrue);
  });
}
