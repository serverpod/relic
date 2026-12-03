import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io' as io;
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:relic_core/adapter.dart';
import 'package:relic_core/relic_core.dart';
import 'package:stream_channel/stream_channel.dart';
import 'package:web_socket/web_socket.dart';

import 'bindings.dart' as native;
import 'linger_budget.dart';
import 'linger_gate.dart';

part 'native_web_socket.dart';

/// Whether the adapters this isolate binds from now on run each reactor
/// tick on a native thread of its own, which exits when the tick returns.
///
/// For tests, which stand in this way for the Dart VM retiring the threads
/// its isolates ran on. Not exported.
bool debugTickOnNewThreads = false;

/// The limits of a server [NativeAdapter.bind] starts, with the defaults
/// a server gets when none are given.
///
/// A connection may wait [idleTimeout] for the first byte of a request.
/// The rest of the head must arrive within [headerTimeout] of that byte,
/// which bounds a slowloris. [bodyTimeout] and [writeTimeout] are
/// inactivity limits on reading a body and writing a response. A head or
/// a body that times out answers 408 and closes. The other timeouts close
/// without a response. [Duration.zero] disables a limit.
final class NativeOptions {
  /// How many isolates may attach to the server.
  final int reactorCapacity;

  /// A body up to this many bytes is read before the request is handed
  /// over. A larger or chunked one streams to the handler as it arrives.
  final int maxInlineBody;

  /// The listen backlog.
  final int backlog;

  /// The connections accepted at once, 0 for no cap.
  final int maxConnections;

  final Duration idleTimeout;
  final Duration headerTimeout;
  final Duration bodyTimeout;
  final Duration writeTimeout;

  /// A WebSocket message over this many bytes closes the connection with
  /// 1009.
  final int maxWebSocketMessage;

  const NativeOptions({
    this.reactorCapacity = 64,
    this.maxInlineBody = 1 << 20,
    this.backlog = 128,
    this.maxConnections = 0,
    this.idleTimeout = const Duration(seconds: 60),
    this.headerTimeout = const Duration(seconds: 10),
    this.bodyTimeout = const Duration(seconds: 30),
    this.writeTimeout = const Duration(seconds: 30),
    this.maxWebSocketMessage = FramedWebSocket.defaultMaxMessageSize,
  });
}

/// The certificate chain and private key of an HTTPS server, as PEM.
///
/// [certificateChain] has the server's certificate first and any
/// intermediates after it. [privateKey] is a PKCS#8 key, ECDSA on P-256,
/// P-384 or P-521, RSA of at least 2048 bits or Ed25519, or a SEC 1 or
/// PKCS#1 one. An encrypted key takes its [password]: PKCS#8 under PBES2
/// with PBKDF2 and AES-128-CBC or AES-256-CBC, or a key block behind
/// OpenSSL's `DEK-Info` headers with the same ciphers, as `openssl pkcs8`,
/// `openssl genpkey` and `openssl ec -aes256` write them. An empty
/// [password] counts as none. The server speaks TLS 1.3 only, through
/// AWS-LC's libssl, and selects `http/1.1` through ALPN. A client that
/// offers only other protocols is refused.
///
/// With [clientAuthorities], the CA certificates a client certificate must
/// chain to, the handshake requires a client certificate. A client without
/// one, or with one that does not chain to them, is refused. A handler does
/// not see the certificate, only that the connection passed the check.
final class NativeTls {
  final List<int> certificateChain;
  final List<int> privateKey;
  final String? password;
  final List<int>? clientAuthorities;

  const NativeTls({
    required this.certificateChain,
    required this.privateKey,
    this.password,
    this.clientAuthorities,
  });

  /// Reads each PEM from a file. [password] is the password itself.
  NativeTls.fromFiles({
    required String certificateChain,
    required String privateKey,
    String? password,
    String? clientAuthorities,
  }) : this(
         certificateChain: io.File(certificateChain).readAsBytesSync(),
         privateKey: io.File(privateKey).readAsBytesSync(),
         password: password,
         clientAuthorities: clientAuthorities == null
             ? null
             : io.File(clientAuthorities).readAsBytesSync(),
       );
}

/// Mirrors `BindFailure` in src/abi.zig.
enum _BindFailure {
  none,
  bind,
  certificateChain,
  privateKey,
  clientAuthorities,
  tlsMismatch,
  password,
}

/// An [Adapter] backed by the Zig HTTP server under `src/`.
///
/// The native side accepts connections on a thread of its own. It parses
/// requests and writes responses on this isolate's thread while [_drain]
/// ticks it. Each request reaches this isolate as one [NativeExchange]
/// through a queue, with one wake per idle-to-busy transition, and goes
/// back as encoded bytes the native side writes.
///
/// Several isolates share one server by passing [bind] the same group.
/// The first bind creates it, later binds attach to it, and the last
/// [close] stops it. `serveNative` mints a group per call.
final class NativeAdapter implements Adapter {
  final Pointer<Void> _server;
  final Pointer<Void> _reactor;
  final int _slot;
  final RawReceivePort _wake;
  final io.InternetAddress address;
  final int _port;
  final _exchangesOut = calloc<Pointer<native.ExchangeView>>(_batchSize);
  final _eventsOut = calloc<Size>(_batchSize);

  /// Scratch for the three results of relic_read_chunk, reused by every
  /// pull. A pull never re-enters.
  final _chunkData = calloc<Pointer<Uint8>>();
  final _chunkLength = calloc<Size>();
  final _chunkStatus = calloc<Uint8>();

  /// The exchanges a handler has not answered. Each exchange is its own
  /// link, so one comes and goes with a few field writes.
  final _inFlight = LinkedList<NativeExchange>();

  /// The exchanges whose connection a handler took over, as a raw channel
  /// or a WebSocket.
  ///
  /// A graceful close does not wait for them. A forced close aborts them.
  final _hijacked = LinkedList<NativeExchange>();

  /// Exchanges by the address of their native view, for the events the
  /// native side posts about one exchange. Only those that can get one
  /// are listed, see [NativeExchange._expectEvents].
  final _byAddress = <int, NativeExchange>{};
  ExchangeSink? _sink;
  var _closing = false;
  var _closed = false;
  Completer<void>? _drained;

  /// Exchanges taken per poll.
  static const _batchSize = 64;

  /// Ticks with work per turn before the drain yields to the event loop,
  /// so timers and other I/O get a turn while requests keep coming.
  static const _batchesPerTurn = 4;

  /// The most bytes a WebSocket message from a peer may have.
  final int _maxWebSocketMessage;

  final bool _tickOnNewThreads = debugTickOnNewThreads;

  NativeAdapter._(
    this._server,
    this._reactor,
    this._wake,
    this.address,
    this._maxWebSocketMessage,
  ) : _port = native.serverPort(_server),
      _slot = native.reactorSlot(_reactor),
      _scheme = native.serverSecure(_server) ? 'https' : 'http',
      _authority = _listenerAuthority(address, native.serverPort(_server));

  /// The scheme of a request whose target names none.
  final String _scheme;

  /// The authority of a request without a Host, which HTTP/1.0 allows. It
  /// is the listener itself, bracketed when IPv6.
  final String _authority;

  static String _listenerAuthority(io.InternetAddress address, int port) =>
      Host(address.address, port).encode();

  /// Binds a server on [address] and [port], or joins the one another
  /// isolate created for [group].
  ///
  /// The adapter's reactor runs on this isolate's thread, in ticks the
  /// adapter drives from its event loop. [options] are the server's
  /// limits, see [NativeOptions]. [v6Only] keeps an IPv6 listener from
  /// taking IPv4 clients, as in dart:io. With [tls] the server speaks
  /// HTTPS, see [NativeTls]. An isolate that joins a group gets the server
  /// as the first bind made it, and must pass [tls] as that bind did, byte
  /// for byte. A certificate or key renewed on disk since counts, and takes
  /// a process restart to pick up.
  ///
  /// Throws [UnsupportedError] on a platform without the native library,
  /// [io.TlsException] when [tls] cannot be used, [io.SocketException]
  /// when the port cannot be bound, and [StateError] when the joined
  /// server was bound with other TLS settings than [tls].
  static Future<NativeAdapter> bind(
    io.InternetAddress address, {
    int port = 0,
    bool v6Only = false,
    String? group,
    NativeOptions options = const NativeOptions(),
    NativeTls? tls,
  }) async {
    _initDartApi();
    final nativeOptions = calloc<native.Options>();
    final ip = address.address.toNativeUtf8();
    final groupText = group?.toNativeUtf8() ?? nullptr;
    final pem = tls == null ? nullptr : calloc<native.TlsPem>();
    final chain = _nativeCopy(tls?.certificateChain);
    final key = _nativeCopy(tls?.privateKey);
    final keyLen = tls?.privateKey.length ?? 0;
    final password = tls?.password;
    final passwordBytes = password == null || password.isEmpty
        ? null
        : utf8.encode(password);
    final passwordLen = passwordBytes?.length ?? 0;
    final passwordCopy = _nativeCopy(passwordBytes);
    final authorities = _nativeCopy(tls?.clientAuthorities);
    final failure = calloc<Uint8>();
    final Pointer<Void> server;
    final _BindFailure why;
    try {
      if (tls != null) {
        pem.ref
          ..certificateChain = chain
          ..certificateChainLen = tls.certificateChain.length
          ..privateKey = key
          ..privateKeyLen = keyLen
          ..password = passwordCopy
          ..passwordLen = passwordLen
          ..clientAuthorities = authorities
          ..clientAuthoritiesLen = tls.clientAuthorities?.length ?? 0;
      }
      nativeOptions.ref
        ..reactorCapacity = options.reactorCapacity
        ..backlog = options.backlog
        ..maxConnections = options.maxConnections
        ..maxInlineBody = options.maxInlineBody
        ..idleTimeoutMs = options.idleTimeout.inMilliseconds
        ..headerTimeoutMs = options.headerTimeout.inMilliseconds
        ..bodyTimeoutMs = options.bodyTimeout.inMilliseconds
        ..writeTimeoutMs = options.writeTimeout.inMilliseconds
        ..v6Only = v6Only;
      server = native.serverBind(
        groupText.cast(),
        ip.cast(),
        port,
        nativeOptions,
        pem,
        failure,
      );
      why = _BindFailure.values[failure.value];
    } finally {
      calloc.free(nativeOptions);
      calloc.free(ip);
      if (groupText != nullptr) calloc.free(groupText);
      if (pem != nullptr) calloc.free(pem);
      if (chain != nullptr) calloc.free(chain);
      // The native copies and the UTF-8 password are zeroed before the
      // free. The caller's list and string stay in the heap regardless.
      if (key != nullptr) {
        key.asTypedList(keyLen).fillRange(0, keyLen, 0);
        calloc.free(key);
      }
      if (passwordCopy != nullptr) {
        passwordCopy.asTypedList(passwordLen).fillRange(0, passwordLen, 0);
        passwordBytes?.fillRange(0, passwordLen, 0);
        calloc.free(passwordCopy);
      }
      if (authorities != nullptr) calloc.free(authorities);
      calloc.free(failure);
    }
    if (server == nullptr) {
      throw switch (why) {
        _BindFailure.certificateChain => const io.TlsException(
          'relic_native: the certificate chain has no certificate, or one '
          'that is expired, unreadable or repeats a subject',
        ),
        _BindFailure.privateKey => const io.TlsException(
          'relic_native: the private key is not a PKCS#8, SEC 1 or PKCS#1 key '
          'of a kind the TLS library signs with, or is encrypted in a form '
          'other than PBES2 with PBKDF2 and AES-128-CBC or AES-256-CBC, or '
          'DEK-Info with those ciphers',
        ),
        _BindFailure.password => const io.TlsException(
          'relic_native: the private key is encrypted and the password is '
          'missing or wrong, or it is in the clear and a password was given',
        ),
        _BindFailure.clientAuthorities => const io.TlsException(
          'relic_native: the client authorities hold no certificate, or '
          'one that is expired, unreadable, not a CA or repeats a subject',
        ),
        _BindFailure.tlsMismatch => StateError(
          'relic_native: the server for group "$group" was bound with '
          'other TLS settings. A certificate or key that changed on disk '
          'since counts, until the process restarts',
        ),
        _BindFailure.none || _BindFailure.bind => io.SocketException(
          'relic_native could not bind',
          address: address,
          port: port,
        ),
      };
    }
    final wake = RawReceivePort(null, 'relic_native');
    final reactor = native.reactorCreate(server, wake.sendPort.nativePort);
    if (reactor == nullptr) {
      wake.close();
      throw StateError(
        'relic_native: every reactor slot of the server for group "$group" '
        'is taken (reactorCapacity: ${options.reactorCapacity})',
      );
    }
    return NativeAdapter._(
      server,
      reactor,
      wake,
      address,
      options.maxWebSocketMessage,
    );
  }

  /// [bytes] in native memory the caller frees, or null for null. Never
  /// null for an empty list, since the native side takes a non-null
  /// pointer with the length.
  static Pointer<Uint8> _nativeCopy(List<int>? bytes) {
    if (bytes == null) return nullptr;
    final copy = calloc<Uint8>(max(bytes.length, 1));
    copy.asTypedList(bytes.length).setAll(0, bytes);
    return copy;
  }

  static var _dartApiReady = false;

  static void _initDartApi() {
    if (_dartApiReady) return;
    final int rc;
    try {
      rc = native.initDartApi(NativeApi.initializeApiDLData);
    } on ArgumentError catch (e) {
      throw UnsupportedError(
        'relic_native has no native library for this platform: $e',
      );
    }
    if (rc != 0) {
      throw StateError('relic_native: Dart_InitializeApiDL failed ($rc)');
    }
    _dartApiReady = true;
  }

  @override
  AdapterCapabilities get capabilities => const AdapterCapabilities(
    hijack: true,
    webSocket: true,
    webSocketDeflate: true,
  );

  @override
  List<Listener> get listeners => [
    Listener(address: address.address, port: _port),
  ];

  @override
  void start(ExchangeSink sink) {
    if (_sink != null) throw StateError('start was already called');
    _sink = sink;
    // 0 comes from the waiter thread when the loop has events or a timer
    // is due. 1 comes from this isolate, a drain it scheduled on itself.
    // A raw port's handler runs in whatever zone is current when the
    // message lands, so bind it to the zone that started the server. That
    // is where handlers expect to run, as with dart:io's listen.
    final zone = Zone.current;
    _wake.handler = (_) => zone.runGuarded(_drain);
    _scheduleDrain();
  }

  /// Turns given to the event loop in a row while handlers wait on their
  /// own I/O and nothing new arrives, before the isolate parks.
  ///
  /// Each yield is a drain that ticks once and re-posts itself, so the
  /// bound caps how long a handler waiting on slow I/O keeps the isolate
  /// spinning. Parking at once instead puts every next request behind a
  /// wake from the waiter thread. Counts from zero again after a park.
  var _idleYields = 0;
  static const _maxIdleYields = 4;

  var _drainScheduled = false;

  /// Whether [_drain] is running.
  var _inDrain = false;

  /// Whether something was handed to the native side since the drain's
  /// last tick, such as a response a sync handler wrote.
  ///
  /// The next tick acts on it. Meaningless outside [_drain].
  var _drainAgain = false;

  /// Set by a close called from inside the drain, which the drain
  /// completes on its way out.
  Completer<void>? _drainReturned;

  /// Schedules a tick for something handed to the native side that the
  /// reactor acts on at its next pass.
  ///
  /// Called from inside the drain, as by a sync handler answering, the
  /// drain takes it on its next batch. From anywhere else it is a turn of
  /// the event loop away, as a message to this isolate's own port. A zero
  /// Timer would go through the dart:io event handler thread and back,
  /// 10 us on that thread per hop. The port message stays in this isolate.
  void _scheduleDrain() {
    if (_closed) return;
    if (_inDrain) {
      _drainAgain = true;
      return;
    }
    if (_drainScheduled) return;
    _drainScheduled = true;
    _wake.sendPort.send(1);
  }

  /// Ticks the reactor until it has nothing left, then arms the waiter.
  ///
  /// It hands back to the event loop earlier once a handler has an answer
  /// pending, or after a few batches, so timers and the handlers' own I/O
  /// get a turn.
  void _drain() {
    _drainScheduled = false;
    final sink = _sink;
    if (sink == null || _closed) return;
    _inDrain = true;
    var handedOver = false;
    var parked = false;
    var batches = 0;
    // The microseconds the next tick waits in the kernel for a request.
    var linger = 0;
    try {
      while (true) {
        _drainAgain = false;
        final lingered = linger > 0;
        final tick = lingered ? _lingerTick(linger) : _tick(0);
        linger = 0;
        final n = tick.count;
        final pending = tick.pending;
        final handed = _handOver(n, sink);
        if (handed) handedOver = true;
        // An event is a catch as much as a request is. The messages of a
        // WebSocket come as events alone.
        if (lingered) _lingerGate.record(caught: n > 0 || handed);
        final queued = _drainAgain;
        if (n > 0 || handedOver) _idleYields = 0;
        // Requests that went to async handlers get their answers after the
        // drain returns, so another tick now would come back empty.
        final onlyAsync = n > 0 && handedOver && !queued && !pending;
        if (onlyAsync) break;
        final busy = n > 0 || queued || pending;
        if (busy) {
          if (++batches == _batchesPerTurn) break;
          // A wait caught these requests, so the next one is a pause away
          // too. The tick that sends their answers waits for it, which
          // saves the tick that would poll in between and find nothing.
          if (lingered && !handedOver && _inFlight.isEmpty) {
            linger = _lingerWait();
          }
          continue;
        }
        // Answers handed over this turn come from microtasks. End the turn
        // so they run.
        if (handedOver) break;
        // Handlers wait on I/O that reaches the isolate through the event
        // loop, which a tick waiting in the kernel would hold.
        if (_inFlight.isNotEmpty) {
          if (_idleYields < _maxIdleYields) {
            _idleYields++;
            break;
          }
          _idleYields = 0;
          native.reactorWait(_reactor);
          parked = true;
          return;
        }
        // A short wait catches the next request without the waiter's thread
        // handoff. The drain parks when one just came back with nothing, or
        // when lingers have stopped catching.
        if (!lingered) linger = _lingerWait();
        if (linger == 0) {
          native.reactorWait(_reactor);
          parked = true;
          return;
        }
      }
    } finally {
      _inDrain = false;
      _settle(_drainReturned);
      // A throw ends the turn too, and nothing else would run the
      // reactor again.
      if (!parked) _scheduleDrain();
    }
  }

  /// One reactor tick, which waits at most [waitUs] microseconds in the
  /// kernel.
  native.TickResult _tick(int waitUs) => native.TickResult(
    _tickOnNewThreads
        ? native.reactorTickOnNewThread(
            _reactor,
            waitUs,
            _exchangesOut,
            _batchSize,
          )
        : waitUs == 0
        ? native.reactorTickNow(_reactor, 0, _exchangesOut, _batchSize)
        : native.reactorTick(_reactor, waitUs, _exchangesOut, _batchSize),
  );

  /// The microseconds a drain that has gone idle lingers, or 0 when it
  /// parks at once.
  ///
  /// [_lingerTick] must follow at once when this is not 0.
  int _lingerWait() {
    if (!_lingerGate.admit()) return 0;
    return _lingerBudget.take(native.reactorClock(_reactor));
  }

  /// One reactor tick that waits in the kernel for a request, for the
  /// [wait] microseconds [_lingerWait] gave it.
  ///
  /// The drain lingers only with no exchange in flight. A WebSocket or
  /// hijacked connection is not in flight once [_tookOver] has it, so its
  /// handler can wait behind a linger. The linger holds the event loop
  /// for that long.
  native.TickResult _lingerTick(int wait) {
    final tick = _tick(wait);
    _lingerBudget.held(native.reactorTickTook(_reactor));
    return tick;
  }

  final _lingerGate = LingerGate();

  /// The budget for the drain's lingers, on the reactor's clock, so a linger
  /// costs no clock read here.
  final _lingerBudget = LingerBudget();

  /// Hands what a tick produced to Dart, events first, then the [n] new
  /// exchanges. True when a handler is still at work on one of them.
  ///
  /// A frame the tick has freed posts the last event of a connection. A
  /// sync handler of a new exchange may hold that connection as a
  /// WebSocket or a raw channel and write to it. The event moves the
  /// connection on first, so the write finds it gone and not the frame.
  ///
  /// An event for an exchange of this same tick finds no listing yet and
  /// is dropped. The body stream pulls what is queued when it is listened
  /// to, and every later chunk posts an event of its own.
  bool _handOver(int n, ExchangeSink sink) {
    final events = _dispatchEvents();
    final exchanges = _takeExchanges(n, sink);
    return events || exchanges;
  }

  /// Hands [n] new exchanges to [sink]. True when an async handler is
  /// still at work on one of them.
  bool _takeExchanges(int n, ExchangeSink sink) {
    var async = false;
    for (var i = 0; i < n; i++) {
      final exchange = NativeExchange._(this, _exchangesOut[i]);
      _inFlight.add(exchange);
      if (exchange._bodyStreamed) exchange._expectEvents();
      final pending = sink(exchange);
      if (pending is Future<void>) {
        async = true;
        unawaited(pending);
      }
    }
    return async;
  }

  /// Hands the events the native side posted to their exchanges. True when
  /// there was at least one.
  ///
  /// An event is the address of a view, with the low bit set for the last
  /// event of a WebSocket or hijacked connection, whose view is about to
  /// die. A tick's last events come first, so a plain one never finds a
  /// dead view.
  bool _dispatchEvents() {
    var any = false;
    while (true) {
      final m = native.reactorEvents(_reactor, _eventsOut, _batchSize);
      if (m > 0) any = true;
      for (var i = 0; i < m; i++) {
        final tagged = _eventsOut[i];
        final exchange = _byAddress[tagged & ~1];
        if (exchange == null) continue;
        // The native side has let go of these events, so one that throws,
        // as a handler's own stream subscription may, must not cost the
        // rest. A last event among them is all that tells an exchange its
        // frame is gone.
        try {
          exchange._onEvent(last: tagged & 1 != 0);
        } catch (error, stackTrace) {
          Zone.current.handleUncaughtError(error, stackTrace);
        }
      }
      if (m < _batchSize) return any;
    }
  }

  void _finished(NativeExchange exchange) {
    // The list it is in, [_inFlight] or [_hijacked].
    exchange.list?.remove(exchange);
    if (exchange._expectsEvents) _byAddress.remove(exchange._address);
    if (_inFlight.isEmpty) _settle(_drained);
  }

  /// Completes a close-path waiter the first time its set empties. A
  /// connection that ends later, while the close aborts the rest, finds
  /// it completed.
  static void _settle(Completer<void>? waiter) {
    if (waiter != null && !waiter.isCompleted) waiter.complete();
  }

  /// Records that [exchange] became a raw channel. The drain no longer
  /// waits for it, and the close path takes it down with the other
  /// connections.
  void _tookOver(NativeExchange exchange) {
    _inFlight.remove(exchange);
    _hijacked.add(exchange);
    if (_inFlight.isEmpty) _settle(_drained);
  }

  @override
  Future<void> close({bool force = false}) async {
    if (!_closing) {
      _closing = true;
      // The stop goes first, so the rest of a drain turn accepts nothing.
      native.reactorStop(_reactor);
      if (_inDrain) {
        // A handler is closing its own server. The drain's batch still
        // reads the buffers that a forced close frees below.
        final returned = _drainReturned = Completer<void>();
        await returned.future;
      }
      // The idle connections unwind on a tick.
      _scheduleDrain();
    }
    if (!force) {
      if (_inFlight.isNotEmpty) await (_drained ??= Completer<void>()).future;
      await _written();
      return;
    }
    if (_closed) return _closedFuture.future;
    _closed = true;
    for (final exchange in _inFlight.toList()) {
      exchange.abort();
    }
    for (final exchange in _hijacked.toList()) {
      exchange.abort();
    }
    _wake.close();
    // Blocks while the connections unwind.
    native.reactorDestroy(_reactor);
    calloc.free(_exchangesOut);
    calloc.free(_eventsOut);
    calloc.free(_chunkData);
    calloc.free(_chunkLength);
    calloc.free(_chunkStatus);
    _closedFuture.complete();
  }

  final _closedFuture = Completer<void>();

  /// Waits until the native side has written every response Dart gave it.
  ///
  /// The wait leaves out the hijacked connections, which the close path
  /// ends.
  Future<void> _written() async {
    while (!_closed && native.reactorActive(_reactor) > _hijacked.length) {
      _scheduleDrain();
      await Future<void>.delayed(const Duration(milliseconds: 1));
    }
  }

  /// The server's connections, reported by one isolate.
  ///
  /// The isolates of one group share one native server, and the core sums
  /// their reports. The lowest attached isolate reports the server-wide
  /// counts and the others report zero, so the sum is one snapshot.
  @override
  ConnectionsInfo get connectionsInfo {
    if (_closed) return (active: 0, closing: 0, idle: 0);
    final stats = calloc<native.Stats>();
    try {
      native.serverStats(_server, stats);
      if (stats.ref.firstAttached != _slot) {
        return (active: 0, closing: 0, idle: 0);
      }
      return (active: stats.ref.active, closing: 0, idle: stats.ref.idle);
    } finally {
      calloc.free(stats);
    }
  }
}

/// The stage of an exchange between its request and the native side
/// freeing it.
///
/// Every stage but [ended] has a live view.
enum _Stage {
  /// Not answered yet.
  pending,

  /// The head went out and the body streams from Dart.
  streaming,

  /// A raw channel after [NativeExchange.hijack].
  raw,

  /// The raw channel's sink was closed and the native side flushes.
  /// Nothing is read from the view until its last event.
  rawClosing,

  /// A WebSocket after [NativeExchange.upgradeWebSocket].
  webSocket,

  /// Answered, aborted or gone. The view is null.
  ended,
}

/// One request received by the native side and the response that goes back.
///
/// The constructor copies everything the request side needs out of native
/// memory, so the [Request] built from it is plain Dart data with no
/// lifetime tied to the connection. A streamed body is the exception. Its
/// chunks are pulled while the handler runs.
///
/// The object stays within 240 bytes, the most the Dart VM allocates
/// inline. On a 64-bit target that is 29 fields, with the links and the
/// type argument of [LinkedListEntry] and the fields of [ExchangeEndState]
/// counted. A bigger one is allocated by a call into the runtime, once a
/// request. An AOT micro-test put that at 68 ns an object against 25 ns.
/// The exchange packs its small numbers and flags into [_bits] to stay
/// within the 29.
final class NativeExchange extends LinkedListEntry<NativeExchange>
    with ExchangeEndState
    implements AdapterExchange {
  final NativeAdapter _adapter;

  /// The native view, null once the native side has freed the exchange or
  /// is about to, which is [_Stage.ended].
  Pointer<native.ExchangeView>? _view;
  final int _address;
  var _stage = _Stage.pending;

  _RawSink? _rawSink;

  /// The request body handed to the handler, to tell whether it read it.
  Body? _bodyObject;

  NativeWebSocket? _webSocket;

  Completer<void>? _cancelled;

  /// The request's small numbers and the exchange's flags in one word.
  ///
  /// The word is the view's own, `ExchangeBits` in src/abi.zig, and the
  /// constants below name its bits. The method takes the low byte. The
  /// native side leaves [_bodyReadBit] and [_expectsEventsBit] clear, and
  /// only they are set after the constructor.
  int _bits;
  static const _versionShift = 8;
  static const _remotePortShift = 16;
  static const _localPortShift = 32;
  static const _keepAliveBit = 1 << 48;
  static const _bodyStreamedBit = 1 << 49;
  static const _bodyReadBit = 1 << 50;
  static const _expectsEventsBit = 1 << 51;
  static const _remoteV6Bit = 1 << 52;

  int get _method => _bits & 0xff;
  int get _version => (_bits >> _versionShift) & 0xff;
  int get _remotePort => (_bits >> _remotePortShift) & 0xffff;
  int get _localPort => (_bits >> _localPortShift) & 0xffff;
  bool get _keepAlive => _bits & _keepAliveBit != 0;
  bool get _bodyStreamed => _bits & _bodyStreamedBit != 0;

  /// The two words of the view that hold the remote address.
  ///
  /// Its bytes are built when the connection info is asked for.
  final int _remoteLow;
  final int _remoteHigh;
  final Uint8List _head;
  final Int32List _slots;
  final int _targetOff;
  final int _targetLen;
  final Uint8List? _body;
  final int _bodyLen;

  /// The inbound body stream, while a streamed request body is being
  /// pulled.
  StreamController<Uint8List>? _inbound;

  /// Whether the streamed request body was pulled to its end.
  bool get _bodyRead => _bits & _bodyReadBit != 0;

  /// The outbound body subscription, while a streamed response goes out.
  StreamSubscription<Uint8List>? _outbound;
  var _outSent = 0;

  /// The outbound chunks handed over and not yet written at which the
  /// stream pauses until the native side catches up.
  static const _outWindow = 8;

  static final _noBytes = Uint8List(0);

  NativeExchange._(NativeAdapter adapter, Pointer<native.ExchangeView> view)
    : this._from(adapter, view, view.ref);

  /// Reads the view once, since every `ref` builds a struct view of its own.
  NativeExchange._from(
    this._adapter,
    Pointer<native.ExchangeView> view,
    native.ExchangeView ref,
  ) : _view = view,
      _address = view.address,
      _bits = ref.bits,
      _remoteLow = ref.remoteAddrLow,
      _remoteHigh = ref.remoteAddrHigh,
      _head = Uint8List.fromList(ref.head.asTypedList(ref.headLen)),
      _slots = Int32List.fromList(
        ref.headers.cast<Int32>().asTypedList(ref.headerCount * 4),
      ),
      _targetOff = ref.targetOff,
      _targetLen = ref.targetLen,
      _bodyLen = ref.bodyLen,
      _body = ref.body == nullptr || ref.bodyLen == 0
          ? null
          : Uint8List.fromList(ref.body.asTypedList(ref.bodyLen)) {
    assert(_bits & (_bodyReadBit | _expectsEventsBit) == 0);
  }

  /// The remote address, 4 bytes of IPv4 or 16 of IPv6 in network order.
  Uint8List _addressBytes() {
    final words = ByteData(16)
      ..setUint64(0, _remoteLow, Endian.host)
      ..setUint64(8, _remoteHigh, Endian.host);
    return words.buffer.asUint8List(0, _bits & _remoteV6Bit == 0 ? 4 : 16);
  }

  @override
  HttpProtocol get protocol =>
      _version == 0 ? HttpProtocol.http10 : HttpProtocol.http11;

  Method get method => _methods[_method];

  /// Indexed by `dartMethod` of src/http.zig.
  static const _methods = [
    Method.get,
    Method.head,
    Method.post,
    Method.put,
    Method.delete,
    Method.connect,
    Method.options,
    Method.trace,
    Method.patch,
  ];

  @override
  Request toRequest(RequestFactory create) {
    final headers = Headers.fromStore(ByteHeaderStore(_head, _slots));
    final RequestTarget target;
    String? scheme;
    String? authority;
    if (_targetLen != 0 && _head[_targetOff] == 0x2f) {
      target = RequestTarget.fromHead(
        _head,
        _targetOff,
        _targetOff + _targetLen,
      );
    } else {
      (target, scheme, authority) = _parseAbsoluteTarget();
    }
    return create(
      method,
      this,
      target: target..validate(),
      authority:
          authority ?? headers.value(HeaderName.host) ?? _adapter._authority,
      scheme: scheme ?? _adapter._scheme,
      headers: headers,
      body: _bodyObject = Body(
        bytes: _body,
        stream: _body == null && _bodyStreamed ? _inboundStream() : null,
        // A chunked body has no declared length.
        contentLength: _bodyStreamed && _bodyLen != 0 ? _bodyLen : null,
      ),
      lazyConnectionInfo: _connectionInfo,
    );
  }

  ConnectionInfo _connectionInfo() => ConnectionInfo(
    remote: SocketAddress(
      address: IPAddress.fromBytes(_addressBytes()),
      port: _remotePort,
    ),
    localPort: _localPort,
  );

  /// A target that does not start with `/` as a [RequestTarget], with the
  /// scheme and authority its absolute form carries.
  ///
  /// An origin server uses those over the Host header (RFC 9112 3.2.2).
  /// The fragment and decoding checks are the target's own. The asterisk
  /// and authority forms are not served. They throw, and the core answers
  /// 400, as the dart:io adapter does.
  (RequestTarget, String, String) _parseAbsoluteTarget() {
    final end = _targetOff + _targetLen;
    final text = String.fromCharCodes(_head, _targetOff, end);
    final schemeEnd = text.indexOf('://');
    if (schemeEnd <= 0 ||
        !_schemePattern.hasMatch(text.substring(0, schemeEnd))) {
      throw FormatException(
        'Not an origin-form or absolute-form request target',
        text,
      );
    }
    final scheme = text.substring(0, schemeEnd).toLowerCase();
    var authorityEnd = schemeEnd + 3;
    while (authorityEnd < text.length &&
        text.codeUnitAt(authorityEnd) != 0x2f &&
        text.codeUnitAt(authorityEnd) != 0x3f) {
      authorityEnd++;
    }
    final authority = text.substring(schemeEnd + 3, authorityEnd);
    if (authority.isEmpty) {
      throw FormatException(
        'An absolute-form request target has an authority',
        text,
      );
    }
    final pathStart = _targetOff + authorityEnd;
    // An empty path is the root, and what follows it is the query.
    final target = pathStart == end
        ? RequestTarget.fromBytes(_rootPath)
        : _head[pathStart] == 0x3f
        ? RequestTarget.fromBytes(
            _rootPath,
            Uint8List.sublistView(_head, pathStart + 1, end),
          )
        : RequestTarget.fromHead(_head, pathStart, end);
    return (target, scheme, authority);
  }

  static final _schemePattern = RegExp(r'^[A-Za-z][A-Za-z0-9+.-]*$');
  static final _rootPath = Uint8List.fromList([0x2f]);

  /// The streamed request body, pulled from the native inbound queue as
  /// the listener wants it. Pausing the stream stops the pulling, which
  /// stops the credit, which stops the reading ahead.
  Stream<Uint8List> _inboundStream() {
    final controller = StreamController<Uint8List>(
      onListen: _pullInbound,
      onResume: _pullInbound,
    );
    _inbound = controller;
    return controller.stream;
  }

  void _pullInbound() {
    final controller = _inbound;
    if (controller == null || controller.isClosed) return;
    final view = _stage == _Stage.webSocket ? null : _view;
    if (view == null) {
      // Answered before the body was read. The native side drains the
      // rest or closes the connection (max_discard in src/http.zig).
      unawaited(controller.close());
      return;
    }
    final data = _adapter._chunkData;
    final length = _adapter._chunkLength;
    final status = _adapter._chunkStatus;
    try {
      while (!controller.isPaused && !controller.isClosed) {
        if (native.readChunk(view, data, length, status) == 0) return;
        final pointer = data.value;
        if (pointer != nullptr) {
          final chunk = Uint8List.fromList(pointer.asTypedList(length.value));
          native.free(pointer, length.value);
          controller.add(chunk);
        }
        switch (status.value) {
          case 1:
            _bits |= _bodyReadBit;
            unawaited(controller.close());
          case 2:
            controller.addError(
              const io.SocketException('The request body ended early'),
            );
            unawaited(controller.close());
        }
      }
    } finally {
      // Credit went back to the reader, which the next tick acts on.
      _adapter._scheduleDrain();
    }
  }

  /// Sends [response]. One to an exchange the adapter already aborted, or
  /// whose peer hung up, goes nowhere without error, since the handler
  /// could not know. A second response to an answered exchange throws.
  @override
  FutureOr<void> respond(Response response) {
    if (_stage != _Stage.pending) {
      if (end == ExchangeEnd.aborted || end == ExchangeEnd.cancelledByPeer) {
        return null;
      }
      throw StateError('The exchange was already answered');
    }
    final framing = ResponseFraming.of(
      response,
      head: method == Method.head,
      protocol: protocol,
      keepAlive: _keepAlive,
      stampDate: true,
    );
    final body = response.body;
    final bytes = body.bytes;
    if (!framing.sendBody || bytes != null || body.contentLength == 0) {
      // Nothing to stream. A body is read once, sent or not.
      body.consume();
      _write(
        response,
        framing,
        framing.sendBody ? bytes ?? _noBytes : _noBytes,
      );
      return null;
    }
    return _stream(response, framing);
  }

  void _write(Response response, ResponseFraming framing, Uint8List bytes) {
    final head = ResponseHead(response, framing);
    if (_writeInline(head, framing, bytes)) return;
    final (headBuffer, headLength) = _nativeHead(head);
    final view = _takeView(_Stage.ended);
    view.ref.dateOff = _dateOff(head);
    var bodyBuffer = nullptr.cast<Uint8>();
    if (bytes.isNotEmpty) bodyBuffer = _nativeCopy(bytes);
    native.respond(
      view,
      headBuffer,
      head.bound,
      headLength,
      bodyBuffer,
      bytes.length,
      framing.closeAfter,
    );
    _adapter._scheduleDrain();
    _finish(ExchangeEnd.completed);
  }

  /// Sends the head now and the body as its stream produces it, chunked
  /// on the wire when the length is unknown.
  ///
  /// Completes when the last chunk was handed over. Fails when the body
  /// stream failed, and the connection drops then, since the message
  /// cannot be finished.
  Future<void> _stream(Response response, ResponseFraming framing) {
    final body = response.body;
    // Read before the head goes out. A body that was already read throws
    // here, while the exchange is still open for the 500.
    final chunks = body.read();
    // The view is taken last. A head that does not encode leaves the
    // exchange open for the 500 the core sends next.
    final head = ResponseHead(response, framing);
    final (headBuffer, headLength) = _nativeHead(head);
    final view = _takeView(_Stage.streaming);
    view.ref.dateOff = _dateOff(head);
    _expectEvents();
    native.respondStream(
      view,
      headBuffer,
      head.bound,
      headLength,
      framing.closeAfter,
      framing.chunked,
    );
    _adapter._scheduleDrain();
    final finished = _streamDone = Completer<void>();
    _outbound = chunks.listen(
      (chunk) {
        if (chunk.isEmpty) return;
        final buffer = _nativeCopy(chunk);
        _adapter._scheduleDrain();
        if (!native.writeChunk(view, buffer, chunk.length)) {
          native.free(buffer, chunk.length);
          _failStream(view, StateError('relic_native: out of memory'));
          return;
        }
        _outSent++;
        if (_outSent - view.ref.chunksWritten >= _outWindow) {
          _outbound?.pause();
        }
      },
      onDone: () {
        _outbound = null;
        native.finishStream(view, true);
        _adapter._scheduleDrain();
        _finish(ExchangeEnd.completed);
        finished.complete();
      },
      onError: (Object error, StackTrace stackTrace) {
        _failStream(view, error, stackTrace);
      },
      cancelOnError: true,
    );
    return finished.future;
  }

  /// The future [respond] returned for a streamed response, while the
  /// stream is being written.
  Completer<void>? _streamDone;

  /// Ends a streamed response that cannot be finished. The native side
  /// drops the connection. The respond that streamed it fails with
  /// [error], or with the dropped connection when the body itself was
  /// fine.
  void _failStream(
    Pointer<native.ExchangeView> view, [
    Object? error,
    StackTrace? stackTrace,
  ]) {
    unawaited(_outbound?.cancel());
    _outbound = null;
    native.finishStream(view, false);
    _adapter._scheduleDrain();
    _finish(ExchangeEnd.aborted);
    final done = _streamDone;
    _streamDone = null;
    if (done != null && !done.isCompleted) {
      done.completeError(
        error ??
            const io.SocketException(
              'The connection closed before the body was sent',
            ),
        stackTrace,
      );
    }
  }

  /// Encodes the head and [bytes] straight into the connection's write
  /// buffer when both fit, which spares the two allocations and the copy
  /// of the other path. False when they do not fit or the buffer is in
  /// use. As there, the view is taken last.
  bool _writeInline(
    ResponseHead head,
    ResponseFraming framing,
    Uint8List bytes,
  ) {
    final pending = _view;
    if (pending == null) return false;
    final ref = pending.ref;
    final scratch = ref.scratch;
    final capacity = ref.scratchCap;
    if (scratch == nullptr || head.bound + bytes.length > capacity) {
      return false;
    }
    final out = scratch.asTypedList(capacity);
    final headLength = head.writeTo(out);
    out.setRange(headLength, headLength + bytes.length, bytes);
    ref.dateOff = _dateOff(head);
    native.respondInline(
      _takeView(_Stage.ended),
      headLength + bytes.length,
      framing.closeAfter,
    );
    _adapter._scheduleDrain();
    _finish(ExchangeEnd.completed);
    return true;
  }

  /// The view's `date_off` for [head]: where the native side stamps the
  /// date at send time, or 0 when the response carries its own.
  static int _dateOff(ResponseHead head) =>
      head.dateOffset < 0 ? 0 : head.dateOffset;

  /// The head written into the buffer of [ResponseHead.bound] bytes that
  /// the native side takes over, and its length.
  static (Pointer<Uint8>, int) _nativeHead(ResponseHead head) {
    final buffer = native.alloc(head.bound);
    try {
      return (buffer, head.writeTo(buffer.asTypedList(head.bound)));
    } catch (_) {
      native.free(buffer, head.bound);
      rethrow;
    }
  }

  static Pointer<Uint8> _nativeCopy(Uint8List bytes) {
    final buffer = native.alloc(bytes.length);
    buffer.asTypedList(bytes.length).setAll(0, bytes);
    return buffer;
  }

  /// Takes the connection over as a raw byte channel.
  ///
  /// Nothing has been written to the peer, so the handler writes the whole
  /// response, or whatever protocol it speaks instead. An inline request
  /// body the handler did not read comes first on the stream, as the
  /// dart:io adapter does it. Closing the sink closes the connection once
  /// what was written is flushed.
  ///
  /// A streamed request body, chunked or over the inline limit, must be
  /// read to its end first. The native reader is past the head by the
  /// time the handler runs, and what it decoded cannot go back on the
  /// wire.
  @override
  StreamChannel<Uint8List> hijack() {
    if (_bodyStreamed && !_bodyRead) {
      throw const HijackRefused(
        'The request body streams and was not read to its end. '
        'Read it before hijacking the connection',
      );
    }
    final view = _takeView(_Stage.raw);
    _expectEvents();
    native.hijack(view);
    _adapter._scheduleDrain();
    _adapter._tookOver(this);
    completeEnd(ExchangeEnd.hijacked);
    final unread = _body;
    final body = _bodyObject;
    final inbound = _inboundStream();
    final stream = unread != null && body != null && !body.isRead
        ? _prepend(unread, inbound)
        : inbound;
    final sink = _rawSink = _RawSink(this);
    return StreamChannel<Uint8List>(stream, sink);
  }

  static Stream<Uint8List> _prepend(
    Uint8List first,
    Stream<Uint8List> rest,
  ) async* {
    yield first;
    yield* rest;
  }

  /// Hands [data] to the native writer. Nothing happens on a connection
  /// that is already gone, as with a destroyed socket.
  void _writeRaw(Uint8List data) {
    if (_stage != _Stage.raw || data.isEmpty) return;
    final view = _view!;
    final buffer = _nativeCopy(data);
    _adapter._scheduleDrain();
    if (!native.writeChunk(view, buffer, data.length)) {
      native.free(buffer, data.length);
      _failRaw(const io.SocketException('relic_native: out of memory'));
    }
  }

  /// Closes the raw channel. The native side writes what is queued, closes
  /// the connection and posts one last event. Reading stops now.
  void _closeRaw() {
    if (_stage != _Stage.raw) return;
    _stage = _Stage.rawClosing;
    native.finishStream(_view!, true);
    _adapter._scheduleDrain();
    final inbound = _inbound;
    if (inbound != null && !inbound.isClosed) unawaited(inbound.close());
  }

  /// Drops a raw connection. The stream ends, with [error] when there is
  /// one, and the native side frees the connection.
  void _failRaw([Object? error]) {
    final stage = _stage;
    if (stage != _Stage.raw && stage != _Stage.rawClosing) return;
    final view = _view!;
    _release();
    if (stage == _Stage.raw) {
      native.abort(view);
      _adapter._scheduleDrain();
    }
    _endRaw(error);
  }

  /// The native side is done with a raw connection. A stream still open
  /// ends with an error. Only a writer that could not start ends the
  /// connection that way, since the sink's close ends the stream first.
  void _rawGone() {
    _release();
    _endRaw(
      const io.SocketException(
        'The connection ended before the sink was closed',
      ),
    );
  }

  /// Ends the inbound stream and the sink, and lets the adapter forget the
  /// connection. A stream still open gets [error] first, when there is one.
  void _endRaw(Object? error) {
    final inbound = _inbound;
    if (inbound != null && !inbound.isClosed) {
      if (error != null) inbound.addError(error);
      unawaited(inbound.close());
    }
    _rawSink?._end();
    _adapter._finished(this);
  }

  /// Writes the 101 and leaves the connection with its task, which frames
  /// it from then on, compressing on the [deflate] terms when there are any.
  @override
  RelicWebSocket upgradeWebSocket(
    String acceptKey, {
    WebSocketDeflate? deflate,
  }) {
    final head = webSocketHandshakeResponse(acceptKey, deflate: deflate);
    final view = _takeView(_Stage.webSocket);
    _expectEvents();
    native.wsUpgrade(
      view,
      _nativeCopy(head),
      head.length,
      _adapter._maxWebSocketMessage,
      deflate == null
          ? 0
          : 1 |
                (deflate.serverNoContextTakeover ? 2 : 0) |
                (deflate.clientNoContextTakeover ? 4 : 0),
      deflate?.serverMaxWindowBits ?? 0,
      deflate?.clientMaxWindowBits ?? 0,
      deflate?.level ?? 0,
      deflate?.threshold ?? 0,
    );
    _adapter._scheduleDrain();
    _adapter._tookOver(this);
    completeEnd(ExchangeEnd.upgraded);
    return _webSocket = NativeWebSocket._(this);
  }

  /// Pongs the native side has counted, or null once the connection is
  /// gone.
  int? get _wsPongs => _stage == _Stage.webSocket ? _view!.ref.wsPongs : null;

  /// Queues a frame for the peer. Nothing happens on a connection that is
  /// gone.
  void _wsSend(WebSocketOpcode opcode, Uint8List payload) {
    if (_stage != _Stage.webSocket) return;
    final view = _view!;
    _adapter._scheduleDrain();
    if (!native.wsSend(view, payload, opcode.code)) {
      // Out of memory.
      abort();
    }
  }

  /// Hands the socket the messages the native side queued.
  void _pullWs() {
    final socket = _webSocket;
    if (_stage != _Stage.webSocket || socket == null) return;
    final view = _view!;
    final data = _adapter._chunkData;
    final length = _adapter._chunkLength;
    final kind = _adapter._chunkStatus;
    try {
      while (true) {
        final got = native.wsRead(view, data, length, kind);
        if (got == 0) return;
        final pointer = data.value;
        // The handler below may read another message into `length`.
        final size = length.value;
        if (got == 2) {
          // Nothing is queued behind the messages left in place.
          return socket._onBatch(pointer.asTypedList(size));
        }
        final bytes = pointer == nullptr ? _noBytes : pointer.asTypedList(size);
        final message = _WsKind.of(kind.value);
        try {
          if (message == null) {
            socket._fail(
              StateError('relic_native: unknown message kind ${kind.value}'),
            );
            abort();
            return;
          }
          socket._onMessage(message, bytes);
        } finally {
          if (pointer != nullptr) native.free(pointer, size);
        }
      }
    } finally {
      // Credit went back to the reader, which the next tick acts on.
      _adapter._scheduleDrain();
    }
  }

  /// The native side is done with a WebSocket connection.
  void _wsGone() {
    _release();
    _webSocket?._gone();
    _adapter._finished(this);
  }

  @override
  void abort() {
    switch (_stage) {
      case _Stage.pending:
        final view = _takeView(_Stage.ended);
        native.abort(view);
        _adapter._scheduleDrain();
        _finish(ExchangeEnd.aborted);
      case _Stage.streaming:
        // The head went out. The body cannot be finished, so the last
        // chunk says so and the connection drops.
        if (_outbound != null) _failStream(_view!);
      case _Stage.raw || _Stage.rawClosing:
        _failRaw();
      case _Stage.webSocket:
        final view = _view!;
        _release();
        native.abort(view);
        _adapter._scheduleDrain();
        _webSocket?._gone();
        _adapter._finished(this);
      case _Stage.ended:
        break;
    }
  }

  bool get _expectsEvents => _bits & _expectsEventsBit != 0;

  /// Lists the exchange for the events the native side posts about it.
  ///
  /// It posts them for a streamed request body, a watched peer, a
  /// streamed response, a hijacked connection and a WebSocket, so an
  /// exchange is listed before any of those starts. One answered from
  /// memory is never listed.
  void _expectEvents() {
    if (_expectsEvents) return;
    _bits |= _expectsEventsBit;
    _adapter._byAddress[_address] = this;
  }

  /// Takes the native view and moves the exchange from [_Stage.pending]
  /// to [next].
  ///
  /// The native side frees the exchange after respond or abort, so a
  /// second take would touch a dead frame and throws instead.
  Pointer<native.ExchangeView> _takeView(_Stage next) {
    final view = _view;
    if (view == null || _stage != _Stage.pending) {
      throw StateError('The exchange was already answered');
    }
    _stage = next;
    if (next == _Stage.ended) _view = null;
    return view;
  }

  /// The native side has freed the exchange, or will on the next tick.
  void _release() {
    _stage = _Stage.ended;
    _view = null;
  }

  /// A future that completes when the peer hangs up before the response.
  ///
  /// The first read asks the native side to watch the connection, so only
  /// handlers that want to know pay for it.
  @override
  Future<void> get cancelled {
    final cancelled = _cancelled;
    if (cancelled != null) return cancelled.future;
    final created = _cancelled = Completer<void>();
    if (_stage == _Stage.pending) {
      _expectEvents();
      native.watch(_view!);
      _adapter._scheduleDrain();
    }
    return created.future;
  }

  /// Handles an event about this exchange from the native side while it is
  /// in flight. A frame about to die posts the [last] one of a raw
  /// connection, so that one does not read the view.
  void _onEvent({required bool last}) {
    if (last) {
      switch (_stage) {
        case _Stage.raw || _Stage.rawClosing:
          _rawGone();
        case _Stage.webSocket:
          _wsGone();
        case _Stage.pending || _Stage.streaming || _Stage.ended:
          break;
      }
      return;
    }
    switch (_stage) {
      case _Stage.webSocket:
        _pullWs();
        return;
      case _Stage.rawClosing || _Stage.ended:
        // After the sink closed, what the peer still sends or its EOF is
        // of no interest, and the view is read only up to the last event.
        return;
      case _Stage.pending || _Stage.streaming || _Stage.raw:
        break;
    }
    final view = _view!;
    final ref = view.ref;
    final writeFailed = ref.writeFailed != 0;
    if (_stage == _Stage.raw && writeFailed) {
      _failRaw(const io.SocketException('The peer stopped reading'));
      return;
    }
    // A failed write is the peer gone while the response streams, which
    // is the only way the task sees it then, as with dart:io.
    if (ref.peerGone != 0 || writeFailed) {
      final cancelled = _cancelled;
      if (cancelled != null && !cancelled.isCompleted) cancelled.complete();
    }
    if (_inbound != null) _pullInbound();
    final outbound = _outbound;
    if (outbound != null) {
      if (writeFailed) {
        _failStream(view);
      } else if (outbound.isPaused &&
          _outSent - ref.chunksWritten < _outWindow) {
        outbound.resume();
      }
    }
  }

  void _finish(ExchangeEnd end) {
    completeEnd(end);
    _release();
    final inbound = _inbound;
    if (inbound != null && !inbound.isClosed) unawaited(inbound.close());
    _adapter._finished(this);
  }
}

/// The sink of a hijacked connection. Bytes go to the native writer as
/// they are added, and closing it closes the connection after the flush.
///
/// A write after the connection is gone is dropped, as on a destroyed
/// socket. A write after the handler closed the sink is an error.
final class _RawSink implements StreamSink<Uint8List> {
  final NativeExchange _exchange;
  final _done = Completer<void>();
  var _closed = false;
  var _ended = false;

  _RawSink(this._exchange);

  @override
  void add(Uint8List data) {
    if (_closed) throw StateError('The channel sink is closed');
    if (_ended) return;
    _exchange._writeRaw(data);
  }

  @override
  void addError(Object error, [StackTrace? stackTrace]) {
    if (_closed) throw StateError('The channel sink is closed');
    if (_ended) return;
    _exchange._failRaw(error);
  }

  @override
  Future<void> addStream(Stream<Uint8List> stream) => stream.forEach(add);

  @override
  Future<void> close() {
    if (!_closed) {
      _closed = true;
      _exchange._closeRaw();
    }
    return _done.future;
  }

  void _end() {
    _ended = true;
    if (!_done.isCompleted) _done.complete();
  }

  @override
  Future<void> get done => _done.future;
}
