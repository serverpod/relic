import 'dart:async';
import 'dart:typed_data';

import 'package:stream_channel/stream_channel.dart';

import 'adapter/adapter.dart';
import 'adapter/relic_web_socket.dart';
import 'body/body.dart';
import 'context/result.dart';
import 'form/form_data.dart';
import 'handler/handler.dart';
import 'headers/exception/header_exception.dart';
import 'headers/headers.dart';
import 'headers/standard_headers_extensions.dart';
import 'headers/typed/headers/connection_header.dart';
import 'isolated_object.dart';
import 'logger/logger.dart';
import 'middleware/routing_middleware.dart';
import 'router/method.dart';
import 'util/util.dart';
import 'web_socket/framed_web_socket.dart';
import 'web_socket/web_socket_deflate.dart';
import 'web_socket/web_socket_handshake.dart';

sealed class RelicServer {
  /// Mounts a [handler] to the server and starts listening for requests.
  ///
  /// Only one [handler] can be mounted at a time, but it will be replaced
  /// on each call.
  Future<void> mountAndStart(Handler handler);

  /// Shuts down the server.
  ///
  /// A graceful close, the default, stops accepting, tells every WebSocket
  /// peer the server is going away, and waits for the exchanges in flight,
  /// the hijacked channels and those close handshakes to end. The handshakes
  /// are bounded by their protocol implementations, the rest is the
  /// handlers' own work, so the wait has no deadline of its own. [grace]
  /// bounds it: when the graceful close has not ended by then, a forced
  /// close follows.
  ///
  /// A forced close drops every connection at once and ends a graceful
  /// close that is still waiting.
  Future<void> close({bool force = false, Duration? grace});

  /// Returns information about the current connections.
  Future<ConnectionsInfo> connectionsInfo();

  /// The port this server is bound to.
  ///
  /// Throws a [StateError] before [mountAndStart], and for an adapter that
  /// binds no listener.
  int get port;

  factory RelicServer(Factory<Adapter> adapterFactory, {int noOfIsolates = 1}) {
    return switch (noOfIsolates) {
      < 1 => throw RangeError.value(
        noOfIsolates,
        'noOfIsolates',
        'Must be larger than 0',
      ),
      == 1 => _RelicServer(adapterFactory()),
      _ => _MultiIsolateRelicServer(adapterFactory, noOfIsolates),
    };
  }
}

/// A server that uses a [Adapter] to handle HTTP requests.
final class _RelicServer implements RelicServer {
  final FutureOr<Adapter> _pendingAdapter;

  /// Resolved once, in [mountAndStart]. Every request after that reads the
  /// field, so the dispatch path never awaits the adapter.
  Adapter? _adapter;
  Handler? _handler;
  bool _started = false;

  /// The WebSockets handed to handlers, framed here or by the adapter.
  /// The going-away close on shutdown is this server's job for all of them.
  final _sockets = <RelicWebSocket>{};

  /// The raw channels handed to handlers, to close on shutdown.
  final _channels = <StreamChannel<Uint8List>>{};

  _RelicServer(this._pendingAdapter);

  /// Mounts a handler to the server and starts listening for requests.
  ///
  /// Only one handler can be mounted at a time.
  @override
  Future<void> mountAndStart(Handler handler) async {
    final adapter = _adapter ??= await _pendingAdapter;
    _handler = handler;
    if (_started) return;
    _started = true;
    // One guarded zone for the errors that escape from `unawaited` work in
    // handlers. Per-request zones would put every dispatch through a zone
    // hop, and the sync path must stay free of that.
    catchTopLevelErrors(() => adapter.start(_handle), (error, stackTrace) {
      logMessage(
        'Asynchronous error\n$error',
        stackTrace: stackTrace,
        type: LoggerType.error,
      );
    });
  }

  @override
  Future<void> close({bool force = false, Duration? grace}) {
    if (force || grace == null) return _close(force: force);
    return _close(
      force: false,
    ).timeout(grace, onTimeout: () => _close(force: true));
  }

  Future<void> _close({required bool force}) async {
    _handler = null;
    final adapter = _adapter ?? await _pendingAdapter;
    final closing = [
      for (final socket in _sockets.toList())
        if (!socket.isClosed) socket.closeGoingAway(),
    ];
    // A graceful close waits for the peers' answers to the going-away
    // close, for every hijacked channel to flush what its handler wrote,
    // and for the exchanges in flight. A forced close queues the frames and
    // drops the channels at once, so a frame reaches a peer only when its
    // adapter flushes before it drops.
    if (!force) {
      closing.addAll([
        for (final channel in _channels.toList())
          Future.sync(channel.sink.close),
        adapter.close(),
      ]);
      await _settled(closing);
    }
    await adapter.close(force: true);
  }

  /// Completes when every future in [futures] has, however it did.
  static Future<void> _settled(List<Future<void>> futures) async {
    await Future.wait([
      for (final future in futures) future.then((_) {}, onError: (_) {}),
    ]);
  }

  @override
  Future<ConnectionsInfo> connectionsInfo() async {
    final adapter = _adapter ?? await _pendingAdapter;
    return adapter.connectionsInfo;
  }

  @override
  int get port =>
      _adapter?.listeners.firstOrNull?.port ?? (throw StateError('Not bound'));

  /// Never throws synchronously and never returns a failed Future. The
  /// caller is the adapter, and for a native adapter that is an FFI-driven
  /// drain loop with nowhere to put an exception.
  ///
  /// A sync handler with a sync `respond` completes without a single
  /// await. `await` always suspends, even on a non-Future, so the sync path
  /// branches on `is Future` instead.
  FutureOr<void> _handle(AdapterExchange exchange) {
    final handler = _handler;
    if (handler == null) {
      // Closing. The adapter stops calling once its own close completes.
      exchange.abort();
      return null;
    }

    final Request request;
    try {
      request = exchange.toRequest(requestFactory);
    } on HeaderException catch (error) {
      _logRejected(error.httpResponseBody);
      return _respondOrAbort(exchange, _badHeader(error));
    } catch (error) {
      _logRejected(error);
      return _respondOrAbort(exchange, Response.badRequest());
    }

    final FutureOr<Result> result;
    try {
      result = handler(request);
    } catch (error, stackTrace) {
      return _fail(exchange, request, error, stackTrace);
    }
    if (result is Future<Result>) {
      return _handleAsync(exchange, request, result);
    }
    try {
      return _guard(exchange, request, _dispatch(exchange, request, result));
    } catch (error, stackTrace) {
      return _fail(exchange, request, error, stackTrace);
    }
  }

  Future<void> _handleAsync(
    AdapterExchange exchange,
    Request request,
    Future<Result> pending,
  ) async {
    try {
      await _dispatch(exchange, request, await pending);
    } catch (error, stackTrace) {
      await _fail(exchange, request, error, stackTrace);
    }
  }

  /// Routes a failure from a Future returned by `_dispatch` into `_fail`.
  FutureOr<void> _guard(
    AdapterExchange exchange,
    Request request,
    FutureOr<void> pending,
  ) {
    if (pending is Future<void>) {
      return _catchFailure(exchange, request, pending);
    }
    return pending;
  }

  Future<void> _catchFailure(
    AdapterExchange exchange,
    Request request,
    Future<void> pending,
  ) => pending.catchError(
    (Object error, StackTrace stackTrace) =>
        _fail(exchange, request, error, stackTrace),
  );

  FutureOr<void> _dispatch(
    AdapterExchange exchange,
    Request request,
    Result result,
  ) {
    switch (result) {
      case final Response response:
        return exchange.respond(response);
      case final Hijack hijack:
        return _dispatchHijack(exchange, request, hijack);
      case final WebSocketUpgrade upgrade:
        return _dispatchUpgrade(exchange, request, upgrade);
    }
  }

  FutureOr<void> _dispatchHijack(
    AdapterExchange exchange,
    Request request,
    Hijack hijack,
  ) {
    // A hijacked channel bypasses the server, which then cannot hold
    // the no-content rule for HEAD (RFC 9110 9.3.2). A HEAD route of
    // its own may hijack.
    if (request.isHeadFallback) {
      return exchange.respond(_methodNotAllowed(request));
    }
    return _withChannel(exchange, (channel) {
      _keep(channel);
      return hijack.callback(channel);
    });
  }

  FutureOr<void> _dispatchUpgrade(
    AdapterExchange exchange,
    Request request,
    WebSocketUpgrade upgrade,
  ) {
    // The opening handshake is a GET (RFC 6455 4.1).
    if (request.method != Method.get) {
      return exchange.respond(_methodNotAllowed(request));
    }
    if (!_isOriginAllowed(request, upgrade)) {
      return exchange.respond(Response.forbidden());
    }
    // A request that is not a valid opening handshake (RFC 6455 4.2.1)
    // gets 400 here, so an adapter's upgradeWebSocket never sees one.
    final acceptKey = webSocketAcceptKey(request);
    if (acceptKey == null) {
      return exchange.respond(
        Response.badRequest(
          body: Body.fromString('Not a WebSocket upgrade request'),
        ),
      );
    }
    final capabilities = _adapter!.capabilities;
    if (capabilities.webSocket) {
      final compression = upgrade.compression;
      final socket = exchange is WebSocketDeflateExchange
          ? exchange.upgradeWebSocket(
              acceptKey,
              deflate: capabilities.webSocketDeflate && compression != null
                  ? negotiateWebSocketDeflate(request, compression)
                  : null,
            )
          : exchange.upgradeWebSocket(acceptKey);
      if (socket is Future<RelicWebSocket>) {
        return socket.then((socket) => _handOver(socket, upgrade));
      }
      _handOver(socket, upgrade);
      return null;
    }
    if (!capabilities.hijack) {
      return exchange.respond(Response.notImplemented());
    }
    // The RFC 6455 opening handshake on a raw channel, for an adapter
    // with no framer of its own.
    return _withChannel(
      exchange,
      (channel) => _frame(channel, acceptKey, upgrade),
    );
  }

  /// A 405 whose `Allow` lists the methods routed on the request's path
  /// other than its own, or GET alone for a request no router matched.
  static Response _methodNotAllowed(Request request) {
    final routed = request.registeredMethods;
    final allowed = routed.isEmpty
        ? const {Method.get}
        : routed.difference({request.method});
    return Response(
      405,
      headers: Headers.build((mh) {
        if (allowed.isEmpty) {
          // An empty set drops the field, and a 405 carries an Allow even
          // when no method is allowed (RFC 9110 10.2.1).
          mh[Headers.allow.key] = const [''];
        } else {
          mh.allow = allowed;
        }
      }),
    );
  }

  /// Hijacks the connection and hands the channel to [use], now or when
  /// the adapter has it.
  static FutureOr<void> _withChannel(
    AdapterExchange exchange,
    FutureOr<void> Function(StreamChannel<Uint8List>) use,
  ) {
    final channel = exchange.hijack();
    if (channel is Future<StreamChannel<Uint8List>>) return channel.then(use);
    use(channel);
    return null;
  }

  void _frame(
    StreamChannel<Uint8List> channel,
    String acceptKey,
    WebSocketUpgrade upgrade,
  ) {
    channel.sink.add(webSocketHandshakeResponse(acceptKey));
    _handOver(FramedWebSocket(channel), upgrade);
  }

  /// Keeps [channel] for the close on shutdown until its sink is done.
  void _keep(StreamChannel<Uint8List> channel) {
    _channels.add(channel);
    unawaited(
      channel.sink.done
          .then((_) {}, onError: (_) {})
          .whenComplete(() => _channels.remove(channel)),
    );
  }

  /// Keeps [socket] for the going-away close until it is done, and gives
  /// it to the handler.
  void _handOver(RelicWebSocket socket, WebSocketUpgrade upgrade) {
    _sockets.add(socket);
    unawaited(socket.done.whenComplete(() => _sockets.remove(socket)));
    upgrade.callback(socket);
  }

  /// The last line of defence. Maps the exceptions handlers are allowed to
  /// let through to their status, logs the rest as a 500, and falls back to
  /// [AdapterExchange.abort] when even the error response cannot be sent,
  /// for example because a streaming response already sent its headers.
  /// Must not throw.
  FutureOr<void> _fail(
    AdapterExchange exchange,
    Request request,
    Object error,
    StackTrace stackTrace,
  ) {
    final Response response;
    switch (error) {
      case final HeaderException e:
        _logError(request, 'Error parsing request headers.\n$e', stackTrace);
        response = _badHeader(e);
      case final FormException e:
        _logError(request, 'Error handling form data.\n$e', stackTrace);
        response = Response(
          e.statusCode,
          headers: switch (e) {
            UnsupportedFormMediaTypeException() ||
            MalformedFormDataException() ||
            FormLimitExceededException() => Headers.build(
              (mh) => mh.connection = const ConnectionHeader.directives([
                ConnectionHeaderType.close,
              ]),
            ),
            // Form accessors throw these after parsing has read the whole body.
            MissingFormFieldException() || InvalidFormFieldException() => null,
          },
          body: Body.fromString(e.message),
        );
      case final MaxBodySizeExceeded e:
        _logError(request, 'Error handling request.\n$e', stackTrace);
        response = Response.contentTooLarge();
      default:
        _logError(
          request,
          'Unhandled error in mounted handler.\n$error',
          stackTrace,
        );
        response = Response.internalServerError();
    }
    return _respondOrAbort(exchange, response);
  }

  static FutureOr<void> _respondOrAbort(
    AdapterExchange exchange,
    Response response,
  ) {
    try {
      final pending = exchange.respond(response);
      if (pending is Future<void>) {
        return pending.catchError((Object _) => exchange.abort());
      }
      return pending;
    } catch (_) {
      exchange.abort();
      return null;
    }
  }

  /// Whether [upgrade] may proceed for [request].
  ///
  /// Compares the host of `Origin` against the host the request was addressed
  /// to. Only the host is compared: a proxy terminating TLS changes both the
  /// scheme and the port the server observes, so comparing those would refuse
  /// ordinary same-site traffic. The host is what differs in the attack.
  ///
  /// A request without `Origin` is allowed, since non-browser clients do not
  /// send one.
  static bool _isOriginAllowed(Request request, WebSocketUpgrade upgrade) {
    if (upgrade.allowAnyOrigin) return true;
    final Uri? origin;
    try {
      origin = request.headers.origin;
    } on Exception {
      return false;
    }
    if (origin == null) return true;
    return origin.host.toLowerCase() == request.url.host.toLowerCase();
  }
}

/// Logs why a request got its 400 before any handler ran.
///
/// Any client can send such a request to any route. The line costs about
/// 6 us, an error log with its stack trace 0.85 ms.
void _logRejected(Object reason) => logMessage('Rejected a request. $reason');

/// The 400 that tells the client which header did not parse.
Response _badHeader(HeaderException error) =>
    Response.badRequest(body: Body.fromString(error.httpResponseBody));

void _logError(Request request, String message, StackTrace stackTrace) {
  final buffer = StringBuffer();
  buffer.write('${request.method} ${request.url.path}');
  if (request.url.query.isNotEmpty) {
    buffer.write('?${request.url.query}');
  }
  buffer.writeln();
  buffer.write(message);

  logMessage(buffer.toString(), stackTrace: stackTrace, type: LoggerType.error);
}

final class _IsolatedRelicServer extends IsolatedObject<RelicServer>
    implements RelicServer {
  _IsolatedRelicServer(Factory<Adapter> adapterFactory)
    : super(() async => _RelicServer(await adapterFactory()));

  @override
  Future<void> close({bool force = false, Duration? grace}) async {
    await evaluate((r) => r.close(force: force, grace: grace));
    await super.close();
    _port = null;
  }

  @override
  Future<void> mountAndStart(Handler handler) async {
    await evaluate((r) => r.mountAndStart(handler));
    _port ??= await evaluate((r) => r.port);
  }

  @override
  Future<ConnectionsInfo> connectionsInfo() =>
      evaluate((r) => r.connectionsInfo());

  int? _port;
  @override
  int get port => _port ?? (throw StateError('Not bound'));
}

final class _MultiIsolateRelicServer implements RelicServer {
  final List<RelicServer> _children;

  _MultiIsolateRelicServer(Factory<Adapter> adapterFactory, int noOfIsolates)
    : assert(noOfIsolates > 1),
      _children = List.generate(
        noOfIsolates,
        (_) => _IsolatedRelicServer(adapterFactory),
      );

  @override
  Future<void> close({bool force = false, Duration? grace}) async {
    final children = List.of(_children);
    _children.clear();
    await children.map((c) => c.close(force: force, grace: grace)).wait;
  }

  @override
  Future<void> mountAndStart(Handler handler) async {
    await _children.map((c) => c.mountAndStart(handler)).wait;
  }

  @override
  Future<ConnectionsInfo> connectionsInfo() async {
    // fold sum over children
    var acc = (active: 0, closing: 0, idle: 0);
    for (final c in _children) {
      final i = await c.connectionsInfo();
      acc = (
        active: acc.active + i.active,
        closing: acc.closing + i.closing,
        idle: acc.idle + i.idle,
      );
    }
    return acc;
  }

  @override
  int get port => _children.first.port;
}
