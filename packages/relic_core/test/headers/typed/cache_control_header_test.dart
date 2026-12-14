import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

void main() {
  test('Given a Cache-Control header with two flags and a number, '
      'when it is encoded, '
      'then the value lists them in the order of the encoder.', () {
    final header = CacheControlHeader(
      maxAge: 60,
      privateCache: true,
      noCache: true,
    );

    expect(Headers.cacheControl.encode(header), [
      'no-cache, private, max-age=60',
    ]);
  });

  test('Given a Cache-Control header with every directive but private, '
      'when it is encoded, '
      'then the value holds each directive once.', () {
    final header = CacheControlHeader(
      noCache: true,
      noStore: true,
      mustRevalidate: true,
      proxyRevalidate: true,
      noTransform: true,
      onlyIfCached: true,
      immutable: true,
      mustUnderstand: true,
      publicCache: true,
      maxAge: 1,
      staleWhileRevalidate: 2,
      sMaxAge: 3,
      staleIfError: 4,
      maxStale: 5,
      minFresh: 6,
    );

    expect(Headers.cacheControl.encode(header), [
      'no-cache, no-store, must-revalidate, proxy-revalidate, no-transform, '
          'only-if-cached, immutable, must-understand, public, max-age=1, '
          'stale-while-revalidate=2, s-maxage=3, stale-if-error=4, '
          'max-stale=5, min-fresh=6',
    ]);
  });

  test(
    'Given a Cache-Control header with every directive but public and every number at the smallest int, '
    'when it is encoded, '
    'then the value holds each number in full.',
    () {
      const least = -9223372036854775808;
      final header = CacheControlHeader(
        noCache: true,
        noStore: true,
        mustRevalidate: true,
        proxyRevalidate: true,
        noTransform: true,
        onlyIfCached: true,
        immutable: true,
        mustUnderstand: true,
        privateCache: true,
        maxAge: least,
        staleWhileRevalidate: least,
        sMaxAge: least,
        staleIfError: least,
        maxStale: least,
        minFresh: least,
      );

      expect(Headers.cacheControl.encode(header), [
        'no-cache, no-store, must-revalidate, proxy-revalidate, no-transform, '
            'only-if-cached, immutable, must-understand, private, '
            'max-age=$least, stale-while-revalidate=$least, s-maxage=$least, '
            'stale-if-error=$least, max-stale=$least, min-fresh=$least',
      ]);
    },
  );

  test('Given a long Cache-Control header encoded before a short one, '
      'when the short one is encoded, '
      'then its value holds its own directives alone.', () {
    Headers.cacheControl.encode(
      CacheControlHeader(noStore: true, mustRevalidate: true, maxAge: 3600),
    );

    final short = Headers.cacheControl.encode(
      CacheControlHeader(privateCache: true),
    );

    expect(short, ['private']);
  });

  test('Given a Cache-Control value with a directive name in quotes, '
      'when parsing it, '
      'then only the directives outside the quotes apply.', () {
    final header = CacheControlHeader.parse([
      'private="a, no-store, b", max-age=60',
    ]);

    expect(Headers.cacheControl.encode(header), ['private, max-age=60']);
  });

  test('Given a Cache-Control value with field names in quotes, '
      'when parsing it strictly, '
      'then the field names are not read as directives.', () {
    final header = CacheControlHeader.parseStrict([
      'private="set-cookie, x-foo", max-age=60',
    ]);

    expect(Headers.cacheControl.encode(header), ['private, max-age=60']);
  });

  test('Given a Cache-Control value with an unterminated quoted string, '
      'when parsing it, '
      'then the other directives apply.', () {
    final header = CacheControlHeader.parse(['max-age=60, private="a, b']);

    expect(Headers.cacheControl.encode(header), ['private, max-age=60']);
  });
}
