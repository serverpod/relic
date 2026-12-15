import 'package:relic_core/relic_core.dart';
import 'package:relic_native/relic_native.dart';
import 'package:test/test.dart';

void main() {
  test('Given fewer reactors than isolates, when serving natively, '
      'then startup fails with an argument error', () async {
    final app = RelicApp();

    await expectLater(
      app
          .serveNative(
            port: 0,
            noOfIsolates: 2,
            options: const NativeOptions(reactorCapacity: 1),
          )
          .timeout(const Duration(seconds: 2)),
      throwsA(
        isA<ArgumentError>().having(
          (error) => error.name,
          'name',
          'noOfIsolates',
        ),
      ),
    );
  });
}
