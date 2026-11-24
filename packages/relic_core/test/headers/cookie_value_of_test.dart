import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

void main() {
  test('Given a parsed Cookie header, when valueOf is called with a present '
      "name, then it returns that cookie's value", () {
    final header = CookieHeader.parse('a=1; session=abc; b=2');
    expect(header.valueOf('session'), 'abc');
  });

  test('Given a parsed Cookie header, when valueOf is called with an absent '
      'name, then it returns null', () {
    final header = CookieHeader.parse('a=1; b=2');
    expect(header.valueOf('session'), isNull);
  });

  test('Given a Cookie header with a duplicate name, when valueOf is called, '
      'then it returns the first value', () {
    final header = CookieHeader.parse('sid=first; sid=second');
    expect(header.valueOf('sid'), 'first');
  });

  test('Given a Cookie header with names differing in case, when valueOf is '
      'called, then the name matches case-sensitively', () {
    final header = CookieHeader.parse('Sid=upper; sid=lower');
    expect(header.valueOf('sid'), 'lower');
  });

  test('Given a Cookie header with a malformed segment of the same name, when '
      'valueOf is called, then the malformed segment is skipped', () {
    final header = CookieHeader.parse('sid=a b; sid=ok');
    expect(header.valueOf('sid'), 'ok');
  });

  test('Given a quoted cookie value, when valueOf is called, '
      'then it returns the value with its quotes', () {
    final header = CookieHeader.parse('sid="abc"');
    expect(header.valueOf('sid'), header.getCookie('sid')!.value);
  });

  test('Given a Cookie header whose cookies were read, when valueOf is called, '
      'then it returns the same value', () {
    final header = CookieHeader.parse('a=1; session=abc');
    expect(header.cookies, hasLength(2));
    expect(header.valueOf('session'), 'abc');
  });

  test('Given a Cookie header built from cookies, when valueOf is called, '
      'then it returns the matching value', () {
    final header = CookieHeader.cookies([Cookie(name: 'sid', value: 'v')]);
    expect(header.valueOf('sid'), 'v');
  });

  test(
    'Given a Cookie header with no valid cookie, when parsed, then it throws',
    () {
      expect(() => CookieHeader.parse('nocookie'), throwsFormatException);
    },
  );
}
