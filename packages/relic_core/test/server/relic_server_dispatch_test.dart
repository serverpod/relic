import 'dart:async';
import 'dart:typed_data';

import 'package:relic_core/relic_core.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:test/fake.dart';
import 'package:test/test.dart';
import 'package:test_utils/test_utils.dart';

/// An in-process adapter.
///
/// Hands the sink to the test, so a test can push an exchange and inspect
/// what came back with no socket in between.
final class _FakeAdapter implements Adapter {
  ExchangeSink? sink;
  var closed = false;
  var forced = false;

  /// Whether a graceful close never completes, as one waiting on a handler.
  var hangs = false;

  _FakeAdapter({
    this.listeners = const [
      Listener(address: '127.0.0.1', port: 1, protocols: {HttpProtocol.http11}),
    ],
    this.capabilities = const AdapterCapabilities(
      hijack: true,
      webSocket: true,
    ),
  });

  @override
  final AdapterCapabilities capabilities;

  @override
  final List<Listener> listeners;

  @override
  void start(ExchangeSink sink) => this.sink = sink;

  @override
  Future<void> close({bool force = false}) {
    closed = true;
    if (force) forced = true;
    if (hangs && !force) return Completer<void>().future;
    return Future.value();
  }

  @override
  ConnectionsInfo get connectionsInfo => (active: 0, closing: 0, idle: 0);
}

/// What the fake exchange should do when the core calls back into it.
enum _Respond { sync, async, throwSync, failAsync }

/// The headers of an opening handshake (RFC 6455 4.2.1), from [origin]
/// and offering [extensions] when there are any.
Headers _handshake({String? origin, String? extensions}) => Headers.build(
  (mh) => mh
    ..['upgrade'] = ['websocket']
    ..['connection'] = ['Upgrade']
    ..['sec-websocket-version'] = ['13']
    ..['sec-websocket-key'] = ['dGhlIHNhbXBsZSBub25jZQ==']
    ..['origin'] = origin == null ? null : [origin]
    ..['sec-websocket-extensions'] = extensions == null ? null : [extensions],
);

final class _FakeExchange implements AdapterExchange {
  final _Respond respondMode;
  final Uri url;
  final Headers headers;
  final Object? toRequestError;

  final responses = <Response>[];
  var aborted = false;
  var hijacked = false;
  var upgraded = false;
  final _done = Completer<ExchangeEnd>();

  _FakeExchange({
    this.respondMode = _Respond.sync,
    Uri? url,
    Headers? headers,
    this.toRequestError,
  }) : url = url ?? localhostUri,
       headers = headers ?? Headers.empty();

  @override
  HttpProtocol get protocol => HttpProtocol.http11;

  @override
  Request toRequest(RequestFactory create) {
    if (toRequestError case final error?) throw error;
    return create(Method.get, this, url: url, headers: headers);
  }

  @override
  FutureOr<void> respond(Response response) {
    responses.add(response);
    switch (respondMode) {
      case _Respond.sync:
        _finish(ExchangeEnd.completed);
        return null;
      case _Respond.async:
        return Future<void>.delayed(Duration.zero, () {
          _finish(ExchangeEnd.completed);
        });
      case _Respond.throwSync:
        throw StateError('transport gone');
      case _Respond.failAsync:
        return Future<void>.error(StateError('transport gone'));
    }
  }

  @override
  FutureOr<StreamChannel<Uint8List>> hijack() {
    hijacked = true;
    _finish(ExchangeEnd.hijacked);
    final controller = StreamController<Uint8List>();
    return StreamChannel(controller.stream, controller.sink);
  }

  final webSocket = _FakeWebSocket();

  @override
  FutureOr<RelicWebSocket> upgradeWebSocket(String acceptKey) {
    upgraded = true;
    _finish(ExchangeEnd.upgraded);
    return webSocket;
  }

  @override
  void abort() {
    aborted = true;
    _finish(ExchangeEnd.aborted);
  }

  final _cancelled = Completer<void>();

  /// Reports that the peer hung up.
  void cancel() => _cancelled.complete();

  @override
  Future<void> get cancelled => _cancelled.future;

  @override
  Future<ExchangeEnd> get done => _done.future;

  void _finish(ExchangeEnd end) {
    if (!_done.isCompleted) _done.complete(end);
  }
}

/// An exchange that records the permessage-deflate terms it is handed.
final class _FakeDeflateExchange extends _FakeExchange
    implements WebSocketDeflateExchange {
  WebSocketDeflate? deflate;

  _FakeDeflateExchange({super.url, super.headers});

  @override
  FutureOr<RelicWebSocket> upgradeWebSocket(
    String acceptKey, {
    WebSocketDeflate? deflate,
  }) {
    this.deflate = deflate;
    return super.upgradeWebSocket(acceptKey);
  }
}

/// A socket whose peer the test can hang up, and that records the
/// going-away close the server sends on shutdown.
final class _FakeWebSocket extends Fake implements RelicWebSocket {
  final _done = Completer<void>();
  var toldToGoAway = false;

  void peerClosed() => _done.complete();

  @override
  Future<void> get done => _done.future;

  @override
  bool get isClosed => _done.isCompleted;

  @override
  Future<bool> tryClose([int? code, String? reason]) async {
    if (isClosed) return false;
    toldToGoAway = code == 1001;
    _done.complete();
    return true;
  }
}

Future<(RelicServer, _FakeAdapter)> _serve(
  Handler handler, {
  AdapterCapabilities capabilities = const AdapterCapabilities(
    hijack: true,
    webSocket: true,
  ),
}) async {
  final adapter = _FakeAdapter(capabilities: capabilities);
  final server = RelicServer(() => adapter);
  await server.mountAndStart(handler);
  return (server, adapter);
}

/// Pushes [exchange] through the sink and waits for whatever the core
/// returned, so async paths have settled when the test inspects the fake.
Future<void> _push(_FakeAdapter adapter, _FakeExchange exchange) {
  final pending = adapter.sink!(exchange);
  return pending is Future<void> ? pending : Future.value();
}

Response _ok() => Response.ok(body: Body.fromString('ok'));

void main() {
  test(
    'Given a sync handler and a sync respond, '
    'when an exchange is pushed, '
    'then the response is sent before the sink returns and no Future is made',
    () async {
      final (_, adapter) = await _serve((_) => _ok());
      final exchange = _FakeExchange();

      final result = adapter.sink!(exchange);

      expect(
        result,
        isNull,
        reason: 'the sync path must not allocate a Future',
      );
      expect(exchange.responses.single.statusCode, 200);
    },
  );

  test('Given an async handler, '
      'when an exchange is pushed, '
      'then the response is sent once the handler completes', () async {
    final (_, adapter) = await _serve((_) async => _ok());
    final exchange = _FakeExchange();

    await _push(adapter, exchange);

    expect(exchange.responses.single.statusCode, 200);
    expect(await exchange.done, ExchangeEnd.completed);
  });

  test('Given a handler that throws synchronously, '
      'when an exchange is pushed, '
      'then a 500 is sent', () async {
    final (_, adapter) = await _serve((_) => throw StateError('oh no'));
    final exchange = _FakeExchange();

    await _push(adapter, exchange);

    expect(exchange.responses.single.statusCode, 500);
    expect(exchange.aborted, isFalse);
  });

  test('Given a handler that returns a failed Future, '
      'when an exchange is pushed, '
      'then a 500 is sent', () async {
    final (_, adapter) = await _serve(
      (_) => Future<Result>.error(StateError('oh no')),
    );
    final exchange = _FakeExchange();

    await _push(adapter, exchange);

    expect(exchange.responses.single.statusCode, 500);
  });

  test('Given an exchange whose request cannot be read, '
      'when it is pushed, '
      'then a 400 is sent and the handler never runs.', () async {
    var handled = false;
    final (_, adapter) = await _serve((_) {
      handled = true;
      return _ok();
    });
    final exchange = _FakeExchange(
      toRequestError: const FormatException('bad target'),
    );

    await _push(adapter, exchange);

    expect(exchange.responses.single.statusCode, 400);
    expect(handled, isFalse);
  });

  test('Given an exchange whose request has a header that does not parse, '
      'when it is pushed, '
      'then the 400 names the header and the handler never runs.', () async {
    var handled = false;
    final (_, adapter) = await _serve((_) {
      handled = true;
      return _ok();
    });
    final exchange = _FakeExchange(
      toRequestError: const InvalidHeaderException(
        'expected a media type',
        headerType: 'content-type',
      ),
    );

    await _push(adapter, exchange);

    final response = exchange.responses.single;
    expect(response.statusCode, 400);
    expect(
      await response.readAsString(),
      "Invalid 'content-type' header: expected a media type",
    );
    expect(handled, isFalse);
  });

  const mapped = <(String, Object, int)>[
    (
      'an InvalidHeaderException',
      InvalidHeaderException('bad', headerType: 'x-test'),
      400,
    ),
    (
      'a MissingHeaderException',
      MissingHeaderException('', headerType: 'x'),
      400,
    ),
    ('a MalformedFormDataException', MalformedFormDataException('bad'), 400),
    ('a MissingFormFieldException', MissingFormFieldException('name'), 400),
    (
      'a FormLimitExceededException',
      FormLimitExceededException(limit: FormLimit.maxBodySize, message: 'big'),
      413,
    ),
  ];

  for (final (name, error, status) in mapped) {
    test('Given a sync handler that throws $name, '
        'when an exchange is pushed, '
        'then the mapped $status is sent', () async {
      final (_, adapter) = await _serve((_) => throw error);
      final exchange = _FakeExchange();

      await _push(adapter, exchange);

      expect(exchange.responses.single.statusCode, status);
    });

    test('Given an async handler that throws $name, '
        'when an exchange is pushed, '
        'then the mapped $status is sent', () async {
      final (_, adapter) = await _serve((_) async => throw error);
      final exchange = _FakeExchange();

      await _push(adapter, exchange);

      expect(exchange.responses.single.statusCode, status);
    });
  }

  test('Given a handler that throws MaxBodySizeExceeded, '
      'when an exchange is pushed, '
      'then a 413 is sent', () async {
    final (_, adapter) = await _serve((_) => throw MaxBodySizeExceeded(1));
    final exchange = _FakeExchange();

    await _push(adapter, exchange);

    expect(exchange.responses.single.statusCode, 413);
  });

  test('Given a handler that throws a form parse exception, '
      'when an exchange is pushed, '
      'then the response asks to close the connection', () async {
    final (_, adapter) = await _serve(
      (_) => throw const MalformedFormDataException('bad'),
    );
    final exchange = _FakeExchange();

    await _push(adapter, exchange);

    expect(exchange.responses.single.headers.connection?.isClose, isTrue);
  });

  test('Given an exchange whose respond throws synchronously, '
      'when a handler responds, '
      'then the exchange is aborted and the sink does not throw', () async {
    final (_, adapter) = await _serve((_) => _ok());
    final exchange = _FakeExchange(respondMode: _Respond.throwSync);

    await _push(adapter, exchange);

    expect(exchange.aborted, isTrue);
  });

  test('Given an exchange whose respond returns a failed Future, '
      'when a handler responds, '
      'then the exchange is aborted and the sink does not fail', () async {
    final (_, adapter) = await _serve((_) => _ok());
    final exchange = _FakeExchange(respondMode: _Respond.failAsync);

    await _push(adapter, exchange);

    expect(exchange.aborted, isTrue);
  });

  test('Given an exchange whose respond always fails, '
      'when the handler throws, '
      'then the 500 is attempted and the exchange is aborted', () async {
    final (_, adapter) = await _serve((_) => throw StateError('oh no'));
    final exchange = _FakeExchange(respondMode: _Respond.failAsync);

    await _push(adapter, exchange);

    expect(exchange.responses.single.statusCode, 500);
    expect(exchange.aborted, isTrue);
  });

  test('Given an adapter whose graceful close hangs, '
      'when the server closes with a grace period, '
      'then a forced close follows once it is up', () async {
    final (server, adapter) = await _serve((_) => _ok());
    adapter.hangs = true;

    await server.close(grace: const Duration(milliseconds: 20));

    expect(adapter.forced, isTrue);
  });

  test('Given a closed server, '
      'when an exchange is still pushed, '
      'then it is aborted without a response', () async {
    final (server, adapter) = await _serve((_) => _ok());
    await server.close();
    final exchange = _FakeExchange();

    await _push(adapter, exchange);

    expect(exchange.aborted, isTrue);
    expect(exchange.responses, isEmpty);
  });

  test('Given a handler that hijacks, '
      'when an exchange is pushed, '
      'then the callback receives the channel in the same call', () async {
    StreamChannel<Uint8List>? channel;
    final (_, adapter) = await _serve((_) => Hijack((c) => channel = c));
    final exchange = _FakeExchange();

    final result = adapter.sink!(exchange);

    expect(result, isNull);
    expect(channel, isNotNull);
    expect(exchange.hijacked, isTrue);
  });

  test('Given a handler that upgrades to WebSocket, '
      'when a same-origin exchange is pushed, '
      'then the adapter performs the upgrade', () async {
    RelicWebSocket? socket;
    final (_, adapter) = await _serve(
      (_) => WebSocketUpgrade((ws) => socket = ws),
    );
    final exchange = _FakeExchange(
      url: Uri.parse('http://example.com/ws'),
      headers: _handshake(origin: 'http://example.com'),
    );

    await _push(adapter, exchange);

    expect(exchange.upgraded, isTrue);
    expect(socket, isNotNull);
  });

  group('Given an adapter that compresses WebSockets and a handler that '
      'upgrades with compression,', () {
    const capabilities = AdapterCapabilities(
      webSocket: true,
      webSocketDeflate: true,
    );
    Handler upgrade() =>
        (_) => WebSocketUpgrade(
          (_) {},
          compression: WebSocketCompression.defaults,
        );
    final url = Uri.parse('http://example.com/ws');
    final headers = _handshake(
      origin: 'http://example.com',
      extensions: 'permessage-deflate',
    );

    test('when a WebSocketDeflateExchange offering deflate is pushed, '
        'then it upgrades on the agreed terms', () async {
      final (_, adapter) = await _serve(upgrade(), capabilities: capabilities);
      final exchange = _FakeDeflateExchange(url: url, headers: headers);

      await _push(adapter, exchange);

      expect(exchange.upgraded, isTrue);
      expect(exchange.deflate, isNotNull);
    });

    test('when an exchange that is no WebSocketDeflateExchange, as one '
        'written for relic 2.1.0, offers deflate, '
        'then it upgrades without terms', () async {
      final (_, adapter) = await _serve(upgrade(), capabilities: capabilities);
      final exchange = _FakeExchange(url: url, headers: headers);

      await _push(adapter, exchange);

      expect(exchange.upgraded, isTrue);
    });
  });

  test('Given a handler that upgrades to WebSocket, '
      'when an exchange that is not an opening handshake is pushed, '
      'then a 400 is sent and no upgrade happens', () async {
    final (_, adapter) = await _serve((_) => WebSocketUpgrade((_) {}));
    final exchange = _FakeExchange(url: Uri.parse('http://example.com/ws'));

    await _push(adapter, exchange);

    expect(exchange.upgraded, isFalse);
    expect(exchange.responses.single.statusCode, 400);
  });

  test('Given two upgraded WebSockets of which one closed, '
      'when the server closes, '
      'then only the open one is told to go away', () async {
    final (server, adapter) = await _serve((_) => WebSocketUpgrade((_) {}));
    final closed = _FakeExchange(
      url: Uri.parse('http://example.com/ws'),
      headers: _handshake(),
    );
    final open = _FakeExchange(
      url: Uri.parse('http://example.com/ws'),
      headers: _handshake(),
    );
    await _push(adapter, closed);
    await _push(adapter, open);
    closed.webSocket.peerClosed();
    await closed.webSocket.done;

    await server.close();

    expect(closed.webSocket.toldToGoAway, isFalse);
    expect(open.webSocket.toldToGoAway, isTrue);
  });

  test('Given a handler that upgrades to WebSocket, '
      'when a cross-origin exchange is pushed, '
      'then a 403 is sent and no upgrade happens', () async {
    final (_, adapter) = await _serve((_) => WebSocketUpgrade((_) {}));
    final exchange = _FakeExchange(
      url: Uri.parse('http://example.com/ws'),
      headers: Headers.build((mh) => mh['origin'] = ['http://evil.com']),
    );

    await _push(adapter, exchange);

    expect(exchange.upgraded, isFalse);
    expect(exchange.responses.single.statusCode, 403);
  });

  test('Given a mounted server, '
      'when a second handler is mounted, '
      'then the adapter is started once and the new handler serves', () async {
    final (server, adapter) = await _serve((_) => Response.notFound());
    final firstSink = adapter.sink;
    await server.mountAndStart((_) => _ok());
    final exchange = _FakeExchange();

    await _push(adapter, exchange);

    expect(adapter.sink, same(firstSink));
    expect(exchange.responses.single.statusCode, 200);
  });

  test('Given a mounted server whose adapter binds no listener, '
      'when its port is read, '
      'then it throws as not bound', () async {
    final server = RelicServer(() => _FakeAdapter(listeners: const []));
    await server.mountAndStart((req) => _ok());
    addTearDown(server.close);

    expect(
      () => server.port,
      throwsA(
        isA<StateError>().having((e) => e.message, 'message', 'Not bound'),
      ),
    );
  });

  test('Given a handler that reads cancelled, '
      'when the exchange reports the peer gone, '
      "then the request's cancelled completes", () async {
    Future<void>? cancelled;
    final (_, adapter) = await _serve((req) {
      cancelled = req.cancelled;
      return _ok();
    });
    final exchange = _FakeExchange();
    await _push(adapter, exchange);

    exchange.cancel();

    await expectLater(
      cancelled!.timeout(const Duration(seconds: 1)),
      completes,
    );
  });
}
