import 'dart:io';

import 'package:test/test.dart';

void main() {
  test('Given the sources build.zig.zon links into the library, '
      'when THIRD_PARTY_NOTICES is read, '
      'then it names each of them and the Zig version.', () {
    final zon = File('build.zig.zon').readAsStringSync();
    final zig = RegExp(r'\.minimum_zig_version = "(.*)"').firstMatch(zon)![1];
    // A lazy dependency is for the Zig tests and never linked.
    final urls = RegExp(r'\.\w+ = \.\{[^{}]*\.url = "(.*)"[^{}]*\}')
        .allMatches(zon)
        .where((dependency) => !dependency[0]!.contains('.lazy = true'))
        .map((dependency) => dependency[1]!);

    final notices = File('THIRD_PARTY_NOTICES').readAsStringSync();

    expect(urls, isNotEmpty);
    expect(
      [...urls, 'Zig $zig'].where((source) => !notices.contains(source)),
      isEmpty,
    );
  });
}
