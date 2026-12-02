import 'dart:async';
import 'dart:typed_data';

import 'package:relic_io/src/adapter/ready_chunks.dart';
import 'package:test/test.dart';

void main() {
  test(
    'Given an open body with chunks ready in the same turn, '
    'when the turn ends, '
    'then the chunks arrive as one chunk with their bytes in order.',
    () async {
      final source = StreamController<Uint8List>();
      addTearDown(source.close);
      final received = <List<int>>[];
      joinReadyChunks(source.stream).listen(received.add);

      source
        ..add(Uint8List.fromList([1, 2]))
        ..add(Uint8List.fromList([3]))
        ..add(Uint8List.fromList([4, 5]));
      await pumpEventQueue();

      expect(received, [
        [1, 2, 3, 4, 5],
      ]);
    },
  );

  test('Given an open body, '
      'when its chunks come in different turns, '
      'then each chunk arrives on its own in the turn after it.', () async {
    final source = StreamController<Uint8List>();
    addTearDown(source.close);
    final received = <List<int>>[];
    joinReadyChunks(source.stream).listen(received.add);

    source.add(Uint8List.fromList([1]));
    await pumpEventQueue();
    expect(received, [
      [1],
    ]);
    source.add(Uint8List.fromList([2]));
    await pumpEventQueue();

    expect(received, [
      [1],
      [2],
    ]);
  });

  test(
    'Given chunks ready in the same turn that pass the limit, '
    'when they are joined, '
    'then the chunks up to the limit arrive as one and the rest after it.',
    () async {
      final source = StreamController<Uint8List>();
      addTearDown(source.close);
      final received = <List<int>>[];
      joinReadyChunks(source.stream, limit: 4).listen(received.add);

      source
        ..add(Uint8List.fromList([1, 2]))
        ..add(Uint8List.fromList([3, 4]))
        ..add(Uint8List.fromList([5]));
      await pumpEventQueue();

      expect(received, [
        [1, 2, 3, 4],
        [5],
      ]);
    },
  );

  test(
    'Given a held chunk, '
    'when a chunk of the limit comes in the same turn, '
    'then the held chunk arrives first and the large chunk as it is.',
    () async {
      final source = StreamController<Uint8List>();
      addTearDown(source.close);
      final received = <Uint8List>[];
      joinReadyChunks(source.stream, limit: 4).listen(received.add);
      final large = Uint8List.fromList([2, 3, 4, 5]);

      source
        ..add(Uint8List.fromList([1]))
        ..add(large);
      await pumpEventQueue();

      expect(received, hasLength(2));
      expect(received.first, [1]);
      expect(received.last, same(large));
    },
  );

  test('Given chunks ready at once, '
      'when the body ends in the same turn, '
      'then the chunks arrive as one chunk before the end.', () async {
    final chunks = await joinReadyChunks(
      Stream.fromIterable([
        Uint8List.fromList([1]),
        Uint8List.fromList([2]),
      ]),
    ).toList();

    expect(chunks, [
      [1, 2],
    ]);
  });

  test('Given held chunks, '
      'when the body fails in the same turn, '
      'then the held chunks arrive as one chunk before the error.', () async {
    final source = StreamController<Uint8List>();
    addTearDown(source.close);
    final events = <Object>[];
    joinReadyChunks(
      source.stream,
    ).listen(events.add, onError: (Object error) => events.add(error));

    source
      ..add(Uint8List.fromList([1]))
      ..add(Uint8List.fromList([2]))
      ..addError(StateError('failed'));
    await pumpEventQueue();

    expect(events, [
      [1, 2],
      isA<StateError>(),
    ]);
  });

  test('Given a joined body, '
      'when its listener pauses and resumes, '
      'then the body pauses and resumes with it.', () async {
    final source = StreamController<Uint8List>();
    addTearDown(source.close);
    final subscription = joinReadyChunks(source.stream).listen(null);
    addTearDown(subscription.cancel);

    subscription.pause();
    expect(source.isPaused, isTrue);
    subscription.resume();

    expect(source.isPaused, isFalse);
  });

  test('Given a joined body with a held chunk, '
      'when its listener cancels, '
      'then the body is cancelled.', () async {
    final cancelled = Completer<void>();
    final source = StreamController<Uint8List>(onCancel: cancelled.complete);
    final subscription = joinReadyChunks(source.stream).listen(null);
    source.add(Uint8List.fromList([1]));

    await subscription.cancel();

    expect(cancelled.isCompleted, isTrue);
  });
}
