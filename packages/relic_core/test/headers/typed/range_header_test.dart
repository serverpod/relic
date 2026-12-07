import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

void main() {
  group('Range construction', () {
    group('Given a range with start greater than end,', () {
      test('when constructed, '
          'then it is accepted; the consumer decides satisfiability.', () {
        final range = Range(start: 100, end: 50);

        expect(range.start, equals(100));
        expect(range.end, equals(50));
      });
    });

    group('Given a range with start equal to end,', () {
      test('when constructed, '
          'then it is accepted.', () {
        expect(Range(start: 5, end: 5).start, equals(5));
      });
    });

    group('Given an open-ended or suffix range,', () {
      test('when constructed, '
          'then it is accepted.', () {
        expect(Range(start: 100).end, isNull);
        expect(Range(end: 500).start, isNull);
      });
    });
  });

  group('RangeHeader.parse,', () {
    group('Given an inverted byte range,', () {
      test('when parsed, '
          'then the bounds are preserved (not rejected).', () {
        final header = RangeHeader.parse('bytes=100-50');

        expect(header.ranges.single.start, equals(100));
        expect(header.ranges.single.end, equals(50));
      });
    });

    test('Given a trailing comma after a range, '
        'when parsed, '
        'then the empty element is skipped.', () {
      final header = RangeHeader.parse('bytes=0-4,');

      expect(header.ranges.single.start, equals(0));
      expect(header.ranges.single.end, equals(4));
    });

    test('Given an empty element between two ranges, '
        'when parsed, '
        'then both ranges are kept in order.', () {
      final header = RangeHeader.parse('bytes=0-1, ,3-4');

      expect(header.ranges, hasLength(2));
      expect(header.ranges[0].start, equals(0));
      expect(header.ranges[0].end, equals(1));
      expect(header.ranges[1].start, equals(3));
      expect(header.ranges[1].end, equals(4));
    });

    test('Given only empty elements, '
        'when parsed, '
        'then a FormatException is thrown.', () {
      expect(
        () => RangeHeader.parse('bytes= , ,'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'Invalid range',
          ),
        ),
      );
    });

    test('Given a first position too large for an int, '
        'when parsed, '
        'then a FormatException is thrown.', () {
      expect(
        () => RangeHeader.parse('bytes=99999999999999999999-5'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'Range position too large',
          ),
        ),
      );
    });

    test('Given a last position too large for an int, '
        'when parsed, '
        'then a FormatException is thrown.', () {
      expect(
        () => RangeHeader.parse('bytes=0-99999999999999999999'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'Range position too large',
          ),
        ),
      );
    });

    test('Given a first position of 18 digits, '
        'when parsed, '
        'then the position is kept.', () {
      final header = RangeHeader.parse('bytes=999999999999999999-');

      expect(header.ranges.single.start, equals(999999999999999999));
    });

    test('Given a first position of 20 letters, '
        'when parsed, '
        'then a FormatException for an invalid range is thrown.', () {
      expect(
        () => RangeHeader.parse('bytes=abcdefghijklmnopqrst-5'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'Invalid range',
          ),
        ),
      );
    });

    test('Given a first position of 19 digits, '
        'when parsed, '
        'then a FormatException is thrown.', () {
      expect(
        () => RangeHeader.parse('bytes=1000000000000000000-'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'Range position too large',
          ),
        ),
      );
    });

    test('Given a suffix length too large for an int, '
        'when parsed, '
        'then a FormatException is thrown.', () {
      expect(
        () => RangeHeader.parse('bytes=-99999999999999999999'),
        throwsA(
          isA<FormatException>().having(
            (e) => e.message,
            'message',
            'Range position too large',
          ),
        ),
      );
    });
  });
}
