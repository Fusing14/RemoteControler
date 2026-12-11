import 'package:remote_controler_mobile/services/standby_service.dart';
import 'package:remote_controler_mobile/ui/widgets/standby_wrapper.dart';
import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_controler_mobile/transport/control_client.dart';
import 'package:remote_controler_mobile/ui/screens/spotify_screen.dart';
import 'package:remote_controler_mobile/ui/utils/spotify_route_observer.dart';

class _Client implements RemoteControlClient {
  final changes = StreamController<DeckConnectionState>.broadcast();
  int requests = 0;
  Completer<Map<String, dynamic>>? pending;
  @override
  bool isConnected = true;
  @override
  final Object sessionIdentity = Object();
  @override
  Stream<DeckConnectionState> get stateStream => changes.stream;
  @override
  Future<Map<String, dynamic>> getSpotifyStatus(
      {bool Function()? lyricsVisible}) async {
    if (lyricsVisible?.call() == true) requests++;
    return pending?.future ??
        Future.value({'status': 'ERROR', 'message': 'Fixture'});
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets(
      'Spotify cubierto, desconectado o en segundo plano no pide letras',
      (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final lateReply = Completer<Map<String, dynamic>>();
    final client = _Client()..pending = lateReply;
    final nav = GlobalKey<NavigatorState>();
    await tester.pumpWidget(MaterialApp(
        navigatorKey: nav,
        navigatorObservers: [spotifyRouteObserver],
        home: SpotifyScreen(controlClient: client)));
    await tester.pump();
    expect(client.requests, greaterThan(0));
    StandbyController.notifier.value = const StandbyState(
        enabled: true,
        isStandbyActive: true,
        isSuppressed: false,
        isAppForeground: true);
    final standby = client.requests;
    await tester.pump(const Duration(seconds: 4));
    expect(client.requests, standby);
    client.pending = null;
    StandbyController.notifier.value = StandbyState.initial;
    expect(client.requests, standby);
    lateReply.complete({'status': 'ERROR', 'message': 'Respuesta caducada'});
    await tester.pump();
    expect(client.requests, standby + 1);
    expect(find.text('Respuesta caducada'), findsNothing);
    nav.currentState!
        .push(MaterialPageRoute<void>(builder: (_) => const Scaffold()));
    await tester.pumpAndSettle();
    final hidden = client.requests;
    await tester.pump(const Duration(seconds: 4));
    expect(client.requests, hidden);
    nav.currentState!.pop();
    await tester.pumpAndSettle();
    expect(client.requests, greaterThan(hidden));
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.paused);
    final paused = client.requests;
    await tester.pump(const Duration(seconds: 4));
    expect(client.requests, paused);
    client.isConnected = false;
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    await tester.pump(const Duration(seconds: 4));
    expect(client.requests, paused);
    await tester.pumpWidget(const SizedBox());
    await client.changes.close();
  });
}
