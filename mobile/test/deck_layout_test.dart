import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_controler_mobile/ui/widgets/deck/deck_tools_grid.dart';
import 'package:remote_controler_mobile/ui/widgets/deck/deck_media_controls.dart';

void main() {
  testWidgets('Mando y herramientas conservan destinos distintos',
      (tester) async {
    void idle() {}
    var opened = false;
    Widget grid(bool mando) => MaterialApp(
        home: Scaffold(
            body: SingleChildScrollView(
                child: DeckToolsGrid(
                    integrations: mando,
                    isLandscape: false,
                    gridColumns: 2,
                    gridAspectRatio: 1.2,
                    onOpenInputPad: () => opened = true,
                    onOpenAudioMixer: idle,
                    onOpenSystemMonitor: idle,
                    onOpenSpotify: idle,
                    onOpenDiscord: idle,
                    onOpenApps: idle))));
    await tester.pumpWidget(grid(true));
    for (final name in ['Spotify', 'Discord', 'Favoritos y aplicaciones']) {
      expect(find.text(name), findsOneWidget);
    }
    await tester.pumpWidget(grid(false));
    await tester.tap(find.text('Trackpad y Teclado'));
    await tester.pumpAndSettle();
    expect(opened, isTrue);
    expect(find.text('Mezclador Audio'), findsOneWidget);
    expect(find.text('Monitor PC'), findsOneWidget);
  });

  testWidgets('Una petición de play no proclama un estado de reproducción',
      (tester) async {
    Future<void> idle() async {}
    Widget media(bool pending) => MaterialApp(
        home: Scaffold(
            body: DeckMediaControls(
                isLandscape: false,
                pending: pending,
                onPrevious: idle,
                onPlayPause: idle,
                onNext: idle,
                onMute: idle,
                onVolumeUp: idle,
                onVolumeDown: idle)));
    await tester.pumpWidget(media(false));
    expect(find.text('Play / pausa'), findsOneWidget);
    await tester.pumpWidget(media(true));
    expect(find.text('Enviando…'), findsOneWidget);
    expect(find.text('Pausar'), findsNothing);
    expect(find.text('Reanudar'), findsNothing);
  });
}
