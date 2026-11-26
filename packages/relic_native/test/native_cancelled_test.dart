import 'dart:async';
import 'dart:io';

import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

import 'native_test_helpers.dart';

void main() {
  late RelicServer server;

  tearDown(() => server.close(force: true));

  test('Given a handler that first reads cancelled once the isolate is idle, '
      'when its client has hung up, '
      'then cancelled completes.', () async {
    final arrived = Completer<void>();
    final watching = Completer<void>();
    final seen = Completer<void>();
    server = await serveNative((request) async {
      arrived.complete();
      // Long enough for the drain to park, and for the idle connection
      // below to rest.
      await Future<void>.delayed(const Duration(milliseconds: 1500));
      final gone = request.cancelled;
      watching.complete();
      await gone;
      seen.complete();
      return Response.ok();
    });
    // A connection that sends nothing has an operation in flight on the
    // loop, so nothing else wakes the isolate.
    final idle = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.port,
    );
    addTearDown(idle.destroy);
    final client = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server.port,
    );
    client.write('GET / HTTP/1.1\r\nHost: localhost\r\n\r\n');
    await client.flush();
    await arrived.future.timeout(const Duration(seconds: 3));
    client.destroy();
    await watching.future.timeout(const Duration(seconds: 3));

    await seen.future.timeout(const Duration(seconds: 3));
  });
}
