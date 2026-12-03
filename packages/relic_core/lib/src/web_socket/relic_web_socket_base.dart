import 'dart:async';
import 'dart:convert';
import 'dart:typed_data';

import 'package:meta/meta.dart';
import 'package:web_socket/web_socket.dart';

import '../adapter/relic_web_socket.dart';
import 'web_socket_frame.dart';

/// What every [RelicWebSocket] over a framing transport shares: the events
/// the handler reads, the send and close guards, the going-away close and
/// the ping timer.
///
/// A transport provides [sendFrame] and reports what it received through
/// [addEvent], [pongReceived], [closeEvents] and [completeDone].
abstract base class RelicWebSocketBase implements RelicWebSocket {
  final StreamController<WebSocketEvent> _events;

  /// What waits for [_deliverBatch], in order: events, [_BatchedError]s and
  /// an [_EndOfEvents]. Null on a socket that does not batch its events.
  final List<Object>? _batch;
  var _eventsEnded = false;
  final _done = Completer<void>();
  Timer? _pingTimer;
  Duration? _pingInterval;
  var _closeSent = false;
  var _pongPending = false;

  /// Creates a socket whose handler gets each event in a microtask of its
  /// own, or a batch of them in one with [batchEvents].
  ///
  /// With [batchEvents], everything the transport reports before the next
  /// microtask reaches the handler back to back in that microtask. A
  /// microtask the handler schedules for one of those events then runs
  /// after the last of them. A transport that reports the messages of one
  /// read in one go saves the handler a microtask a message this way.
  ///
  /// Either way the handler runs after the transport's report returned,
  /// events keep their order, and the handler gets everything the
  /// transport reported before it closed the socket.
  RelicWebSocketBase({bool batchEvents = false})
    : _events = StreamController(sync: batchEvents),
      _batch = batchEvents ? [] : null;

  @override
  Future<void> get done => _done.future;

  @override
  Stream<WebSocketEvent> get events => _events.stream;

  @override
  bool get isClosed => _eventsEnded;

  @override
  String get protocol => '';

  @override
  Duration? get pingInterval => _pingInterval;

  @override
  set pingInterval(Duration? value) {
    _pingInterval = value;
    _pingTimer?.cancel();
    _pingTimer = null;
    _pongPending = false;
    if (value == null || _closeSent) return;
    _pingTimer = Timer.periodic(value, (_) {
      if (!pingAnswered()) {
        goAway(1001, '');
        onPeerUnresponsive();
        return;
      }
      _pongPending = true;
      onPing();
      sendFrame(WebSocketOpcode.ping, Uint8List(0));
    });
  }

  @override
  void sendBytes(Uint8List b) {
    if (!trySendBytes(b)) throw WebSocketConnectionClosed();
  }

  @override
  void sendText(String s) {
    if (!trySendText(s)) throw WebSocketConnectionClosed();
  }

  @override
  bool trySendBytes(Uint8List b) {
    if (isClosed) return false;
    sendFrame(WebSocketOpcode.binary, b);
    return true;
  }

  @override
  bool trySendText(String s) {
    if (isClosed) return false;
    sendFrame(WebSocketOpcode.text, utf8.encode(s));
    return true;
  }

  @override
  Future<void> close([int? code, String? reason]) async {
    if (!await tryClose(code, reason)) throw WebSocketConnectionClosed();
  }

  @override
  Future<bool> tryClose([int? code, String? reason]) async {
    if (isClosed) return false;
    checkCloseCode(code);
    checkCloseReason(reason);
    closeEvents();
    sendClose(code, reason ?? '');
    return true;
  }

  /// Sends one frame to the peer.
  ///
  /// Does nothing on a transport that is gone.
  @protected
  void sendFrame(WebSocketOpcode opcode, Uint8List payload);

  /// Called once a close frame of this side's went out.
  @protected
  void onCloseSent() {}

  /// Called when a ping goes out.
  @protected
  void onPing() {}

  /// Whether the peer answered the last ping, asked when the next is due.
  ///
  /// The default is what [pongReceived] saw. A transport that counts pongs
  /// elsewhere overrides it.
  @protected
  bool pingAnswered() => !_pongPending;

  /// Called after the socket closed with 1001 on a peer that let a ping
  /// go unanswered, which will not answer the close frame either.
  @protected
  void onPeerUnresponsive() {}

  /// Whether a close frame of this side's is on its way or went out.
  @protected
  bool get closeSent => _closeSent;

  /// Records a close the transport sent on this side's behalf, such as
  /// the echo of the peer's close frame.
  @protected
  void markCloseSent() {
    _closeSent = true;
    _pingTimer?.cancel();
    _pingTimer = null;
  }

  /// Records that the peer answered a ping.
  @protected
  void pongReceived() => _pongPending = false;

  /// Closes from this side with [code], and the handler sees that close.
  @protected
  void goAway(int code, String reason) {
    closeEvents(CloseReceived(code, reason));
    sendClose(code, reason);
  }

  /// Sends a close frame once.
  ///
  /// Later calls do nothing.
  @protected
  void sendClose(int? code, String reason) {
    if (_closeSent) return;
    markCloseSent();
    sendFrame(WebSocketOpcode.close, encodeClosePayload(code, reason));
    onCloseSent();
  }

  /// Hands the handler an event, unless its events ended.
  @protected
  void addEvent(WebSocketEvent event) {
    if (_eventsEnded) return;
    final batch = _batch;
    if (batch == null) {
      _events.add(event);
    } else {
      _addToBatch(batch, event);
    }
  }

  /// Hands the handler an error, unless its events ended.
  @protected
  void addError(Object error, [StackTrace? stackTrace]) {
    if (_eventsEnded) return;
    final batch = _batch;
    if (batch == null) {
      _events.addError(error, stackTrace);
    } else {
      _addToBatch(batch, _BatchedError(error, stackTrace));
    }
  }

  /// Ends the handler's events, after [close] when it should hear how the
  /// connection closed.
  ///
  /// Does nothing on events that already ended.
  @protected
  void closeEvents([CloseReceived? close]) {
    if (_eventsEnded) return;
    if (close != null) addEvent(close);
    _eventsEnded = true;
    final batch = _batch;
    if (batch == null) {
      unawaited(_events.close());
    } else {
      _addToBatch(batch, const _EndOfEvents());
    }
  }

  /// Puts [entry] behind what waits in [batch], and schedules the delivery
  /// when it is the first to wait.
  void _addToBatch(List<Object> batch, Object entry) {
    if (batch.isEmpty) scheduleMicrotask(_deliverBatch);
    batch.add(entry);
  }

  void _deliverBatch() {
    final batch = _batch!;
    // A handler that closes the socket adds the end of its events to the
    // batch, which this loop then reaches.
    for (var i = 0; i < batch.length; i++) {
      switch (batch[i]) {
        case final WebSocketEvent event:
          _events.add(event);
        case _BatchedError(:final error, :final stackTrace):
          _events.addError(error, stackTrace);
        case _EndOfEvents():
          unawaited(_events.close());
      }
    }
    batch.clear();
  }

  /// Completes [done] and stops the ping timer, once the connection is over.
  @protected
  void completeDone() {
    _pingTimer?.cancel();
    _pingTimer = null;
    if (!_done.isCompleted) _done.complete();
  }
}

/// An error on its way to the handler in a batch.
final class _BatchedError {
  final Object error;
  final StackTrace? stackTrace;

  const _BatchedError(this.error, this.stackTrace);
}

/// Where the events end in a batch.
final class _EndOfEvents {
  const _EndOfEvents();
}
