import 'package:test/test.dart';
import 'package:remote_controler_mobile/services/spotify_status_requests.dart';

void main() {
  test('Reposo durante una lectura y despertar sin duplicar la petición', () {
    final reads = SpotifyStatusRequests(), pc = Object();
    reads.update(pc);
    final old = reads.begin()!;
    reads.update(null);
    expect(reads.current(old, null), isFalse);
    expect(reads.begin(), isNull);
    reads.update(pc);
    expect(reads.update(pc), isFalse);
    expect(reads.current(old, pc), isFalse);
    expect(reads.begin(), isNull);
    expect(reads.finish(old), isTrue);
    final fresh = reads.begin()!;
    expect(reads.current(fresh, pc), isTrue);
    expect(reads.finish(fresh), isFalse);
  });
  test(
      'La respuesta del canal anterior se descarta incluso antes del aviso de reconexión',
      () {
    final reads = SpotifyStatusRequests(), a = Object(), b = Object();
    reads.update(a);
    final old = reads.begin()!;
    expect(reads.current(old, b), isFalse);
    reads.update(b);
    expect(reads.finish(old), isTrue);
    final next = reads.begin()!;
    expect(reads.current(next, a), isFalse);
    reads.update(null);
    expect(reads.finish(next), isFalse);
    expect(reads.begin(), isNull);
  });
}
