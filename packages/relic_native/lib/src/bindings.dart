@DefaultAsset('package:relic_native/relic_native.dart')
library;

import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Mirrors `Options` in src/abi.zig.
final class Options extends Struct {
  @Uint32()
  external int reactorCapacity;
  @Uint32()
  external int backlog;
  @Uint32()
  external int maxConnections;
  @Uint64()
  external int maxInlineBody;
  @Uint32()
  external int idleTimeoutMs;
  @Uint32()
  external int headerTimeoutMs;
  @Uint32()
  external int bodyTimeoutMs;
  @Uint32()
  external int writeTimeoutMs;
  @Bool()
  external bool v6Only;
}

/// Mirrors `TlsPem` in src/abi.zig.
final class TlsPem extends Struct {
  external Pointer<Uint8> certificateChain;
  @Size()
  external int certificateChainLen;
  external Pointer<Uint8> privateKey;
  @Size()
  external int privateKeyLen;
  external Pointer<Uint8> password;
  @Size()
  external int passwordLen;
  external Pointer<Uint8> clientAuthorities;
  @Size()
  external int clientAuthoritiesLen;
}

/// Mirrors `HeaderSlot` in src/abi.zig.
final class HeaderSlot extends Struct {
  @Uint32()
  external int nameOff;
  @Int32()
  external int nameId;
  @Uint32()
  external int valueOff;
  @Uint32()
  external int valueLen;
}

/// Mirrors `ExchangeView` in src/abi.zig.
///
/// Field order and types must match. The remote address is the one
/// exception, 16 bytes there and two words here. abi.zig asserts that the
/// bytes start on a multiple of 8, as the words do. The layout test checks
/// the sizes.
final class ExchangeView extends Struct {
  /// The exchange's small values in one word, laid out as `ExchangeBits`
  /// in src/abi.zig.
  @Uint64()
  external int bits;

  /// The first eight bytes of the remote address, which is 4 or 16 bytes
  /// in network order, as the word that holds them.
  @Uint64()
  external int remoteAddrLow;

  /// The last eight bytes of the remote address.
  @Uint64()
  external int remoteAddrHigh;
  external Pointer<Uint8> head;
  @Uint32()
  external int headLen;
  @Uint32()
  external int targetOff;
  @Uint32()
  external int targetLen;
  @Uint32()
  external int headerCount;
  external Pointer<HeaderSlot> headers;
  external Pointer<Uint8> body;
  @Uint64()
  external int bodyLen;

  /// Nonzero when the peer went away while the exchange was parked.
  @Uint8()
  external int peerGone;

  /// Nonzero when a write of the streamed response failed.
  @Uint8()
  external int writeFailed;
  @Uint32()
  external int chunksWritten;

  /// The connection's write buffer, while it is empty, for a response that
  /// fits in [scratchCap] bytes.
  external Pointer<Uint8> scratch;
  @Uint32()
  external int scratchCap;

  /// The pong frames the native side has received.
  @Uint32()
  external int wsPongs;

  /// Where in the response head the native side stamps the Date value at
  /// send time, 0 when the response carries its own.
  @Uint32()
  external int dateOff;
}

/// Mirrors `Stats` in src/abi.zig.
final class Stats extends Struct {
  @Uint32()
  external int active;
  @Uint32()
  external int idle;
  @Uint32()
  external int firstAttached;
}

@Native<IntPtr Function(Pointer<Void>)>(symbol: 'relic_init_dart_api')
external int initDartApi(Pointer<Void> data);

/// The connection core the library is built with: 0 for the fiber core,
/// 1 for the state machine core.
@Native<Uint8 Function()>(symbol: 'relic_native_core', isLeaf: true)
external int nativeCore();

/// The event loop backend the library is built for, by zio's name for it,
/// such as `epoll`, `io_uring`, `kqueue` or `iocp`.
@Native<Pointer<Utf8> Function()>(symbol: 'relic_native_backend', isLeaf: true)
external Pointer<Utf8> nativeBackend();

/// The server for [group], bound now or by another isolate before. Null
/// with the reason in [failure], a `BindFailure`, when binding fails.
/// [pem] is null for plain HTTP.
@Native<
  Pointer<Void> Function(
    Pointer<Char>,
    Pointer<Char>,
    Uint16,
    Pointer<Options>,
    Pointer<TlsPem>,
    Pointer<Uint8>,
  )
>(symbol: 'relic_server_bind')
external Pointer<Void> serverBind(
  Pointer<Char> group,
  Pointer<Char> ip,
  int port,
  Pointer<Options> options,
  Pointer<TlsPem> pem,
  Pointer<Uint8> failure,
);

@Native<Uint16 Function(Pointer<Void>)>(symbol: 'relic_server_port')
external int serverPort(Pointer<Void> server);

@Native<Bool Function(Pointer<Void>)>(symbol: 'relic_server_secure')
external bool serverSecure(Pointer<Void> server);

/// The reactor for this isolate, on the calling thread. [port] receives
/// the wake messages. Null when every slot is taken.
@Native<Pointer<Void> Function(Pointer<Void>, Int64)>(
  symbol: 'relic_reactor_create',
)
external Pointer<Void> reactorCreate(Pointer<Void> server, int port);

/// Takes the reactor out of service. It accepts no new connections,
/// closes the idle ones, and closes the rest after their current
/// response. The listener closes with the last accepting reactor of the
/// server.
@Native<Void Function(Pointer<Void>)>(symbol: 'relic_reactor_stop')
external void reactorStop(Pointer<Void> reactor);

/// Counts the reactor's connections whose response is not yet written.
///
/// A connection Dart took over counts until it ends.
@Native<Uint32 Function(Pointer<Void>)>(symbol: 'relic_reactor_active')
external int reactorActive(Pointer<Void> reactor);

/// Cancels the reactor's connections and frees it. The last one of a
/// server stops the server too. Blocks while the connections unwind.
@Native<Void Function(Pointer<Void>)>(symbol: 'relic_reactor_destroy')
external void reactorDestroy(Pointer<Void> reactor);

@Native<Uint32 Function(Pointer<Void>)>(
  symbol: 'relic_reactor_slot',
  isLeaf: true,
)
external int reactorSlot(Pointer<Void> reactor);

/// The result of one [reactorTick].
///
/// The bits follow `TickResult` in src/abi.zig: the count in the
/// low 31 bits, the pending flag in the top bit.
extension type const TickResult(int _bits) {
  /// The number of exchanges the tick wrote to its output.
  int get count => _bits & 0x7fffffff;

  /// Whether the tick left work that the next tick should take at once.
  bool get pending => _bits & 0x80000000 != 0;
}

/// Runs one pass of the reactor on the calling thread. Its tasks run, its
/// loop polls for at most [waitUs] microseconds, and up to [max] exchanges ready for a
/// handler land in [out].
@Native<
  Uint32 Function(Pointer<Void>, Uint32, Pointer<Pointer<ExchangeView>>, Uint32)
>(symbol: 'relic_reactor_tick')
external int reactorTick(
  Pointer<Void> reactor,
  int waitUs,
  Pointer<Pointer<ExchangeView>> out,
  int max,
);

/// [reactorTick] with no wait, as a leaf call.
///
/// A tick that waits in the kernel must not be one, since a leaf call
/// holds off the safepoints of the isolate group for as long as it runs.
@Native<
  Uint32 Function(Pointer<Void>, Uint32, Pointer<Pointer<ExchangeView>>, Uint32)
>(symbol: 'relic_reactor_tick', isLeaf: true)
external int reactorTickNow(
  Pointer<Void> reactor,
  int waitUs,
  Pointer<Pointer<ExchangeView>> out,
  int max,
);

/// [reactorTick] on a native thread of its own, which has exited when this
/// returns.
@Native<
  Uint32 Function(Pointer<Void>, Uint32, Pointer<Pointer<ExchangeView>>, Uint32)
>(symbol: 'relic_reactor_tick_on_new_thread')
external int reactorTickOnNewThread(
  Pointer<Void> reactor,
  int waitUs,
  Pointer<Pointer<ExchangeView>> out,
  int max,
);

/// Up to [max] addresses, in [out], of exchanges with an event since the
/// last call. The low bit marks the last event of a raw connection, whose
/// view must not be read.
@Native<Uint32 Function(Pointer<Void>, Pointer<Size>, Uint32)>(
  symbol: 'relic_reactor_events',
  isLeaf: true,
)
external int reactorEvents(Pointer<Void> reactor, Pointer<Size> out, int max);

/// The reactor's monotonic clock in microseconds.
///
/// The state machine core answers with the time its loop last read, at
/// the end of the last tick's wait, so the call reads no clock.
@Native<Int64 Function(Pointer<Void>)>(
  symbol: 'relic_reactor_clock_us',
  isLeaf: true,
)
external int reactorClock(Pointer<Void> reactor);

/// The microseconds the last [reactorTick] took, from its start to the
/// end of its last wait.
///
/// The fiber core measures only a tick that was given a wait.
@Native<Uint32 Function(Pointer<Void>)>(
  symbol: 'relic_reactor_tick_us',
  isLeaf: true,
)
external int reactorTickTook(Pointer<Void> reactor);

/// Arms one wake message for when the loop has events or a timer is due.
@Native<Void Function(Pointer<Void>)>(symbol: 'relic_reactor_wait')
external void reactorWait(Pointer<Void> reactor);

@Native<
  Void Function(
    Pointer<ExchangeView>,
    Pointer<Uint8>,
    Uint32,
    Uint32,
    Pointer<Uint8>,
    Uint64,
    Bool,
  )
>(symbol: 'relic_respond', isLeaf: true)
external void respond(
  Pointer<ExchangeView> view,
  Pointer<Uint8> head,
  int headCapacity,
  int headLen,
  Pointer<Uint8> body,
  int bodyLen,
  bool closeAfter,
);

@Native<Void Function(Pointer<ExchangeView>, Uint32, Bool)>(
  symbol: 'relic_respond_inline',
  isLeaf: true,
)
external void respondInline(
  Pointer<ExchangeView> view,
  int length,
  bool closeAfter,
);

@Native<
  Void Function(
    Pointer<ExchangeView>,
    Pointer<Uint8>,
    Uint32,
    Uint32,
    Bool,
    Bool,
  )
>(symbol: 'relic_respond_stream', isLeaf: true)
external void respondStream(
  Pointer<ExchangeView> view,
  Pointer<Uint8> head,
  int headCapacity,
  int headLen,
  bool closeAfter,
  bool chunked,
);

@Native<Bool Function(Pointer<ExchangeView>, Pointer<Uint8>, Size)>(
  symbol: 'relic_write_chunk',
  isLeaf: true,
)
external bool writeChunk(
  Pointer<ExchangeView> view,
  Pointer<Uint8> data,
  int length,
);

@Native<Void Function(Pointer<ExchangeView>, Bool)>(
  symbol: 'relic_finish_stream',
  isLeaf: true,
)
external void finishStream(Pointer<ExchangeView> view, bool ok);

@Native<
  Uint8 Function(
    Pointer<ExchangeView>,
    Pointer<Pointer<Uint8>>,
    Pointer<Size>,
    Pointer<Uint8>,
  )
>(symbol: 'relic_read_chunk', isLeaf: true)
external int readChunk(
  Pointer<ExchangeView> view,
  Pointer<Pointer<Uint8>> data,
  Pointer<Size> length,
  Pointer<Uint8> status,
);

@Native<Void Function(Pointer<ExchangeView>)>(
  symbol: 'relic_abort',
  isLeaf: true,
)
external void abort(Pointer<ExchangeView> view);

@Native<Void Function(Pointer<ExchangeView>)>(
  symbol: 'relic_watch',
  isLeaf: true,
)
external void watch(Pointer<ExchangeView> view);

/// Takes the connection as a raw byte channel. Bytes from the peer come
/// through [readChunk], bytes to the peer go through [writeChunk], and
/// [finishStream] closes the connection once they are written.
@Native<Void Function(Pointer<ExchangeView>)>(
  symbol: 'relic_hijack',
  isLeaf: true,
)
external void hijack(Pointer<ExchangeView> view);

/// Answers with the 101 [head] and makes the connection a WebSocket. A
/// message over [maxMessage] bytes closes it with 1009.
///
/// [deflate] carries the permessage-deflate terms as bits: 1 for on, 2 for
/// server_no_context_takeover, 4 for client_no_context_takeover. The
/// window bits, level and threshold follow, and go unread when it is 0.
@Native<
  Void Function(
    Pointer<ExchangeView>,
    Pointer<Uint8>,
    Uint32,
    Uint32,
    Uint8,
    Uint8,
    Uint8,
    Uint8,
    Uint32,
  )
>(symbol: 'relic_ws_upgrade', isLeaf: true)
external void wsUpgrade(
  Pointer<ExchangeView> view,
  Pointer<Uint8> head,
  int headLen,
  int maxMessage,
  int deflate,
  int serverWindowBits,
  int clientWindowBits,
  int level,
  int threshold,
);

/// Queues a frame for the peer, with a copy of [payload] as its payload.
///
/// Returns false when the native side has no memory for the frame.
///
/// The compiler adds the variant of [_wsSend] that takes the address of
/// a typed data to this library. A caller in another library finds none
/// when this library was compiled before it, as `dart test` does for a
/// test that imports only this file.
@pragma('vm:prefer-inline')
bool wsSend(Pointer<ExchangeView> view, Uint8List payload, int opcode) =>
    _wsSend(view, payload.address, payload.length, opcode);

@Native<Bool Function(Pointer<ExchangeView>, Pointer<Uint8>, Size, Uint8)>(
  symbol: 'relic_ws_send',
  isLeaf: true,
)
external bool _wsSend(
  Pointer<ExchangeView> view,
  Pointer<Uint8> data,
  int length,
  int opcode,
);

/// Takes what the peer sent.
///
/// Returns 1 for the next message, with its bytes at [data], freed with
/// [free], and its kind at [kind]. Returns 2 for the messages a read left
/// in place, which come after every other message: [data] and [length]
/// are their records back to back, valid until the next tick and never
/// freed. Returns 0 when nothing is queued.
@Native<
  Uint8 Function(
    Pointer<ExchangeView>,
    Pointer<Pointer<Uint8>>,
    Pointer<Size>,
    Pointer<Uint8>,
  )
>(symbol: 'relic_ws_read', isLeaf: true)
external int wsRead(
  Pointer<ExchangeView> view,
  Pointer<Pointer<Uint8>> data,
  Pointer<Size> length,
  Pointer<Uint8> kind,
);

@Native<Pointer<Uint8> Function(Size)>(symbol: 'relic_alloc', isLeaf: true)
external Pointer<Uint8> alloc(int length);

@Native<Void Function(Pointer<Uint8>, Size)>(symbol: 'relic_free', isLeaf: true)
external void free(Pointer<Uint8> pointer, int length);

@Native<Void Function(Pointer<Void>, Pointer<Stats>)>(
  symbol: 'relic_server_stats',
)
external void serverStats(Pointer<Void> server, Pointer<Stats> out);
