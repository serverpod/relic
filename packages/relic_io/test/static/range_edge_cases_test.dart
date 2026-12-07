@Timeout.none
library;

import 'dart:io';

import 'package:relic_core/relic_core.dart';
import 'package:relic_io/relic_io.dart';
import 'package:test/test.dart';
import 'package:test_descriptor/test_descriptor.dart' as d;

import 'test_util.dart'; // Provides the makeRequest helper

void main() {
  const fileContent = '0123456789ABCDEF'; // 16 bytes
  late Handler handler;

  setUp(() async {
    await d.file('test_file.txt', fileContent).create();
    handler = StaticHandler.directory(
      Directory(d.sandbox),
      cacheControl: (_, _) => null,
    ).asHandler;
  });

  test('Given a Range header with an invalid range-set, '
      'when a request is made for the file, '
      'then a 200 OK status is returned with the full body.', () async {
    final headers = Headers.fromMap({
      'range': ['bytes=invalid'],
    });

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.ok);
    expect(response.readAsString(), completion(fileContent));
  });

  test('Given a Range header with no unit, '
      'when a request is made for the file, '
      'then a 200 OK status is returned with the full body.', () async {
    final headers = Headers.fromMap({
      'range': ['0-5'],
    });

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.ok);
    expect(response.readAsString(), completion(fileContent));
  });

  test('Given a Range header that is not a ranges-specifier, '
      'when a request is made for the file, '
      'then a 200 OK status is returned with the full body.', () async {
    final headers = Headers.fromMap({
      'range': ['abc123xyz'],
    });

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.ok);
    expect(response.readAsString(), completion(fileContent));
  });

  test('Given a Range header with a colon in place of the equals sign, '
      'when a request is made for the file, '
      'then a 200 OK status is returned with the full body.', () async {
    final headers = Headers.fromMap({
      'range': ['bytes: 0-22'],
    });

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.ok);
    expect(response.readAsString(), completion(fileContent));
  });

  test('Given a Range header with no ranges, '
      'when a request is made for the file, '
      'then a 200 OK status is returned with the full body.', () async {
    final headers = Headers.fromMap({
      'range': ['bytes='],
    });

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.ok);
    expect(response.readAsString(), completion(fileContent));
  });

  test('Given a Range header in a unit other than bytes, '
      'when a request is made for the file, '
      'then a 200 OK status is returned with the full body.', () async {
    final headers = Headers.fromMap({
      'range': ['items=0-5'],
    });

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.ok);
    expect(response.readAsString(), completion(fileContent));
  });

  test('Given a non-numeric Range header in a unit other than bytes, '
      'when a request is made for the file, '
      'then a 200 OK status is returned with the full body.', () async {
    final headers = Headers.fromMap({
      'range': ['items=a-z'],
    });

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.ok);
    expect(response.readAsString(), completion(fileContent));
  });

  test(
    'Given a Range header with a trailing comma, '
    'when a request is made for the file, '
    'then a 206 Partial Content status is returned with the range.',
    () async {
      final headers = Headers.fromMap({
        'range': ['bytes=0-4,'],
      });

      final response = await makeRequest(
        handler,
        '/test_file.txt',
        headers: headers,
      );

      expect(response.statusCode, HttpStatus.partialContent);
      expect(response.readAsString(), completion(fileContent.substring(0, 5)));
    },
  );

  test('Given a Range header whose first position is too large for an int, '
      'when a request is made for the file, '
      'then a 200 OK status is returned with the full body.', () async {
    final headers = Headers.fromMap({
      'range': ['bytes=99999999999999999999-5'],
    });

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.ok);
    expect(response.readAsString(), completion(fileContent));
  });

  test(
    'Given a Range header whose last position is the largest int, '
    'when a request is made for the file, '
    'then a 206 Partial Content status is returned up to the end of the file.',
    () async {
      final headers = Headers.build(
        (mh) => mh.range = RangeHeader(
          ranges: [Range(start: 10, end: 9223372036854775807)],
        ),
      );

      final response = await makeRequest(
        handler,
        '/test_file.txt',
        headers: headers,
      );

      expect(response.statusCode, HttpStatus.partialContent);
      expect(response.readAsString(), completion('ABCDEF'));
    },
  );

  test(
    'Given a Range header with the unit in upper case, '
    'when a request is made for the file, '
    'then a 206 Partial Content status is returned with the range.',
    () async {
      final headers = Headers.fromMap({
        'range': ['BYTES=0-4'],
      });

      final response = await makeRequest(
        handler,
        '/test_file.txt',
        headers: headers,
      );

      expect(response.statusCode, HttpStatus.partialContent);
      expect(response.readAsString(), completion(fileContent.substring(0, 5)));
    },
  );

  group('Given potentially problematic Range requests', () {
    test('Given a Range request with start beyond file length, '
        'when a request is made for the file, '
        'then a 416 Requested Range Not Satisfiable is returned', () async {
      // File is 16 bytes (0-15), requesting bytes starting from 100
      final headers = Headers.build(
        (mh) => mh.range = RangeHeader(ranges: [Range(start: 100, end: 105)]),
      );

      final response = await makeRequest(
        handler,
        '/test_file.txt',
        headers: headers,
      );

      expect(response.statusCode, HttpStatus.requestedRangeNotSatisfiable);
    });

    test('Given a suffix-byte-range-spec greater than file length, '
        'when a request is made for the file, '
        'then content is returned', () async {
      // File is 16 bytes, requesting last 100 bytes
      final headers = Headers.build(
        (mh) => mh.range = RangeHeader(ranges: [Range(end: 100)]),
      );

      final response = await makeRequest(
        handler,
        '/test_file.txt',
        headers: headers,
      );

      expect(response.statusCode, HttpStatus.partialContent);
      expect(response.body.contentLength, 16);
    });

    test('Given a Range request where end < start, '
        'when a request is made for the file, '
        'then a 416 Requested Range Not Satisfiable is returned', () async {
      // Invalid range: end (2) < start (5)
      final headers = Headers.build(
        (mh) => mh.range = RangeHeader(ranges: [Range(start: 5, end: 2)]),
      );

      final response = await makeRequest(
        handler,
        '/test_file.txt',
        headers: headers,
      );

      expect(response.statusCode, HttpStatus.requestedRangeNotSatisfiable);
    });
  });

  test(
    'Given two ranges where the second starts past the end of the file, '
    'when a request is made for the file, '
    'then a 206 Partial Content status is returned with the first range alone.',
    () async {
      final headers = Headers.fromMap({
        'range': ['bytes=0-1,100-200'],
      });

      final response = await makeRequest(
        handler,
        '/test_file.txt',
        headers: headers,
      );

      expect(response.statusCode, HttpStatus.partialContent);
      expect(response.headers.contentRange?.start, 0);
      expect(response.headers.contentRange?.end, 1);
      expect(response.readAsString(), completion('01'));
    },
  );

  test('Given three ranges where the second starts past the end of the file, '
      'when a request is made for the file, '
      'then a multipart body is returned with the other two ranges.', () async {
    final headers = Headers.fromMap({
      'range': ['bytes=0-1,100-200,3-4'],
    });

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.partialContent);
    final boundary = response.body.bodyType!.parameter('boundary')!;
    expect(
      await response.readAsString(),
      '\r\n--$boundary\r\nContent-Type: text/plain\r\n'
      'Content-Range: bytes 0-1/16\r\n\r\n01'
      '\r\n--$boundary\r\nContent-Type: text/plain\r\n'
      'Content-Range: bytes 3-4/16\r\n\r\n34'
      '\r\n--$boundary--\r\n',
    );
  });

  test('Given two ranges that both start past the end of the file, '
      'when a request is made for the file, '
      'then a 416 Requested Range Not Satisfiable is returned.', () async {
    final headers = Headers.fromMap({
      'range': ['bytes=100-200,300-400'],
    });

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.requestedRangeNotSatisfiable);
  });

  test(
    'Given a Range that starts past the end of the file, '
    'when a request is made for the file, '
    'then the 416 response carries a Content-Range with the file size.',
    () async {
      final headers = Headers.fromMap({
        'range': ['bytes=100-200'],
      });

      final response = await makeRequest(
        handler,
        '/test_file.txt',
        headers: headers,
      );

      expect(response.statusCode, HttpStatus.requestedRangeNotSatisfiable);
      expect(response.headers['content-range'], ['bytes */16']);
    },
  );

  group('Given boundary Range requests', () {
    test(
      'Given a Range request for the last byte, '
      'when a request is made for the file, '
      'then a 206 Partial Content status is returned with correct content',
      () async {
        // File is 16 bytes (0-15), requesting byte 15
        final headers = Headers.build(
          (mh) => mh.range = RangeHeader(ranges: [Range(start: 15, end: 15)]),
        );

        final response = await makeRequest(
          handler,
          '/test_file.txt',
          headers: headers,
        );

        expect(response.statusCode, HttpStatus.partialContent);
        expect(response.body.contentLength, 1);
        expect(response.readAsString(), completion('F')); // Last character

        final contentRange = response.headers.contentRange;
        expect(contentRange, isNotNull);
        expect(contentRange!.start, 15);
        expect(contentRange.end, 15);
        expect(contentRange.size, fileContent.length);
      },
    );

    test(
      'Given a Range request for the first byte, '
      'when a request is made for the file, '
      'then a 206 Partial Content status is returned with correct content',
      () async {
        // File is 16 bytes (0-15), requesting byte 0
        final headers = Headers.build(
          (mh) => mh.range = RangeHeader(ranges: [Range(start: 0, end: 0)]),
        );

        final response = await makeRequest(
          handler,
          '/test_file.txt',
          headers: headers,
        );

        expect(response.statusCode, HttpStatus.partialContent);
        expect(response.body.contentLength, 1);
        expect(response.readAsString(), completion('0')); // First character

        expect(response.headers.acceptRanges?.isBytes, isTrue);
        final contentRange = response.headers.contentRange;
        expect(contentRange, isNotNull);
        expect(contentRange!.start, 0);
        expect(contentRange.end, 0);
        expect(contentRange.size, fileContent.length);
      },
    );

    test(
      'Given a Range request that extends to exactly the end of file, '
      'when a request is made for the file, '
      'then a 206 Partial Content status is returned with correct content',
      () async {
        // File is 16 bytes (0-15), requesting bytes 10-15
        final headers = Headers.build(
          (mh) => mh.range = RangeHeader(ranges: [Range(start: 10, end: 15)]),
        );

        final response = await makeRequest(
          handler,
          '/test_file.txt',
          headers: headers,
        );

        expect(response.statusCode, HttpStatus.partialContent);
        expect(response.body.contentLength, 6);
        expect(response.readAsString(), completion('ABCDEF')); // Last 6 chars

        final contentRange = response.headers.contentRange;
        expect(contentRange, isNotNull);
        expect(contentRange!.start, 10);
        expect(contentRange.end, 15);
        expect(contentRange.size, fileContent.length);
      },
    );

    test(
      'Given a Range request that extends beyond the end of file, '
      'when a request is made for the file, '
      'then a 206 Partial Content response is returned with adjusted range',
      () async {
        // File is 16 bytes (0-15), requesting bytes 10-25 (beyond file end)
        final headers = Headers.build(
          (mh) => mh.range = RangeHeader(ranges: [Range(start: 10, end: 25)]),
        );

        final response = await makeRequest(
          handler,
          '/test_file.txt',
          headers: headers,
        );

        expect(response.statusCode, HttpStatus.partialContent);
        expect(response.body.contentLength, 6);
        expect(response.readAsString(), completion('ABCDEF')); // Last 6 chars

        final contentRange = response.headers.contentRange;
        expect(contentRange, isNotNull);
        expect(contentRange!.start, 10);
        expect(contentRange.end, 15);
        expect(contentRange.size, fileContent.length);
      },
    );
  });

  group('Given suffix-byte-range-spec edge cases', () {
    test(
      'Given a suffix-byte-range-spec for the entire file, '
      'when a request is made for the file, '
      'then a 206 Partial Content status is returned with full content',
      () async {
        // File is 16 bytes, requesting last 16 bytes (entire file)
        final headers = Headers.build(
          (mh) => mh.range = RangeHeader(ranges: [Range(end: 16)]),
        );

        final response = await makeRequest(
          handler,
          '/test_file.txt',
          headers: headers,
        );

        expect(response.statusCode, HttpStatus.partialContent);
        expect(response.body.contentLength, fileContent.length);
        expect(response.readAsString(), completion(fileContent));

        final contentRange = response.headers.contentRange;
        expect(contentRange, isNotNull);
        expect(contentRange!.start, 0);
        expect(contentRange.end, 15);
        expect(contentRange.size, fileContent.length);
      },
    );

    test(
      'Given a suffix-byte-range-spec for 1 byte, '
      'when a request is made for the file, '
      'then a 206 Partial Content status is returned with the last byte',
      () async {
        // File is 16 bytes, requesting last 1 byte
        final headers = Headers.build(
          (mh) => mh.range = RangeHeader(ranges: [Range(end: 1)]),
        );

        final response = await makeRequest(
          handler,
          '/test_file.txt',
          headers: headers,
        );

        expect(response.statusCode, HttpStatus.partialContent);
        expect(response.body.contentLength, 1);
        expect(response.readAsString(), completion('F')); // Last character

        final contentRange = response.headers.contentRange;
        expect(contentRange, isNotNull);
        expect(contentRange!.start, 15); // Last byte is at index 15
        expect(contentRange.end, 15);
        expect(contentRange.size, fileContent.length);
      },
    );
  });
}
