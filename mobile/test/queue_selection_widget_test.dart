import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:remote_controler_mobile/transport/control_client.dart';
import 'package:remote_controler_mobile/ui/screens/spotify_screen.dart';

class _QueueClient implements RemoteControlClient {
  final response = Completer<Map<String, dynamic>>();
  final commands = <Map<String, dynamic>>[];
  @override
  bool isConnected = true;
  @override
  Object sessionIdentity = Object();
  @override
  Stream<DeckConnectionState> get stateStream => const Stream.empty();
  @override
  Future<Map<String, dynamic>> getSpotifyStatus(
          {bool Function()? lyricsVisible}) async =>
      {
        'status': 'SUCCESS',
        'data': {
          'connected': true,
          'configured': true,
          'title': 'Actual',
          'queue': [
            {
              'title': 'Otra pista',
              'artist': 'Fixture',
              'play_uri': 'spotify:track:0123456789ABCDEFGHIJKL'
            }
          ]
        }
      };

  @override
  Future<Map<String, dynamic>> sendCommand(
      {required String commandId,
      required Map<String, dynamic> payload,
      bool Function()? sessionValid,
      Duration timeout = const Duration(seconds: 5)}) async {
    expect(sessionValid?.call(), isTrue);
    expect(commandId, 'SPOTIFY_ACTION');
    commands.add(payload);
    return response.future;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

void main() {
  testWidgets(
      'Dos pulsaciones envían una pista y una respuesta de otra sesión se descarta',
      (tester) async {
    tester.binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
    final client = _QueueClient();
    await tester.binding.setSurfaceSize(const Size(600, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester
        .pumpWidget(MaterialApp(home: SpotifyScreen(controlClient: client)));
    await tester.pump();
    final track = find.text('Otra pista');
    await tester.ensureVisible(track);
    await tester.tap(track);
    await tester.tap(track);
    expect(client.commands, [
      {
        'action': 'play_queue_track',
        'track_uri': 'spotify:track:0123456789ABCDEFGHIJKL'
      }
    ]);
    client.sessionIdentity = Object();
    client.response
        .complete({'status': 'ERROR', 'message': 'Resultado del PC anterior'});
    await tester.pump();
    expect(find.text('Resultado del PC anterior'), findsNothing);
    expect(find.text('Actual'), findsWidgets);
    await tester.pumpWidget(const SizedBox());
  });
}
