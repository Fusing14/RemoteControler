enum ToggleResult { accepted, failed, obsolete, ignored }

/// MEDIA/PLAY_PAUSE confirma la entrega; el Host no informa del estado audible.
class PlaybackToggle {
  Object? _pending;
  bool pendingFor(Object? session) =>
      session != null && identical(session, _pending);

  Future<ToggleResult> request(Object session, bool Function() current,
      Future<bool> Function() send, void Function() changed) async {
    if (!current() || pendingFor(session)) return ToggleResult.ignored;
    _pending = session;
    changed();
    try {
      final accepted = await send();
      if (!current()) return ToggleResult.obsolete;
      return accepted ? ToggleResult.accepted : ToggleResult.failed;
    } catch (_) {
      return current() ? ToggleResult.failed : ToggleResult.obsolete;
    } finally {
      if (pendingFor(session)) {
        _pending = null;
        changed();
      }
    }
  }
}

Future<void> confirmPowerAction<T>(
  Future<T?> Function() select,
  Future<bool?> Function(T) confirm,
  bool Function() current,
  Future<void> Function(T) send,
) async {
  final action = await select();
  if (action == null || !current()) return;
  if (await confirm(action) != true || !current()) return;
  await send(action);
}
