import 'dart:async';
import 'dart:isolate';

import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

void main() {
  test('Given a synchronous factory, '
      'when IsolatedObject is created, '
      'then it successfully initializes', () async {
    final isolated = IsolatedObject<_Counter>(() => _Counter(0));

    // Verify it's usable by evaluating a simple operation
    final result = await isolated.evaluate((counter) => counter.value);
    expect(result, 0);

    await isolated.close();
  });

  test('Given an async factory, '
      'when IsolatedObject is created, '
      'then it successfully initializes', () async {
    final isolated = IsolatedObject<_Counter>(() async {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      return _Counter(42);
    });

    final result = await isolated.evaluate((counter) => counter.value);
    expect(result, 42);

    await isolated.close();
  });

  test('Given a factory that throws, '
      'when IsolatedObject is created, '
      'then subsequent operations fail gracefully', () async {
    final isolated = IsolatedObject<_Counter>(() {
      throw Exception('Factory failed');
    });

    expect(
      () => isolated.evaluate((counter) => counter.value),
      throwsA(anything),
    );
  });

  test('Given a factory that throws, '
      'when IsolatedObject is created, '
      'then the isolate it spawned exits.', () async {
    final exited = ReceivePort();
    final onExit = exited.sendPort;

    final isolated = IsolatedObject<_Counter>(() {
      Isolate.current.addOnExitListener(onExit);
      throw Exception('Factory failed');
    });
    await expectLater(
      isolated.evaluate((counter) => counter.value),
      throwsA(isA<RemoteError>()),
    );

    await expectLater(exited.first, completes);
  });

  test('Given a factory that throws, '
      'when an isolate creates an IsolatedObject and handles the failure, '
      'then that isolate exits.', () async {
    final exited = ReceivePort();

    await Isolate.spawn(_createFailing, null, onExit: exited.sendPort);

    await expectLater(exited.first, completes);
  });
}

Future<void> _createFailing(void _) async {
  final isolated = IsolatedObject<_Counter>(() {
    throw Exception('Factory failed');
  });
  try {
    await isolated.evaluate((counter) => counter.value);
  } on RemoteError {
    // Expected.
  }
}

class _Counter {
  int value;
  _Counter(this.value);

  void add(int amount) => value += amount;
  void increment() => value++;
}
