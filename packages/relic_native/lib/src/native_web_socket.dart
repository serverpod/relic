part of 'native_adapter.dart';

/// The kind of a message taken with relic_ws_read.
///
/// Mirrors `WsKind` in src/ws.zig.
enum _WsKind {
  text,
  binary,

  /// The peer's close frame, already echoed. The payload is two bytes of
  /// code and the reason, or nothing when it carried no code.
  close,

  /// The peer broke the protocol and was sent a close frame. The payload
  /// is that frame's code and reason.
  failed,

  /// The connection ended without a close frame.
  dropped;

  /// The kind [code] names, or null for a code with no kind.
  static _WsKind? of(int code) => switch (code) {
    1 => text,
    2 => binary,
    3 => close,
    4 => failed,
    5 => dropped,
    _ => null,
  };
}

/// A [RelicWebSocket] framed by the native side.
///
/// The connection's task reads and unmasks the peer's frames, assembles
/// its messages, checks text and close frames, answers pings, and ends the
/// connection on a violation with the close code it calls for. Dart sends
/// and receives whole messages. What one tick of the native side brought
/// reaches the handler back to back, in one microtask.
///
/// Whoever closes first sends a close frame, the native side waits up to
/// two seconds for the other side's, and the connection ends. Pings go out
/// every [pingInterval] when one is set. A peer that has not answered one
/// before the next is due is gone, and the socket closes with 1001.
final class NativeWebSocket extends RelicWebSocketBase {
  final NativeExchange _exchange;

  /// The pongs counted when the last ping went out. The same count when
  /// the next is due means the peer never answered.
  int? _pongsAtPing;

  NativeWebSocket._(this._exchange) : super(batchEvents: true);

  @override
  void sendFrame(WebSocketOpcode opcode, Uint8List payload) =>
      _exchange._wsSend(opcode, payload);

  @override
  void onPing() => _pongsAtPing = _exchange._wsPongs;

  /// Whether the pong count moved since the last ping went out. The native
  /// side counts the pongs.
  @override
  bool pingAnswered() {
    final pongs = _exchange._wsPongs;
    return pongs == null || pongs != _pongsAtPing;
  }

  /// Delivers a message from the native side. [bytes] views memory freed
  /// when this returns, so anything kept is copied out of it.
  void _onMessage(_WsKind kind, Uint8List bytes) {
    switch (kind) {
      case _WsKind.text:
        addEvent(TextDataReceived(utf8.decode(bytes)));
      case _WsKind.binary:
        addEvent(BinaryDataReceived(Uint8List.fromList(bytes)));
      case _WsKind.close || _WsKind.failed:
        markCloseSent();
        final (:code, :reason) = decodeClosePayload(bytes);
        if (kind == _WsKind.failed) addError(WebSocketException(reason));
        closeEvents(CloseReceived(code, reason));
      case _WsKind.dropped:
        closeEvents(CloseReceived(1006, ''));
    }
  }

  /// Delivers the messages the native side left in place in [batch].
  ///
  /// Each is a record and then its payload. The record is the kind, the
  /// bytes from the record to the payload, and the payload's length as
  /// four little-endian bytes. [batch] views memory the native side
  /// reuses at its next tick, so every payload is copied out of it.
  void _onBatch(Uint8List batch) {
    var at = 0;
    while (at < batch.length) {
      final start = at + batch[at + 1];
      final end =
          start +
          (batch[at + 2] |
              batch[at + 3] << 8 |
              batch[at + 4] << 16 |
              batch[at + 5] << 24);
      if (_WsKind.of(batch[at]) == _WsKind.text) {
        addEvent(TextDataReceived(utf8.decoder.convert(batch, start, end)));
      } else {
        addEvent(BinaryDataReceived(batch.sublist(start, end)));
      }
      at = end;
    }
  }

  /// Fails the socket with [error]. The connection ends after.
  void _fail(Object error) => addError(error);

  /// Ends the socket, however the connection went.
  void _gone() {
    closeEvents(CloseReceived(1006, ''));
    completeDone();
  }
}
