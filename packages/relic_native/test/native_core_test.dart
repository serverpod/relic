import 'dart:io';

import 'package:relic_native/src/bindings.dart' as native;
import 'package:test/test.dart';

void main() {
  // ci.yaml's native_cores job builds the library for one core and names
  // that core here.
  final named = Platform.environment['RELIC_NATIVE_CORE'];

  test('Given RELIC_NATIVE_CORE names a connection core, '
      'when the library reports its core, '
      'then it is the named one.', () {
    const cores = ['fiber', 'state_machine'];

    final built = cores[native.nativeCore()];

    expect(built, named);
  }, skip: named == null ? 'RELIC_NATIVE_CORE names no core.' : null);
}
