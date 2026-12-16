import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';
import 'package:test_utils/adapter_conformance.dart';

import '../util/test_util.dart';

void main() {
  late RelicServer server;

  tearDown(() => server.close());

  test('Given a Content-Length beside a Transfer-Encoding of Chunked, '
      'when a request with both is served, '
      'then the handler reads the chunks to their end.', () async {
    server = await testServe((req) async {
      final text = await req.readAsString();
      return Response.ok(
        body: Body.fromString('${req.body.contentLength} $text'),
      );
    });

    final reply = await rawExchange(
      server.url.port,
      'POST / HTTP/1.1\r\nHost: x\r\nContent-Length: 2\r\n'
      'Transfer-Encoding: Chunked\r\nConnection: close\r\n\r\n'
      '5\r\nhello\r\n0\r\n\r\n',
    );

    expect(reply, startsWith('HTTP/1.1 200 OK\r\n'));
    expect(splitHead(reply).body, 'null hello');
  });
}
