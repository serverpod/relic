import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

void main() {
  group('Given a mutable headers collection', () {
    late MutableHeaders mutable;
    setUp(() {
      mutable = MutableHeaders();
      mutable['1'] = ['a'];
      mutable['2'] = ['b'];
      mutable['3'] = ['c'];
    });
    test('when assigning null to a key '
        'then the value disappear', () {
      expect(mutable['1'], isNotNull);
      expect((mutable..remove('1')).toMap(), {
        '2': ['b'],
        '3': ['c'],
      });
    });
    test('when removing a key '
        'then the value is removed', () {
      expect(() => mutable['2'] = null, returnsNormally);
      expect(mutable.toMap(), {
        '1': ['a'],
        '3': ['c'],
      });
    });
    test('when accessing keys '
        'then all keys are returned', () {
      expect(mutable.names.map((n) => n.lower), ['1', '2', '3']);
    });
    test('when clearing '
        'then all values is removed', () {
      expect(() => mutable.clear(), returnsNormally);
      expect(mutable.toMap(), isEmpty);
    });
  });

  test('When assigning a value during Headers.build '
      'then its present in the returned headers collection', () {
    final headers = Headers.build((mh) {
      mh['foo'] = ['bar'];
    });
    expect(headers['foo'], ['bar']);
  });

  test('Given a typed value assigned in Headers.build, '
      'when it is read from the built headers, '
      'then the same object comes back.', () {
    const etag = ETagHeader(value: 'a');

    final headers = Headers.build((mh) => mh.etag = etag);

    expect(headers.etag, same(etag));
  });

  test('Given headers whose typed value was read, '
      'when a transform leaves that header alone, '
      'then the transformed headers return the same object.', () {
    final original = Headers.build(
      (mh) => mh.etag = const ETagHeader(value: 'a'),
    );
    final etag = original.etag;

    final transformed = original.transform((mh) => mh['x-other'] = ['1']);

    expect(transformed.etag, same(etag));
  });

  test('Given headers whose typed value was read, '
      'when a transform assigns another value to that header, '
      'then the original headers return the same object as before.', () {
    final original = Headers.build(
      (mh) => mh.etag = const ETagHeader(value: 'a'),
    );
    final etag = original.etag;

    original.transform((mh) => mh.etag = const ETagHeader(value: 'b'));

    expect(original.etag, same(etag));
  });

  group('Given a header value carrying a line break', () {
    test('when it is assigned, '
        'then it is rejected rather than written verbatim.', () {
      for (final injected in [
        'a\r\nX-Injected: 1',
        'a\nX-Injected: 1',
        'a\rX-Injected: 1',
      ]) {
        expect(
          () => MutableHeaders()['x-reflected'] = [injected],
          throwsFormatException,
          reason:
              'Value ${injected.replaceAll('\r', r'\r').replaceAll('\n', r'\n')} should be rejected',
        );
      }
    });

    test('when an ordinary value is assigned, '
        'then it is accepted.', () {
      expect(
        () => MutableHeaders()['x-reflected'] = ['a plain value', 'another'],
        returnsNormally,
      );
    });
  });

  group('Given a header name that is not a token', () {
    test('when it is assigned, '
        'then it is rejected.', () {
      for (final name in ['bad name', 'bad\r\nname', 'bad:name', '']) {
        expect(
          () => MutableHeaders()[name] = ['x'],
          throwsFormatException,
          reason: 'Name "$name" should be rejected',
        );
      }
    });
  });

  test('Given a typed list header, when an empty list is assigned, '
      'then the header is cleared', () {
    final mutable = MutableHeaders()..via = ['1.1 proxy'];

    mutable.via = [];

    expect(mutable.via, isNull);
    expect(mutable.contains(HeaderName.via), isFalse);
  });

  test('Given a typed set header, when an empty set is assigned, '
      'then the header is cleared', () {
    final mutable = MutableHeaders()..allow = {Method.get};

    mutable.allow = {};

    expect(mutable.allow, isNull);
    expect(mutable.contains(HeaderName.allow), isFalse);
  });
}
