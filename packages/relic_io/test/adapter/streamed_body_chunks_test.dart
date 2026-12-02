import 'dart:typed_data';

import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';
import 'package:test_utils/adapter_conformance.dart';

import '../util/test_util.dart';

void main() {
  late RelicServer server;

  tearDown(() => server.close(force: true));

  test('Given a streamed body whose 16 chunks of 256 bytes are ready at once, '
      'when the server sends it, '
      'then the 16 chunks go out as one chunk of 4096 bytes.', () async {
    Stream<Uint8List> pieces() async* {
      for (var i = 0; i < 16; i++) {
        yield Uint8List(256)..fillRange(0, 256, 0x61);
      }
      // Stays open past the turn, so only the end of the turn joins them.
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    server = await testServe(
      (_) => Response.ok(body: Body.fromDataStream(pieces())),
    );

    final reply = await rawExchange(
      server.url.port,
      'GET / HTTP/1.1\r\nHost: x\r\nConnection: close\r\n\r\n',
    );

    expect(splitHead(reply).body, '1000\r\n${'a' * 4096}\r\n0\r\n\r\n');
  });
}
