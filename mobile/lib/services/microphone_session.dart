import 'dart:async';

enum MicPhase { idle, permission, starting, capturing, stopping, error }

/// Una operación pertenece al cliente y al canal que autorizó su inicio.
class MicrophoneSession {
  MicrophoneSession(this.stopNative, this.changed);
  final Future<void> Function() stopNative;
  final void Function(MicPhase phase, String? message) changed;
  MicPhase phase = MicPhase.idle;
  int _epoch = 0;
  StreamSubscription<String>? _sub;
  Future<bool>? _stopping;
  bool _releasePending = false;
  bool _standby = false;

  Future<void> setStandby(bool active) async {
    _standby = active;
    if (active) await stop();
  }

  void _state(MicPhase next, [String? message]) {
    phase = next;
    changed(next, message);
  }

  Future<void> start({
    required Future<bool> Function() permission,
    required Future<int> Function() startNative,
    required bool Function() valid,
    required Stream<String> chunks,
    required Future<void> Function(String, int, bool Function()) send,
  }) async {
    if (_standby ||
        _releasePending ||
        _stopping != null ||
        (phase != MicPhase.idle && phase != MicPhase.error) ||
        !valid()) return;
    final epoch = ++_epoch;
    bool current() => epoch == _epoch && valid();
    _state(MicPhase.permission);
    try {
      final granted = await permission();
      if (epoch != _epoch) return;
      if (!granted || !valid()) {
        _state(
            MicPhase.error,
            granted
                ? 'Inicia la captura de nuevo.'
                : 'Permiso de micrófono denegado.');
        return;
      }
      _state(MicPhase.starting);
      var rate = 0;
      var sending = false;
      void failed() {
        if (epoch == _epoch)
          unawaited(stop(message: 'Transmisión interrumpida.'));
      }

      _releasePending = true;
      _sub = chunks.listen((chunk) async {
        if (!current() || phase != MicPhase.capturing || sending) return;
        sending = true;
        try {
          await send(chunk, rate, current);
        } catch (_) {
          failed();
        } finally {
          sending = false;
        }
      }, onError: (Object _) => failed(), onDone: failed);
      rate = await startNative();
      if (epoch != _epoch) return;
      if (!valid() || rate <= 0) {
        await stop(message: 'No se pudo iniciar el micrófono.');
        return;
      }
      _state(MicPhase.capturing);
    } catch (_) {
      if (epoch == _epoch) await stop(message: 'Micrófono no disponible.');
    }
  }

  Future<bool> stop({String? message}) {
    ++_epoch;
    final pending = _stopping;
    if (pending != null) return pending;
    if (phase == MicPhase.idle && !_releasePending) return Future.value(true);
    _state(MicPhase.stopping);
    final sub = _sub;
    _sub = null;
    return _stopping =
        _release(sub, message).whenComplete(() => _stopping = null);
  }

  Future<bool> _release(
      StreamSubscription<String>? sub, String? message) async {
    try {
      try {
        await stopNative();
      } finally {
        await sub?.cancel();
      }
      _releasePending = false;
      _state(message == null ? MicPhase.idle : MicPhase.error, message);
      return true;
    } catch (_) {
      _releasePending = true;
      _state(
          MicPhase.error, 'No se pudo confirmar la detención del micrófono.');
      return false;
    }
  }
}
