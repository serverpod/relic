import 'dart:io';

import 'package:ffi/ffi.dart';
import 'package:relic_native/src/bindings.dart' as native;
import 'package:test/test.dart';

void main() {
  // ci.yaml's native_io_uring job builds the library for one event loop
  // backend and names that backend here.
  final named = Platform.environment['RELIC_NATIVE_BACKEND'];

  test('Given RELIC_NATIVE_BACKEND names an event loop backend, '
      'when the library reports its backend, '
      'then it is the named one.', () {
    final built = native.nativeBackend().toDartString();

    expect(built, named);
  }, skip: named == null ? 'RELIC_NATIVE_BACKEND names no backend.' : null);
}
