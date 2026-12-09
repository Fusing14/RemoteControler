import 'dart:async';
import 'dart:io';

import 'package:test/test.dart';
import 'package:web_socket_channel/web_socket_channel.dart';

import 'package:remote_controler_mobile/crypto/key_manager.dart';
import 'package:remote_controler_mobile/protocol/envelope_builder.dart';
import 'package:remote_controler_mobile/transport/control_client.dart';

class _InMemorySecureStorage implements SecureStorageAdapter {
  final Map<String, String> _store = {};
  @override
  Future<void> write(String key, String value) async => _store[key] = value;
  @override
  Future<String?> read(String key) async => _store[key];
  @override
  Future<void> delete(String key) async => _store.remove(key);
}

class _FakeWebSocketChannel implements WebSocketChannel {
  final StreamController<dynamic> incoming =
      StreamController<dynamic>.broadcast();
  final List<dynamic> outgoing = <dynamic>[];
  late final _FakeWebSocketSink _sink = _FakeWebSocketSink(outgoing);

  @override
  Stream<dynamic> get stream => incoming.stream;

  @override
  WebSocketSink get sink => _sink;

  @override
  int? get closeCode => null;

  @override
  String? get closeReason => null;

  @override
  String? get protocol => null;

  @override
  Future<void> get ready => Future<void>.value();

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

class _FakeWebSocketSink implements WebSocketSink {
  final List<dynamic> outgoing;
  bool closed = false;

  _FakeWebSocketSink(this.outgoing);

  @override
  void add(dynamic data) => outgoing.add(data);

  @override
  void addError(Object error, [StackTrace? stackTrace]) {}

  @override
  Future<dynamic> addStream(Stream<dynamic> stream) async {
    await for (final item in stream) {
      outgoing.add(item);
    }
  }

  @override
  Future<void> close([int? closeCode, String? closeReason]) async {
    closed = true;
  }

  @override
  Future<void> get done => Future<void>.value();
}

void main() {
  group('RemoteControlClient - Auto-descubrimiento de puertos de respaldo', () {
    const validFingerprint =
        '0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef';

    test('Genera candidatos ordenados 8443 -> 8444..8447 sin duplicados', () {
      final list = RemoteControlClient.buildCandidateEndpoints(
        '100.85.12.34:8443',
      );
      expect(
        list,
        equals([
          '100.85.12.34:8443',
          '100.85.12.34:8444',
          '100.85.12.34:8445',
          '100.85.12.34:8446',
          '100.85.12.34:8447',
        ]),
      );

      // Prioriza último puerto funcional en el mismo host Zero-Trust
      final prioritized = RemoteControlClient.buildCandidateEndpoints(
        '100.85.12.34:8443',
        lastWorkingEndpoint: '100.85.12.34:8445',
      );
      expect(prioritized.first, equals('100.85.12.34:8445'));
      expect(prioritized.contains('100.85.12.34:8443'), isTrue);
      expect(prioritized.length, equals(5));

      // Ignora lastWorkingEndpoint si pertenece a otro host
      final foreignIgnored = RemoteControlClient.buildCandidateEndpoints(
        '100.85.12.34:8443',
        lastWorkingEndpoint: '100.99.99.99:8445',
      );
      expect(foreignIgnored.first, equals('100.85.12.34:8443'));
    });

    test(
      'Salta automáticamente a 8445 cuando 8443 da Connection refused y 8444 timeout, conservando TLS pinning y Ed25519',
      () async {
        final km = KeyManager(storage: _InMemorySecureStorage());
        await km.initialize();
        final builder = EnvelopeBuilder(keyManager: km);
        final attemptedUris = <String>[];
        final endpointUpdates = <String>[];
        final fakeChannel = _FakeWebSocketChannel();

        final client = RemoteControlClient(
          hostEndpoint: '100.85.12.34:8443',
          envelopeBuilder: builder,
          pinnedCertFingerprint: validFingerprint,
          primaryConnectTimeout: const Duration(milliseconds: 200),
          fallbackConnectTimeout: const Duration(milliseconds: 200),
          onActiveEndpointChanged: endpointUpdates.add,
          webSocketConnector: (uri, pinnedClient, timeout) async {
            attemptedUris.add(uri.toString());
            expect(pinnedClient, isNotNull);
            if (uri.port == 8443) {
              throw const SocketException('Connection refused');
            }
            if (uri.port == 8444) {
              throw TimeoutException('Timed out');
            }
            if (uri.port == 8445) {
              return fakeChannel;
            }
            throw const SocketException('Unreachable');
          },
        );

        await client.connect();

        expect(client.isConnected, isTrue);
        expect(client.activeEndpoint, equals('100.85.12.34:8445'));
        expect(
          client.buildWebSocketUri().toString(),
          equals('wss://100.85.12.34:8445/ws/control'),
        );
        expect(endpointUpdates, equals(['100.85.12.34:8445']));
        expect(
          attemptedUris,
          equals([
            'wss://100.85.12.34:8443/ws/control',
            'wss://100.85.12.34:8444/ws/control',
            'wss://100.85.12.34:8445/ws/control',
          ]),
        );

        client.dispose();
        await fakeChannel.incoming.close();
      },
    );

    test(
      'Rechazo TLS Pinning (HandshakeException) en 8443 NO salta a puertos de respaldo',
      () async {
        final km = KeyManager(storage: _InMemorySecureStorage());
        await km.initialize();
        final builder = EnvelopeBuilder(keyManager: km);
        final attemptedUris = <String>[];

        final client = RemoteControlClient(
          hostEndpoint: '100.85.12.34:8443',
          envelopeBuilder: builder,
          pinnedCertFingerprint: validFingerprint,
          webSocketConnector: (uri, pinnedClient, timeout) async {
            attemptedUris.add(uri.toString());
            throw const HandshakeException('Certificate pinning mismatch');
          },
        );

        await client.connect();

        expect(client.isConnected, isFalse);
        expect(attemptedUris, equals(['wss://100.85.12.34:8443/ws/control']));
        expect(client.lastConnectionError, contains('Pinning SHA-256'));

        client.dispose();
      },
    );
  });
}
