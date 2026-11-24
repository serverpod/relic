import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

double? qualityOf(String value) =>
    AcceptLanguageHeader.parse([value]).languages.single.quality;

void main() {
  test('Given a q of 0, when parsed, then the quality is 0.0', () {
    expect(qualityOf('en;q=0'), 0.0);
  });

  test('Given a q of 1, when parsed, then the quality is 1.0', () {
    expect(qualityOf('en;q=1'), 1.0);
  });

  test('Given a q of 0.123, when parsed, then the quality is 0.123', () {
    expect(qualityOf('en;q=0.123'), 0.123);
  });

  test('Given a q of 1.000, when parsed, then the quality is 1.0', () {
    expect(qualityOf('en;q=1.000'), 1.0);
  });

  test('Given a q of 0., when parsed, then the quality is 0.0', () {
    expect(qualityOf('en;q=0.'), 0.0);
  });

  test('Given no q, when parsed, then the quality is 1.0', () {
    expect(qualityOf('en'), 1.0);
  });

  test('Given a malformed q, when parsed, then the quality is 1.0', () {
    expect(qualityOf('en;q=abc'), 1.0);
  });

  test('Given a q above 1, when parsed, then the quality is 1.0', () {
    expect(qualityOf('en;q=1.001'), 1.0);
  });

  test('Given a q with four fractional digits, when parsed, '
      'then the quality is the double it spells', () {
    expect(qualityOf('en;q=0.1234'), 0.1234);
  });

  test('Given a q outside the qvalue grammar that is a whole number of '
      'thousandths, when parsed, then the quality is that value', () {
    expect(qualityOf('en;q=0.5000'), 0.5);
  });

  test('Given a q of -0, when parsed, then the quality is negative zero', () {
    expect(qualityOf('en;q=-0')!.isNegative, isTrue);
  });

  test('Given a parsed and a constructed language with the same weight, '
      'when compared, then they are equal with equal hash codes', () {
    final parsed = AcceptLanguageHeader.parse(['en;q=0.5']).languages.single;
    const built = LanguageQuality('en', 0.5);
    expect(parsed, built);
    expect(parsed.hashCode, built.hashCode);
  });

  test('Given a language in upper case, when parsed, '
      'then the language is the lower-case text', () {
    final parsed = AcceptLanguageHeader.parse(['EN-US;q=0.5']).languages;
    expect(parsed.single.language, 'en-us');
  });

  test('Given several languages, when parsed, '
      'then each language is the text of its element', () {
    final parsed = AcceptLanguageHeader.parse(['da, en-GB;q=0.8 , fr']);
    expect(parsed.languages.map((l) => l.language), ['da', 'en-gb', 'fr']);
  });

  test('Given an empty language, when parsed, then it throws', () {
    expect(() => AcceptLanguageHeader.parse([';q=0.5']), throwsFormatException);
  });
}
