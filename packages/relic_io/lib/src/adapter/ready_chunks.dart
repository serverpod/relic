import 'dart:async';
import 'dart:typed_data';

/// The most bytes [joinReadyChunks] holds back, the size of the buffer
/// dart:io keeps when it buffers output.
const readyChunksLimit = 8 * 1024;

/// Joins the chunks of [source] that are ready in the same event loop turn
/// into one chunk.
///
/// Unbuffered, dart:io hands each chunk to the socket on its own, so joined
/// chunks take fewer writes.
///
/// A chunk waits only for the end of the turn it arrives in, so a chunk that
/// comes alone goes out in the next turn. The joined chunk goes out at once
/// when it reaches [limit] bytes, and a chunk of [limit] bytes or more
/// passes through as it is, after the chunks before it. An error or the end
/// of [source] sends what is held first.
///
/// Pausing or cancelling the returned stream pauses or cancels [source].
Stream<Uint8List> joinReadyChunks(
  Stream<Uint8List> source, {
  int limit = readyChunksLimit,
}) {
  final held = <Uint8List>[];
  var heldLength = 0;
  Timer? endOfTurn;
  late final StreamController<Uint8List> joined;
  StreamSubscription<Uint8List>? subscription;

  void sendHeld() {
    endOfTurn?.cancel();
    endOfTurn = null;
    if (held.isEmpty) return;
    if (held.length == 1) {
      joined.add(held.single);
    } else {
      final chunk = Uint8List(heldLength);
      var offset = 0;
      for (final piece in held) {
        chunk.setAll(offset, piece);
        offset += piece.length;
      }
      joined.add(chunk);
    }
    held.clear();
    heldLength = 0;
  }

  void onData(Uint8List chunk) {
    if (chunk.length >= limit) {
      sendHeld();
      joined.add(chunk);
      return;
    }
    held.add(chunk);
    heldLength += chunk.length;
    if (heldLength >= limit) {
      sendHeld();
    } else {
      endOfTurn ??= Timer(Duration.zero, sendHeld);
    }
  }

  joined = StreamController<Uint8List>(
    onListen: () {
      subscription = source.listen(
        onData,
        onError: (Object error, StackTrace stackTrace) {
          sendHeld();
          joined.addError(error, stackTrace);
        },
        onDone: () {
          sendHeld();
          joined.close();
        },
      );
    },
    onPause: () => subscription?.pause(),
    onResume: () => subscription?.resume(),
    onCancel: () {
      endOfTurn?.cancel();
      endOfTurn = null;
      held.clear();
      heldLength = 0;
      return subscription?.cancel();
    },
  );
  return joined.stream;
}
