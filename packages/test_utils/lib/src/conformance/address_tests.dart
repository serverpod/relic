import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

import 'conformance.dart';

Response _ok(Request request) => Response.ok(body: Body.fromString('ok'));

/// Answers with the connection info of the request.
Response _echoConnectionInfo(Request request) =>
    Response.ok(body: Body.fromString('${request.connectionInfo}'));

/// Sends a request on [socket] and returns the body of the answer.
Future<String> _bodyOver(Socket socket) async {
  socket.write('GET / HTTP/1.0\r\nHost: localhost\r\n\r\n');
  final reply = await utf8
      .decodeStream(socket)
      .timeout(const Duration(seconds: 5));
  return splitHead(reply).body;
}

/// Sends a request on [socket], which stays open, and waits for the `ok`
/// that answers it in [replies].
Future<void> _okOver(Socket socket, StreamIterator<String> replies) async {
  socket.write('GET / HTTP/1.1\r\nHost: localhost\r\n\r\n');
  var reply = '';
  while (!reply.contains('\r\n\r\n') || splitHead(reply).body != 'ok') {
    final more = await replies.moveNext().timeout(const Duration(seconds: 5));
    if (!more) fail('The connection closed after "$reply".');
    reply += replies.current;
  }
}

void addressTests(AdapterConformance conformance) {
  RelicServer? server;

  tearDown(() async {
    await server?.close(force: true);
    server = null;
  });

  test('Given a server on any IPv6 address, '
      'when a request arrives over the IPv4 loopback, '
      'then the server answers', () async {
    server = await conformance.serve(_ok, address: InternetAddress.anyIPv6);

    final reply = await rawExchange(
      server!.port,
      'GET / HTTP/1.0\r\nHost: localhost\r\n\r\n',
      address: InternetAddress.loopbackIPv4,
    );

    expect(reply, contains(' 200 '));
  });

  test('Given a listening server, '
      'when a second server binds its port, '
      'then the bind throws SocketException', () async {
    server = await conformance.serve(_ok);
    final second = conformance.create(port: server!.port);

    await expectLater(
      second.mountAndStart(_ok),
      throwsA(isA<SocketException>()),
    );
  });

  test('Given a server on any IPv6 address with v6Only, '
      'when a client connects over the IPv4 loopback, '
      'then the connection is refused', () async {
    // An IPv6 only listener leaves its port free on IPv4, where something
    // else may listen, as another test's server does. A listener that took
    // IPv4 as well would accept on every port.
    SocketException? refusal;
    for (var i = 0; i < 3 && refusal == null; i++) {
      await server?.close(force: true);
      server = await conformance.serve(
        _ok,
        address: InternetAddress.anyIPv6,
        v6Only: true,
      );
      try {
        final socket = await Socket.connect(
          InternetAddress.loopbackIPv4,
          server!.port,
        );
        socket.destroy();
      } on SocketException catch (e) {
        refusal = e;
      }
    }

    expect(refusal, isNotNull);
  });

  test('Given a server on the IPv4 loopback, '
      'when a client sends a request over it, '
      'then the connection info has the client and the server port', () async {
    server = await conformance.serve(
      _echoConnectionInfo,
      address: InternetAddress.loopbackIPv4,
    );
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server!.port,
    );
    addTearDown(socket.destroy);
    final clientPort = socket.port;

    final body = await _bodyOver(socket);

    expect(
      body,
      'ConnectionInfo(remote: 127.0.0.1:$clientPort, '
      'local port:${server!.port})',
    );
  });

  test('Given a server on the IPv6 loopback, '
      'when a client sends a request over it, '
      'then the connection info has the client and the server port', () async {
    server = await conformance.serve(
      _echoConnectionInfo,
      address: InternetAddress.loopbackIPv6,
    );
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv6,
      server!.port,
    );
    addTearDown(socket.destroy);
    final clientPort = socket.port;

    final body = await _bodyOver(socket);

    expect(
      body,
      'ConnectionInfo(remote: [::1]:$clientPort, '
      'local port:${server!.port})',
    );
  });

  test('Given a handler that keeps the first request of a connection, '
      'when its connection info is first read after a second request, '
      'then it has the client and the server port', () async {
    Request? first;
    server = await conformance.serve((request) {
      first ??= request;
      return Response.ok(body: Body.fromString('ok'));
    }, address: InternetAddress.loopbackIPv4);
    final socket = await Socket.connect(
      InternetAddress.loopbackIPv4,
      server!.port,
    );
    addTearDown(socket.destroy);
    final clientPort = socket.port;
    final replies = StreamIterator(utf8.decoder.bind(socket));

    await _okOver(socket, replies);
    await _okOver(socket, replies);

    expect(
      '${first!.connectionInfo}',
      'ConnectionInfo(remote: 127.0.0.1:$clientPort, '
          'local port:${server!.port})',
    );
  });
}
