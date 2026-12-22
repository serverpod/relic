import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

void main() {
  group('AccessControlAllowHeadersHeader.headers', () {
    test(
      'Given repeated names with mixed case and whitespace, '
      'when constructed, then distinct names keep their first-seen order',
      () {
        final header = AccessControlAllowHeadersHeader.headers([
          ' X-Trace\t',
          'Content-Type',
          'x-trace',
          ' CONTENT-TYPE ',
        ]);

        expect(header.headers, ['x-trace', 'content-type']);
        final encoded = AccessControlAllowHeadersHeader.encodeHeader(header);
        expect(AccessControlAllowHeadersHeader.parse(encoded), header);
      },
    );

    for (final (description, names) in [
      ('no names', <String>[]),
      ('a blank name', ['X-Trace', ' \t']),
      ('a padded wildcard', [' * ']),
      ('a wildcard alongside a name', ['X-Trace', '*']),
      ('two names in one entry', ['X-Trace, Content-Type']),
    ]) {
      test(
        'Given $description, when constructed, then it throws ArgumentError',
        () {
          expect(
            () => AccessControlAllowHeadersHeader.headers(names),
            throwsArgumentError,
          );
        },
      );
    }
  });
}
