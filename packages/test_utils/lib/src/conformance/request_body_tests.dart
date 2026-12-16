import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

import 'conformance.dart';

/// The core builds the body a handler gets from the request's headers,
/// the same way on every adapter.
void requestBodyTests(AdapterConformance conformance) {
  RelicServer? server;
  late http.Client client;

  setUp(() => client = conformance.newClient());

  tearDown(() async {
    client.close();
    await server?.close(force: true);
    server = null;
  });

  Future<void> serve(Handler handler) async {
    server = await conformance.serve(handler);
  }

  group('Given the request body', () {
    test('when a GET has no body, then the request is empty', () async {
      await serve(
        (req) => Response.ok(
          body: Body.fromString(
            '${req.isEmpty} ${req.body.contentLength} ${req.body.bodyType}',
          ),
        ),
      );

      final response = await client.get(conformance.url(server!));

      expect(response.body, 'true 0 null');
    });

    test('when a POST declares a type with a charset and a parameter, '
        'then the body carries them', () async {
      await serve((req) async {
        final type = req.body.bodyType!;
        final text = await req.readAsString();
        return Response.ok(
          body: Body.fromString(
            '${type.mimeType.primaryType}/${type.mimeType.subType} '
            '${type.encoding?.name} ${type.parameters} $text',
          ),
        );
      });

      final response = await client.post(
        conformance.url(server!),
        headers: {'content-type': 'text/plain; charset=utf-8; foo=bar'},
        body: 'hi',
      );

      expect(response.body, 'text/plain utf-8 {foo: bar} hi');
    });

    test('when a POST declares a Content-Type that does not parse, '
        'then the client receives a 400 that names the header.', () async {
      await serve((req) => Response.ok());

      // No HTTP client sends such a header, so this one is written by hand.
      final reply = await rawExchange(
        server!.port,
        'POST / HTTP/1.1\r\nHost: x\r\nContent-Type: ;;;\r\n'
        'Content-Length: 2\r\nConnection: close\r\n\r\nhi',
        connect: conformance.connect,
      );

      expect(reply, startsWith('HTTP/1.1 400 Bad Request\r\n'));
      expect(splitHead(reply).body, startsWith("Invalid 'content-type' "));
    });

    test('when a chunked POST declares a Content-Type that does not parse, '
        'then the client receives a 400.', () async {
      await serve((req) => Response.ok());

      final reply = await rawExchange(
        server!.port,
        'POST / HTTP/1.1\r\nHost: x\r\nContent-Type: ;;;\r\n'
        'Transfer-Encoding: chunked\r\nConnection: close\r\n\r\n'
        '2\r\nhi\r\n0\r\n\r\n',
        connect: conformance.connect,
      );

      expect(reply, startsWith('HTTP/1.1 400 Bad Request\r\n'));
    });

    for (final coding in ['Chunked', 'CHUNKED']) {
      test('when a POST sends it with a Transfer-Encoding of $coding, '
          'then the handler reads it.', () async {
        await serve(
          (req) async =>
              Response.ok(body: Body.fromString(await req.readAsString())),
        );

        final reply = await rawExchange(
          server!.port,
          'POST / HTTP/1.1\r\nHost: x\r\nTransfer-Encoding: $coding\r\n'
          'Connection: close\r\n\r\n2\r\nhi\r\n0\r\n\r\n',
          connect: conformance.connect,
        );

        expect(reply, startsWith('HTTP/1.1 200 OK\r\n'));
        expect(splitHead(reply).body, 'hi');
      });
    }

    for (final coding in ['br', 'GZIP', 'gzip, br', 'aes128gcm']) {
      test('when a POST declares a Content-Encoding of $coding, '
          'then the handler gets the header and the bytes as sent.', () async {
        await serve((req) async {
          final text = await req.readAsString();
          final codings = req.headers['content-encoding']?.join(', ');
          return Response.ok(body: Body.fromString('$codings $text'));
        });

        final reply = await rawExchange(
          server!.port,
          'POST / HTTP/1.1\r\nHost: x\r\nContent-Encoding: $coding\r\n'
          'Content-Length: 2\r\nConnection: close\r\n\r\nhi',
          connect: conformance.connect,
        );

        expect(reply, startsWith('HTTP/1.1 200 OK\r\n'));
        expect(splitHead(reply).body, '$coding hi');
      });
    }

    test('when a bodiless GET declares a Content-Type that does not parse, '
        'then the handler answers it.', () async {
      await serve((req) => Response.ok(body: Body.fromString('served')));

      final reply = await rawExchange(
        server!.port,
        'GET / HTTP/1.1\r\nHost: x\r\nContent-Type: ;;;\r\n'
        'Connection: close\r\n\r\n',
        connect: conformance.connect,
      );

      expect(reply, startsWith('HTTP/1.1 200 OK\r\n'));
      expect(splitHead(reply).body, 'served');
    });

    test('when a POST of length zero declares a type, '
        'then the body has no type.', () async {
      await serve(
        (req) => Response.ok(body: Body.fromString('${req.body.bodyType}')),
      );

      final reply = await rawExchange(
        server!.port,
        'POST / HTTP/1.1\r\nHost: x\r\nContent-Type: text/plain\r\n'
        'Content-Length: 0\r\nConnection: close\r\n\r\n',
        connect: conformance.connect,
      );

      expect(splitHead(reply).body, 'null');
    });

    test('when the handler pipes it into the response, '
        'then the client receives it echoed', () async {
      await serve(
        (req) => Response.ok(body: Body.fromDataStream(req.body.read())),
      );

      // No length, so the request goes out chunked and streams to the
      // handler on every adapter, whatever its inline limit.
      final request = http.StreamedRequest('POST', conformance.url(server!));
      request.sink.add(utf8.encode('hello'));
      request.sink.add(utf8.encode(' world'));
      unawaited(request.sink.close());
      final response = await http.Response.fromStream(
        await client.send(request),
      ).timeout(const Duration(seconds: 5));

      expect(response.statusCode, 200);
      expect(response.body, 'hello world');
    });
  });
}
