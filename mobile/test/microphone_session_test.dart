import 'dart:async';
import 'package:test/test.dart';
import '../lib/services/microphone_session.dart';

void main() {
  late MicrophoneSession mic;
  late StreamController<String> chunks;
  late Completer<bool> permission;
  late Completer<int> recorder;
  late bool valid, failSend;
  late int starts, stops;
  late List<String> sent;
  Future<void> start() => mic.start(
        permission: () => permission.future,
        startNative: () {
          starts++;
          return recorder.future;
        },
        valid: () => valid,
        chunks: chunks.stream,
        send: (data, rate, current) async {
          if (failSend) throw StateError('fixture');
          if (current()) sent.add(data);
        },
      );
  Future<void> tick() => Future<void>.delayed(Duration.zero);
  setUp(() {
    valid = true;
    failSend = false;
    starts = stops = 0;
    sent = [];
    permission = Completer();
    recorder = Completer();
    chunks = StreamController.broadcast(sync: true);
    mic = MicrophoneSession(() async {
      stops++;
    }, (_, __) {});
  });
  tearDown(() async {
    await mic.stop();
    await chunks.close();
  });
  test('MIC-01/03: esperar permiso y primer bloque, una sola captura',
      () async {
    final active = start();
    await start();
    expect(starts, 0);
    permission.complete(true);
    await tick();
    expect(mic.phase, MicPhase.starting);
    expect(starts, 1);
    recorder.complete(48000);
    await active;
    chunks.add('fixture');
    expect(sent, ['fixture']);
  });
  test('MIC-02: denegación', () async {
    permission.complete(false);
    await start();
    expect(starts, 0);
    expect(mic.phase, MicPhase.error);
  });
  test('MIC-04: permiso tardío', () async {
    final active = start();
    await mic.stop();
    permission.complete(true);
    await active;
    expect(starts, 0);
    expect(mic.phase, MicPhase.idle);
  });
  test('MIC-05: inicio cancelado', () async {
    permission.complete(true);
    final active = start();
    await tick();
    await mic.stop();
    recorder.complete(48000);
    await active;
    expect(mic.phase, MicPhase.idle);
    expect(chunks.hasListener, false);
  });
  test('MIC-06: fallo nativo', () async {
    permission.complete(true);
    recorder.complete(0);
    await start();
    expect(mic.phase, MicPhase.error);
    expect(chunks.hasListener, false);
  });
  for (final cause in [
    'segundo plano',
    'desconexión',
    'cambio de PC',
    'destrucción'
  ]) {
    test('MIC-07 a MIC-14: invalidación por $cause', () async {
      permission.complete(true);
      recorder.complete(48000);
      await start();
      valid = false;
      chunks.add('viejo');
      await Future.wait([mic.stop(), mic.stop()]);
      valid = true;
      chunks.add('tardío');
      expect(sent, isEmpty);
      expect(mic.phase, MicPhase.idle);
      expect(stops, 1);
      expect(starts, 1);
    });
  }
  test('Reposo durante captura detiene audio y despertar exige una pulsación',
      () async {
    permission.complete(true);
    recorder.complete(48000);
    await start();
    expect(mic.phase, MicPhase.capturing);
    await mic.setStandby(true);
    chunks.add('tardío');
    await start();
    await mic.setStandby(false);
    await tick();
    expect(starts, 1);
    expect(stops, 1);
    expect(sent, isEmpty);
    expect(mic.phase, MicPhase.idle);
    await start();
    expect(starts, 2);
  });
  test('Reposo invalida una autorización pendiente incluso tras despertar',
      () async {
    final active = start();
    await mic.setStandby(true);
    await mic.setStandby(false);
    permission.complete(true);
    await active;
    expect(starts, 0);
    expect(mic.phase, MicPhase.idle);
  });
  test('MIC-15: fallo de envío detiene el recurso', () async {
    permission.complete(true);
    recorder.complete(48000);
    await start();
    failSend = true;
    chunks.add('fixture');
    await tick();
    expect(stops, 1);
    expect(mic.phase, MicPhase.error);
    expect(chunks.hasListener, false);
  });
}
