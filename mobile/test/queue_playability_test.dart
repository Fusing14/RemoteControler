import 'package:test/test.dart';
import 'package:remote_controler_mobile/protocol/remote_models.dart';

void main() {
  test('URI de pista validada y compatibilidad con colas antiguas', () {
    const uri = 'spotify:track:0123456789ABCDEFGHIJKL';
    SpotifyQueueItem row(Map<String, dynamic> data) => SpotifyQueueItem.fromMap(
        {'title': 'Fixture', 'track_id': 'same', ...data});
    expect(row({'play_uri': uri}).playUri, uri);
    for (final fields in <Map<String, dynamic>>[
      {},
      {'play_uri': 'https://example.invalid'},
      {'play_uri': 'spotify:episode:0123456789ABCDEFGHIJKL'}
    ]) {
      expect(row(fields).title, 'Fixture');
      expect(row(fields).playUri, isNull);
    }
  });
}
