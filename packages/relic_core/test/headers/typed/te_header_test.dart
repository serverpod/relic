import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

void main() {
  group('Given a TE value with a quoted parameter,', () {
    test('when parsing a comma in quotes, '
        'then it stays in its element.', () {
      final header = TEHeader.parse(['gzip;p="a,b";q=0.5, deflate']);

      expect(header.encodings, [TeQuality('gzip', 0.5), TeQuality('deflate')]);
    });

    test('when parsing a semicolon in quotes, '
        'then only the q outside the quotes is the quality.', () {
      final header = TEHeader.parse(['gzip;p="a;q=0.1";q=0.5']);

      expect(header.encodings, [TeQuality('gzip', 0.5)]);
    });

    test('when parsing an escaped quote before a comma, '
        'then the comma stays in its element.', () {
      final header = TEHeader.parse([r'gzip;p="a\",b";q=0.5']);

      expect(header.encodings, [TeQuality('gzip', 0.5)]);
    });

    test('when parsing an unterminated quoted string, '
        'then a FormatException is thrown.', () {
      expect(
        () => TEHeader.parse(['gzip;p="a, deflate']),
        throwsFormatException,
      );
    });
  });
}
