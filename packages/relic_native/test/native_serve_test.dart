import 'package:relic_core/relic_core.dart';
import 'package:relic_native/relic_native.dart';
import 'package:test/test.dart';

void main() {
  test('Given fewer reactors than isolates, when serving natively, '
      'then startup succeeds', () async {
    final app = RelicApp();
    final server = await app.serveNative(
      port: 0,
      noOfIsolates: 2,
      options: const NativeOptions(reactorCapacity: 1),
    );
    addTearDown(() => server.close(force: true));

    expect(server.port, isPositive);
  });
}
