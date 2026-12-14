import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

void main() {
  group('Given an Accept value with a quoted parameter,', () {
    test('when parsing a comma in quotes, '
        'then it stays in its element.', () {
      final header = AcceptHeader.parse([
        'text/html;p="a,b";q=0.5, text/plain',
      ]);

      expect(header.mediaRanges, [
        MediaRange('text', 'html', quality: 0.5),
        MediaRange('text', 'plain'),
      ]);
    });

    test('when parsing a semicolon in quotes, '
        'then only the q outside the quotes is the quality.', () {
      final header = AcceptHeader.parse(['text/html;p="a;q=0.1";q=0.5']);

      expect(header.mediaRanges, [MediaRange('text', 'html', quality: 0.5)]);
    });

    test('when parsing an escaped quote before a comma, '
        'then the comma stays in its element.', () {
      final header = AcceptHeader.parse([r'text/html;p="a\",b";q=0.5']);

      expect(header.mediaRanges, [MediaRange('text', 'html', quality: 0.5)]);
    });

    test('when parsing an unterminated quoted string, '
        'then a FormatException is thrown.', () {
      expect(
        () => AcceptHeader.parse(['text/html;p="a, text/plain']),
        throwsFormatException,
      );
    });
  });
}
