import 'package:test/test.dart';
import 'package:remote_controler_mobile/services/control_target.dart';

void main() {
  test('La confirmación pertenece a un PC, una generación y un canal vivo', () {
    final session = Object();
    final target = ControlTarget('A', 1, session);
    expect(target.matches('A', 1, session), isTrue);
    expect(target.matches('B', 1, session), isFalse);
    expect(target.matches('A', 2, session), isFalse);
    expect(target.matches('A', 1, null), isFalse);
    expect(target.matches('A', 1, Object()), isFalse);
    expect(const ControlTarget('A', 1, null).matches('A', 1, null), isFalse);
  });
}
