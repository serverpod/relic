import 'dart:async';
import 'dart:typed_data';

import 'package:relic_core/adapter.dart';
import 'package:test/test.dart';
import 'package:web_socket/web_socket.dart';

/// A socket whose transport is the test, which reports what an adapter
/// would. The frames the socket sends go nowhere.
final class _Socket extends RelicWebSocketBase {
  _Socket({super.batchEvents});

  @override
  void sendFrame(WebSocketOpcode opcode, Uint8List payload) {}

  void receive(WebSocketEvent event) => addEvent(event);

  void fail(Object error) => addError(error);

  void end([CloseReceived? close]) => closeEvents(close);
}

/// What a handler that listens to [socket] heard so far, in order: its
/// events, its errors, and 'done' once the events ended.
List<Object> _heard(_Socket socket) {
  final heard = <Object>[];
  socket.events.listen(
    heard.add,
    onError: heard.add,
    onDone: () => heard.add('done'),
  );
  return heard;
}

void main() {
  _eventTests('a socket', _Socket.new);
  _eventTests('a batching socket', () => _Socket(batchEvents: true));

  test(
    'Given a socket whose handler schedules a microtask as it gets the first of three messages, '
    'when the transport reports the three in one go, '
    'then the microtask runs before the second message.',
    () async {
      final socket = _Socket();
      final heard = <Object>[];
      socket.events.listen((event) {
        if (heard.isEmpty) scheduleMicrotask(() => heard.add('microtask'));
        heard.add(event);
      });

      socket
        ..receive(TextDataReceived('a'))
        ..receive(TextDataReceived('b'))
        ..receive(TextDataReceived('c'));
      await pumpEventQueue();

      expect(heard, [
        TextDataReceived('a'),
        'microtask',
        TextDataReceived('b'),
        TextDataReceived('c'),
      ]);
    },
  );

  test(
    'Given a batching socket whose handler schedules a microtask as it gets the first of three messages, '
    'when the transport reports the three in one go, '
    'then the microtask runs after the third message.',
    () async {
      final socket = _Socket(batchEvents: true);
      final heard = <Object>[];
      socket.events.listen((event) {
        if (heard.isEmpty) scheduleMicrotask(() => heard.add('microtask'));
        heard.add(event);
      });

      socket
        ..receive(TextDataReceived('a'))
        ..receive(TextDataReceived('b'))
        ..receive(TextDataReceived('c'));
      await pumpEventQueue();

      expect(heard, [
        TextDataReceived('a'),
        TextDataReceived('b'),
        TextDataReceived('c'),
        'microtask',
      ]);
    },
  );
}

/// The order in which a handler hears what a socket's transport reports,
/// for [subject], a socket that [create] makes.
void _eventTests(String subject, _Socket Function() create) {
  test('Given $subject whose handler listens, '
      'when the transport reports three messages in one go, '
      'then the handler gets them in order.', () async {
    final socket = create();
    final heard = _heard(socket);

    socket
      ..receive(TextDataReceived('a'))
      ..receive(TextDataReceived('b'))
      ..receive(TextDataReceived('c'));
    await pumpEventQueue();

    expect(heard, [
      TextDataReceived('a'),
      TextDataReceived('b'),
      TextDataReceived('c'),
    ]);
  });

  test('Given $subject whose handler listens, '
      'when the transport reports a message, '
      'then the handler runs after the report returned.', () async {
    final socket = create();
    final heard = _heard(socket);

    socket.receive(TextDataReceived('a'));
    final heardInside = [...heard];
    await pumpEventQueue();

    expect(heardInside, isEmpty);
    expect(heard, [TextDataReceived('a')]);
  });

  test('Given $subject whose handler listens, '
      'when the transport reports a message, an error and a message, '
      'then the handler gets the error between the two messages.', () async {
    final socket = create();
    final heard = _heard(socket);
    final error = StateError('broken');

    socket
      ..receive(TextDataReceived('a'))
      ..fail(error)
      ..receive(TextDataReceived('b'));
    await pumpEventQueue();

    expect(heard, [TextDataReceived('a'), error, TextDataReceived('b')]);
  });

  test('Given $subject whose handler listens, '
      'when the transport reports two messages and ends with the close of the peer, '
      'then the handler gets the messages, the close and the end.', () async {
    final socket = create();
    final heard = _heard(socket);

    socket
      ..receive(TextDataReceived('a'))
      ..receive(TextDataReceived('b'))
      ..end(CloseReceived(1000, 'bye'));
    await pumpEventQueue();

    expect(heard, [
      TextDataReceived('a'),
      TextDataReceived('b'),
      CloseReceived(1000, 'bye'),
      'done',
    ]);
  });

  test('Given $subject whose transport reported three messages in one go, '
      'when the handler closes the socket as it gets the first, '
      'then it gets the other two before its events end.', () async {
    final socket = create();
    final heard = <Object>[];
    socket.events.listen((event) {
      heard.add(event);
      if (heard.length == 1) unawaited(socket.close());
    }, onDone: () => heard.add('done'));

    socket
      ..receive(TextDataReceived('a'))
      ..receive(TextDataReceived('b'))
      ..receive(TextDataReceived('c'));
    await pumpEventQueue();

    expect(heard, [
      TextDataReceived('a'),
      TextDataReceived('b'),
      TextDataReceived('c'),
      'done',
    ]);
  });

  test('Given $subject whose transport reported three messages in one go, '
      'when the handler cancels its subscription as it gets the first, '
      'then it gets no other.', () async {
    final socket = create();
    final heard = <Object>[];
    late final StreamSubscription<WebSocketEvent> subscription;
    subscription = socket.events.listen((event) {
      heard.add(event);
      unawaited(subscription.cancel());
    });

    socket
      ..receive(TextDataReceived('a'))
      ..receive(TextDataReceived('b'))
      ..receive(TextDataReceived('c'));
    await pumpEventQueue();

    expect(heard, [TextDataReceived('a')]);
  });

  test('Given $subject whose handler closed it, '
      'when the transport reports a message, '
      'then the handler never gets it.', () async {
    final socket = create();
    final heard = _heard(socket);
    await socket.close();

    socket.receive(TextDataReceived('late'));
    await pumpEventQueue();

    expect(heard, ['done']);
  });

  test('Given $subject whose handler has yet to get two messages, '
      'when the transport ends the events, '
      'then the socket is closed at once.', () {
    final socket = create();
    _heard(socket);
    socket
      ..receive(TextDataReceived('a'))
      ..receive(TextDataReceived('b'));

    socket.end();

    expect(socket.isClosed, isTrue);
  });

  test(
    'Given $subject whose transport reported two messages and the close of the peer before a handler listened, '
    'when a handler listens, '
    'then it gets the messages, the close and the end.',
    () async {
      final socket = create();
      socket
        ..receive(TextDataReceived('a'))
        ..receive(TextDataReceived('b'))
        ..end(CloseReceived(1000, 'bye'));
      await pumpEventQueue();

      final heard = _heard(socket);
      await pumpEventQueue();

      expect(heard, [
        TextDataReceived('a'),
        TextDataReceived('b'),
        CloseReceived(1000, 'bye'),
        'done',
      ]);
    },
  );

  test('Given $subject whose handler reads its events with await for, '
      'when the transport reports two messages and ends with the close of the peer, '
      'then the handler gets all three before its loop ends.', () async {
    final socket = create();
    final heard = <WebSocketEvent>[];
    final handled = () async {
      await for (final event in socket.events) {
        heard.add(event);
      }
    }();

    socket
      ..receive(TextDataReceived('a'))
      ..receive(TextDataReceived('b'))
      ..end(CloseReceived(1000, 'bye'));
    await handled;

    expect(heard, [
      TextDataReceived('a'),
      TextDataReceived('b'),
      CloseReceived(1000, 'bye'),
    ]);
  });
}
