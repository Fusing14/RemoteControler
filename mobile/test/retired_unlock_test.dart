import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_controler_mobile/ui/widgets/deck/deck_system_grid.dart';

void main() {
  testWidgets('El deck conserva el bloqueo local del PC', (tester) async {
    void idle() {}
    Future<void> idleAsync() async {}
    await tester.pumpWidget(MaterialApp(home: Scaffold(
      body: SingleChildScrollView(child: DeckSystemGrid(
        isLandscape: false, gridColumns: 2, gridAspectRatio: 1.4,
        isMicStreaming: false, onOpenQuickSettings: idle,
        onOpenScreenViewer: idle, onOpenCameraViewer: idle,
        onToggleMic: idle, onLockPc: idleAsync, onSleepPc: idleAsync,
        onRebootPc: idle, onShutdownPc: idle,
      )),
    )));
    expect(find.text('Bloquear PC'), findsOneWidget);
    expect(find.text('Desbloquear PC'), findsNothing);
  });
}
