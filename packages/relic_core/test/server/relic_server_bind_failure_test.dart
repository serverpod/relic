import 'dart:async';

import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

void main() {
  test('Given a server of 2 isolates whose adapter fails to bind, '
      'when it is started, '
      'then the start fails with the error of each bind.', () async {
    final server = RelicServer(
      () => Future<Adapter>.error(StateError('Port taken')),
      noOfIsolates: 2,
    );

    await expectLater(
      server.mountAndStart((_) => Response.ok()),
      throwsA(
        isA<ParallelWaitError<List<void>, List<AsyncError?>>>().having(
          (e) => [for (final error in e.errors) '${error?.error}'],
          'errors',
          ['Bad state: Port taken', 'Bad state: Port taken'],
        ),
      ),
    );
  });
}
