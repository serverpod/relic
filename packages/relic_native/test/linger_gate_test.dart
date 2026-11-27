import 'package:relic_native/src/linger_gate.dart';
import 'package:test/test.dart';

/// Has [gate] count [lingers] lingers, of which the first [caught] caught
/// a request.
void _record(LingerGate gate, {required int lingers, required int caught}) {
  for (var i = 0; i < lingers; i++) {
    gate.record(caught: i < caught);
  }
}

void main() {
  test('Given a new gate, '
      'when a drain goes idle, '
      'then it lingers.', () {
    final gate = LingerGate();

    expect(gate.admit(), isTrue);
  });

  test('Given a window of lingers of which one in eight caught a request, '
      'when a drain goes idle, '
      'then it does not linger.', () {
    final gate = LingerGate();
    _record(gate, lingers: LingerGate.window, caught: LingerGate.window ~/ 8);

    expect(gate.admit(), isFalse);
  });

  test(
    'Given a window of lingers of which one more than one in eight caught a request, '
    'when a drain goes idle, '
    'then it lingers.',
    () {
      final gate = LingerGate();
      _record(
        gate,
        lingers: LingerGate.window,
        caught: LingerGate.window ~/ 8 + 1,
      );

      expect(gate.admit(), isTrue);
    },
  );

  test('Given lingers that caught nothing, one short of a window, '
      'when a drain goes idle, '
      'then it lingers.', () {
    final gate = LingerGate();
    _record(gate, lingers: LingerGate.window - 1, caught: 0);

    expect(gate.admit(), isTrue);
  });

  test('Given a shut gate, '
      'when as many drains go idle as it samples one of, '
      'then the last of them lingers and no other.', () {
    final gate = LingerGate();
    _record(gate, lingers: LingerGate.window, caught: 0);

    final admitted = [for (var i = 0; i < LingerGate.sample; i++) gate.admit()];

    expect(admitted, [
      for (var i = 0; i < LingerGate.sample - 1; i++) false,
      true,
    ]);
  });

  test('Given a shut gate, '
      'when half of the next window of lingers catch a request, '
      'then it is open.', () {
    final gate = LingerGate();
    _record(gate, lingers: LingerGate.window, caught: 0);

    _record(gate, lingers: LingerGate.window, caught: LingerGate.window ~/ 2);

    expect(gate.open, isTrue);
  });

  test('Given a shut gate, '
      'when one fewer than half of the next window of lingers catch a request, '
      'then it stays shut.', () {
    final gate = LingerGate();
    _record(gate, lingers: LingerGate.window, caught: 0);

    _record(
      gate,
      lingers: LingerGate.window,
      caught: LingerGate.window ~/ 2 - 1,
    );

    expect(gate.open, isFalse);
  });
}
