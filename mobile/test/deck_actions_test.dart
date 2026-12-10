import 'dart:async';
import 'package:test/test.dart';
import 'package:remote_controler_mobile/services/deck_actions.dart';

void main() {
  test('PLAY: acuse, doble pulsación y liberación del estado pendiente',
      () async {
    final toggle = PlaybackToggle(),
        session = Object(),
        reply = Completer<bool>();
    var sends = 0;
    Future<bool> send() {
      sends++;
      return reply.future;
    }

    final first = toggle.request(session, () => true, send, () {});
    expect(toggle.pendingFor(session), isTrue);
    expect(await toggle.request(session, () => true, send, () {}),
        ToggleResult.ignored);
    reply.complete(true);
    expect(await first, ToggleResult.accepted);
    expect(sends, 1);
    expect(toggle.pendingFor(session), isFalse);
  });
  test('PLAY: rechazo, timeout y confirmación de una sesión anterior',
      () async {
    final toggle = PlaybackToggle(), session = Object();
    expect(await toggle.request(session, () => true, () async => false, () {}),
        ToggleResult.failed);
    expect(
        await toggle.request(session, () => true,
            () async => throw TimeoutException('fixture'), () {}),
        ToggleResult.failed);
    var valid = true;
    final reply = Completer<bool>();
    final first =
        toggle.request(session, () => valid, () => reply.future, () {});
    valid = false;
    reply.complete(true);
    expect(await first, ToggleResult.obsolete);
  });
  for (final scenario in [
    'envío',
    'cancelación',
    'cambio de PC',
    'desconexión',
    'cerrar hoja'
  ]) {
    test('PWR: $scenario', () async {
      var valid = true;
      final sent = <String>[];
      await confirmPowerAction<String>(
          () async => scenario == 'cerrar hoja' ? null : 'PC A',
          (target) async {
        expect(target, 'PC A');
        valid = scenario != 'cambio de PC' && scenario != 'desconexión';
        return scenario != 'cancelación';
      }, () => valid, (target) async => sent.add(target));
      expect(sent, scenario == 'envío' ? ['PC A'] : isEmpty);
    });
  }
}
