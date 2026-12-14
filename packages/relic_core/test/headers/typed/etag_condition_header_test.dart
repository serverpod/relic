import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

void main() {
  for (final (name, parse) in [
    ('If-Match', (String value) => IfMatchHeader.parse([value]).etags),
    ('If-None-Match', (String value) => IfNoneMatchHeader.parse([value]).etags),
  ]) {
    test('Given an $name value with commas inside its entity-tags, '
        'when parsing it, '
        'then each entity-tag is kept whole.', () {
      final etags = parse('"a,b", W/"c,d","e"');

      expect(etags, const [
        ETagHeader(value: 'a,b'),
        ETagHeader(value: 'c,d', isWeak: true),
        ETagHeader(value: 'e'),
      ]);
    });

    test('Given an $name value with a backslash at the end of an entity-tag, '
        'when parsing it, '
        'then the backslash does not escape the closing quote.', () {
      final etags = parse(r'"a\", "b"');

      expect(etags, const [ETagHeader(value: r'a\'), ETagHeader(value: 'b')]);
    });

    test('Given an $name value with an unterminated entity-tag, '
        'when parsing it, '
        'then a FormatException is thrown.', () {
      expect(() => parse('"a, "b"'), throwsFormatException);
    });
  }
}
