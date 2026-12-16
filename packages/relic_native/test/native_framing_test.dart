import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';
import 'package:test_utils/adapter_conformance.dart';

import 'native_test_helpers.dart';

Response _ok(Request _) => Response.ok(body: Body.fromString('ok'));

void main() {
  late RelicServer server;

  setUp(() async => server = await serveNative(_ok));
  tearDown(() => server.close(force: true));

  Future<String> send(String head) => rawExchange(server.port, head);

  test('Given a head with bare LF line endings, when it is sent, '
      'then the server answers 400 and closes', () async {
    final reply = await send('GET / HTTP/1.1\nHost: x\n\n');

    expect(reply, startsWith('HTTP/1.1 400'));
  });

  test('Given a head whose last line ends in a bare LF, when it is sent, '
      'then the server answers 400 and closes', () async {
    final reply = await send('GET / HTTP/1.1\r\nHost: x\r\n\n');

    expect(reply, startsWith('HTTP/1.1 400'));
  });

  test('Given a method relic has no Method for, when it is sent, '
      'then the server answers 400 and closes', () async {
    final reply = await send('QUERY / HTTP/1.1\r\nHost: x\r\n\r\n');

    expect(reply, startsWith('HTTP/1.1 400'));
  });

  test('Given a header line with no colon, when it is sent, '
      'then the server answers 400 and closes', () async {
    final reply = await send('GET / HTTP/1.1\r\nHost: x\r\nD\r\n\r\n');

    expect(reply, startsWith('HTTP/1.1 400'));
  });

  test('Given a folded header line, when it is sent, '
      'then the server answers 400 and closes', () async {
    final reply = await send('GET / HTTP/1.1\r\nHost: x\r\n y\r\n\r\n');

    expect(reply, startsWith('HTTP/1.1 400'));
  });

  test('Given a request target with a space, when it is sent, '
      'then the server answers 400 and closes', () async {
    final reply = await send('GET /a b HTTP/1.1\r\nHost: x\r\n\r\n');

    expect(reply, startsWith('HTTP/1.1 400'));
  });

  test('Given a request target with raw UTF-8, when it is sent, '
      'then the server answers 400 and closes', () async {
    final reply = await send('GET /café HTTP/1.1\r\nHost: x\r\n\r\n');

    expect(reply, startsWith('HTTP/1.1 400'));
  });

  test('Given an empty request target, when it is sent, '
      'then the server answers 400 and closes', () async {
    final reply = await send('GET  HTTP/1.1\r\nHost: x\r\n\r\n');

    expect(reply, startsWith('HTTP/1.1 400'));
  });

  test('Given a percent-encoded request target, when it is sent, '
      'then the request is served', () async {
    final reply = await send(
      'GET /caf%C3%A9?q=a%20b HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n',
    );

    expect(reply, startsWith('HTTP/1.1 200'));
  });

  test('Given a Content-Length with a sign, when it is sent, '
      'then the server answers 400 and closes', () async {
    final reply = await send(
      'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: +2\r\n\r\nhi',
    );

    expect(reply, startsWith('HTTP/1.1 400'));
  });

  test('Given a Content-Length with a digit separator, when it is sent, '
      'then the server answers 400 and closes', () async {
    final reply = await send(
      'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 1_0\r\n\r\n0123456789',
    );

    expect(reply, startsWith('HTTP/1.1 400'));
  });

  test('Given a Content-Length of 2^63, when it is sent, '
      'then the server answers 400 and closes.', () async {
    final reply = await send(
      'POST / HTTP/1.1\r\nHost: x\r\n'
      'Content-Length: 9223372036854775808\r\n\r\n',
    );

    expect(reply, startsWith('HTTP/1.1 400'));
  });

  test('Given a Content-Length beside a Transfer-Encoding, when it is sent, '
      'then the server answers 400 and closes', () async {
    final reply = await send(
      'POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: chunked\r\n'
      'Content-Length: 5\r\n\r\n5\r\nhello\r\n0\r\n\r\n',
    );

    expect(reply, startsWith('HTTP/1.1 400'));
  });

  for (final coding in ['gzip', 'identity', 'none']) {
    test('Given a Transfer-Encoding of $coding alone, '
        'when it is sent with a request as its body, '
        'then the server answers 400 and closes.', () async {
      final reply = await send(
        'POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: $coding\r\n\r\n'
        'GET / HTTP/1.1\r\nHost: x\r\n\r\n',
      );

      expect(reply, startsWith('HTTP/1.1 400'));
      expect('HTTP/1.1'.allMatches(reply), hasLength(1));
    });
  }

  test('Given a handler that reads the body, '
      'when a POST with an Expect of 100-Continue is sent, '
      'then the client receives a 100 and the handler its body.', () async {
    final echo = await serveNative(
      (req) async =>
          Response.ok(body: Body.fromString(await req.readAsString())),
    );
    addTearDown(() => echo.close(force: true));

    final reply = await rawExchange(
      echo.port,
      'POST / HTTP/1.1\r\nHost: x\r\nExpect: 100-Continue\r\n'
      'Content-Length: 2\r\nConnection: close\r\n\r\nhi',
    );

    expect(
      reply,
      startsWith('HTTP/1.1 100 Continue\r\n\r\nHTTP/1.1 200 OK\r\n'),
    );
    expect(reply, endsWith('\r\n\r\nhi'));
  });

  test('Given a request with two Content-Type fields, '
      'when it is sent, '
      'then the server answers 400 and closes.', () async {
    final reply = await send(
      'POST / HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain\r\n'
      'Content-Type: application/json\r\nContent-Length: 2\r\n\r\nhi',
    );

    expect(reply, startsWith('HTTP/1.1 400'));
  });

  test('Given a Content-Length of digits, when it is sent, '
      'then the request is served', () async {
    final reply = await send(
      'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n'
      'Connection: close\r\n\r\nhi',
    );

    expect(reply, startsWith('HTTP/1.1 200'));
  });

  test('Given close among the Connection tokens, when it is sent, '
      'then the server answers and closes', () async {
    final reply = await send(
      'GET / HTTP/1.1\r\nHost: x\r\nConnection: TE, close\r\n\r\n',
    );

    expect(reply, startsWith('HTTP/1.1 200'));
    expect(reply, contains('\r\nconnection: close\r\n'));
  });

  test('Given an HTTP/1.0 request whose Connection names another token, '
      'when it is sent, then the server answers and closes', () async {
    final reply = await send(
      'GET / HTTP/1.0\r\nHost: x\r\nConnection: TE\r\n\r\n',
    );

    expect(reply, startsWith('HTTP/1.'));
    expect(reply, contains('\r\nconnection: close\r\n'));
  });

  test('Given a CRLF framed head, when it is sent, '
      'then the request is served', () async {
    final reply = await send(
      'GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n',
    );

    expect(reply, startsWith('HTTP/1.1 200'));
    expect(reply, endsWith('ok'));
  });
}
