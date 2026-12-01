import 'dart:convert';
import 'dart:typed_data';

import 'package:relic_core/relic_core.dart';
import 'package:relic_core/src/adapter/request_target.dart'
    show RequestTargetInternal;
import 'package:relic_core/src/context/result.dart' show RequestInternal;
import 'package:relic_core/src/router/normalized_path.dart'
    show NormalizedPathInternal;
import 'package:test/test.dart';

Uint8List _bytes(String s) => ascii.encode(s);

/// [target] as [RequestTarget.fromBytes] takes it, split at its first `?`.
RequestTarget _fromBytes(String target) {
  final q = target.indexOf('?');
  return RequestTarget.fromBytes(
    _bytes(q < 0 ? target : target.substring(0, q)),
    q < 0 ? null : _bytes(target.substring(q + 1)),
  );
}

/// [target] where an adapter finds it, in the request line of a head.
RequestTarget _inHead(String target) {
  const before = 'GET ';
  final head = _bytes('$before$target HTTP/1.1\r\nHost: h\r\n\r\n');
  return RequestTarget.fromHead(
    head,
    before.length,
    before.length + target.length,
  );
}

void main() {
  group('Given a target from a Uri', () {
    final target = RequestTarget.fromUri(
      Uri.parse('http://example.com/a%2Fb/c%20d?x=1&x=2&y=%C3%A9#frag'),
    );

    test('when the path is read, then it is the encoded path text', () {
      expect(target.path, '/a%2Fb/c%20d');
    });

    test('when the segments are read, '
        'then they split before decoding', () {
      expect(target.pathSegments, ['a/b', 'c d']);
    });

    test('when the query is read, then parameters are decoded', () {
      expect(target.query, 'x=1&x=2&y=%C3%A9');
      expect(target.queryParametersAll, {
        'x': ['1', '2'],
        'y': ['é'],
      });
    });

    test('when the bytes are read, then they are the encoded text', () {
      expect(ascii.decode(target.pathBytes), '/a%2Fb/c%20d');
      expect(ascii.decode(target.queryBytes!), 'x=1&x=2&y=%C3%A9');
    });

    test('when rebuilt under another origin, '
        'then the fragment is gone and the rest is kept', () {
      expect(
        target.toUri(scheme: 'https', authority: 'other:8443').toString(),
        'https://other:8443/a%2Fb/c%20d?x=1&x=2&y=%C3%A9',
      );
    });
  });

  test('Given a Uri without a query, when the query bytes are read, '
      'then they are null', () {
    final target = RequestTarget.fromUri(Uri.parse('http://h/p'));
    expect(target.queryBytes, isNull);
    expect(target.query, '');
  });

  group('Given a target from bytes', () {
    final target = RequestTarget.fromBytes(
      _bytes('/a%2Fb/c%20d'),
      _bytes('x=1&x=2'),
    );

    test('when the bytes are read, then they are the same objects', () {
      expect(ascii.decode(target.pathBytes), '/a%2Fb/c%20d');
      expect(ascii.decode(target.queryBytes!), 'x=1&x=2');
    });

    test('when the segments are read, '
        'then they split before decoding', () {
      expect(target.pathSegments, ['a/b', 'c d']);
    });

    test('when the parameters are read, then they are decoded', () {
      expect(target.queryParametersAll, {
        'x': ['1', '2'],
      });
    });

    test('when rebuilt as a Uri, then it is absolute', () {
      expect(
        target.toUri(scheme: 'http', authority: 'localhost').toString(),
        'http://localhost/a%2Fb/c%20d?x=1&x=2',
      );
    });
  });

  test('Given a path that does not decode, when validated, '
      'then it throws a FormatException', () {
    final target = RequestTarget.fromBytes(_bytes('/%D0%C2%BD.zip'));
    expect(target.validate, throwsFormatException);
  });

  test('Given a query that does not decode, when validated, '
      'then it throws a FormatException', () {
    final target = RequestTarget.fromBytes(_bytes('/'), _bytes('q=%E0%A4'));
    expect(target.validate, throwsFormatException);
  });

  test('Given a request, when its target is read, '
      'then it is the path and query of its url', () {
    final request = RequestInternal.create(
      Method.get,
      Uri.parse('http://localhost/foo/bar?q=1'),
      null,
    );
    expect(request.target.pathSegments, ['foo', 'bar']);
    expect(request.target.queryParametersAll, {
      'q': ['1'],
    });
    expect(request.target, same(request.target));
  });

  group('Given the same target from bytes and from a Uri', () {
    const targets = [
      '',
      '/',
      '/a',
      '/a/b',
      '/a/b/',
      '/a//b',
      '/a%2Fb/c%20d',
      '/caf%C3%A9',
      '/p?',
      '/p?q',
      '/p?x=1&x=2&y=%C3%A9',
      '/p?a+b=c+d',
    ];
    for (final form in targets) {
      test("when '$form' is read both ways, "
          'then the segments, the parameters and the origin form agree', () {
        final q = form.indexOf('?');
        final bytes = RequestTarget.fromBytes(
          _bytes(q < 0 ? form : form.substring(0, q)),
          q < 0 ? null : _bytes(form.substring(q + 1)),
        );
        final uri = RequestTarget.fromUri(Uri.parse('http://h$form'));
        expect(bytes.pathSegments, uri.pathSegments);
        expect(bytes.queryParametersAll, uri.queryParametersAll);
        expect(bytes.originForm, uri.originForm);
      });
    }
  });

  test('Given a target from bytes with dot segments, '
      'when the segments are read, then they are kept for the router', () {
    final target = RequestTarget.fromBytes(_bytes('/a/./b/../c'));
    expect(target.pathSegments, ['a', '.', 'b', '..', 'c']);
    expect(
      NormalizedPathInternal.fromPathSegments(target.pathSegments).segments,
      ['a', 'c'],
    );
  });

  for (final (path, query) in [('/a#b', null), ('/a', 'x=1#b')]) {
    test('Given the target bytes "$path${query == null ? '' : '?$query'}", '
        'when validated, then it throws a FormatException', () {
      final target = RequestTarget.fromBytes(
        _bytes(path),
        query == null ? null : _bytes(query),
      );
      expect(target.validate, throwsFormatException);
    });
  }

  test('Given target bytes with an escape in the path, when validated, '
      'then its segments are decoded', () {
    final target = RequestTarget.fromBytes(_bytes('/a%20b/c'))..validate();

    expect(target.pathSegments, ['a b', 'c']);
  });

  test('Given a target from bytes with a backslash, when validated, '
      'then its segments are those of the url built from it', () {
    final target = RequestTarget.fromBytes(_bytes(r'/files/a\b'))..validate();
    final url = target.toUri(scheme: 'http', authority: 'h');

    expect(target.pathSegments, url.pathSegments);
  });

  test('Given a request from a target and an authority, '
      'when url is read, then it is the absolute URL for them', () {
    final request = RequestInternal.create(
      Method.get,
      null,
      null,
      target: RequestTarget.fromBytes(_bytes('/a/b'), _bytes('x=1')),
      authority: 'example.com:8080',
    );
    expect(request.target.pathSegments, ['a', 'b']);
    expect(request.url, Uri.parse('http://example.com:8080/a/b?x=1'));
  });

  test('Given a request with neither a url nor a target, '
      'when created, then it throws', () {
    expect(
      () => RequestInternal.create(Method.get, null, null),
      throwsArgumentError,
    );
  });

  for (final form in const [
    '',
    '/',
    '//',
    '/a',
    '/a/b',
    '/a/b/',
    '/a//b',
    '/a/./b/../c',
    '/.',
    '/..',
    '/...',
    '/.a',
    '/a./b..',
    '/a%2Fb/c%20d',
    '/caf%C3%A9',
    r'/files/a\b',
    '/p?',
    '/p?q',
    '/p?x=1&x=2&y=%C3%A9',
    '/p?a/b?c',
    '*',
    'a/b',
  ]) {
    test("Given the target '$form' in a head and from bytes, "
        'when both are read, '
        'then their text, bytes, segments and parameters agree.', () {
      final bytes = _fromBytes(form)..validate();
      final inHead = _inHead(form)..validate();

      expect(inHead.path, bytes.path);
      expect(inHead.query, bytes.query);
      expect(inHead.originForm, bytes.originForm);
      expect(inHead.pathBytes, bytes.pathBytes);
      expect(inHead.queryBytes, bytes.queryBytes);
      expect(inHead.pathSegments, bytes.pathSegments);
      expect(inHead.queryParametersAll, bytes.queryParametersAll);
    });

    test("Given the target '$form' in a head and from bytes, "
        'when the routing path of each is read, '
        'then the two are equal.', () {
      final bytes = _fromBytes(form)..validate();
      final inHead = _inHead(form)..validate();

      expect(inHead.normalizedPath.segments, bytes.normalizedPath.segments);
    });
  }

  test('Given a target in a head with dot segments, '
      'when its routing path is read, '
      'then they are resolved.', () {
    final target = _inHead('/a/./b/../c')..validate();

    expect(target.normalizedPath.segments, ['a', 'c']);
  });

  test('Given a target in a head with an empty segment, '
      'when its routing path is read, '
      'then the segment is dropped.', () {
    final target = _inHead('/a//b/')..validate();

    expect(target.normalizedPath.segments, ['a', 'b']);
  });

  test('Given a target with a query in a head, '
      'when its path bytes and query bytes are read, '
      'then they are views of the head.', () {
    final head = _bytes('GET /a/b?x=1 HTTP/1.1\r\n\r\n');
    final target = RequestTarget.fromHead(head, 4, 12);

    final path = target.pathBytes;
    final query = target.queryBytes!;
    expect(path.buffer, head.buffer);
    expect(path.offsetInBytes, 4);
    expect(query.buffer, head.buffer);
    expect(query.offsetInBytes, 9);
  });

  for (final form in ['/a#b', '/a?x=1#b']) {
    test('Given the target "$form" in a head, '
        'when validated, '
        'then it throws a FormatException.', () {
      final target = _inHead(form);

      expect(target.validate, throwsFormatException);
    });
  }

  test('Given a path in a head that does not decode, '
      'when validated, '
      'then it throws a FormatException.', () {
    final target = _inHead('/%D0%C2%BD.zip');

    expect(target.validate, throwsFormatException);
  });

  test('Given a query in a head that does not decode, '
      'when validated, '
      'then it throws a FormatException.', () {
    final target = _inHead('/?q=%E0%A4');

    expect(target.validate, throwsFormatException);
  });

  test('Given a head of 8 bytes, '
      'when a target is taken from 4 to 9 of it, '
      'then it throws a RangeError.', () {
    final head = _bytes('GET /a H');

    expect(() => RequestTarget.fromHead(head, 4, 9), throwsRangeError);
  });

  test('Given a head, '
      'when a target is taken from 6 to 4 of it, '
      'then it throws a RangeError.', () {
    final head = _bytes('GET /a HTTP/1.1');

    expect(() => RequestTarget.fromHead(head, 6, 4), throwsRangeError);
  });
}
