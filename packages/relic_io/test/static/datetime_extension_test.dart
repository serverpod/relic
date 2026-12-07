import 'package:relic_io/relic_io.dart';
import 'package:test/test.dart';

void main() {
  test('Given a UTC time with a fraction of a second, '
      'when truncated to seconds, '
      'then the result is the same UTC second.', () {
    final time = DateTime.utc(2026, 1, 2, 3, 4, 5, 450, 123);

    expect(time.toSecondResolution, DateTime.utc(2026, 1, 2, 3, 4, 5));
  });

  test('Given a time before 1970 with a fraction of a second, '
      'when truncated to seconds, '
      'then it rounds down to the earlier second.', () {
    final time = DateTime.fromMicrosecondsSinceEpoch(-1000500, isUtc: true);

    expect(
      time.toSecondResolution,
      DateTime.fromMicrosecondsSinceEpoch(-2000000, isUtc: true),
    );
  });
}
