import 'dart:io';

import 'package:path/path.dart' as p;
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

  test(
    'Given an If-Range header with a matching ETag, '
    'when a range request is made, '
    'then a 206 Partial Content response with partial content is returned',
    () async {
      final initialResponse = await makeRequest(handler, '/test_file.txt');
      final etag = initialResponse.headers.etag!.value;
      final headers = Headers.build(
        (mh) => mh
          ..range = RangeHeader(ranges: [Range(start: 0, end: 4)])
          ..ifRange = IfRangeHeader(etag: ETagHeader(value: etag)),
      );

      final response = await makeRequest(
        handler,
        '/test_file.txt',
        headers: headers,
      );

      expect(response.statusCode, HttpStatus.partialContent);
      expect(response.body.contentLength, 5);
      expect(response.readAsString(), completion(fileContent.substring(0, 5)));
    },
  );

  test('Given an If-Range header with a non-matching ETag, '
      'when a range request is made, '
      'then a 200 OK status with full content is returned', () async {
    const nonMatchingEtag = ETagHeader(value: 'non-existent-etag');
    final headers = Headers.build(
      (mh) => mh
        ..range = RangeHeader(ranges: [Range(end: 4)])
        ..ifRange = IfRangeHeader(etag: nonMatchingEtag),
    );

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.ok);
    expect(response.body.contentLength, fileContent.length);
    expect(response.readAsString(), completion(fileContent));
  });

  test(
    'Given an If-Range header with a weak ETag whose value matches the current one, '
    'when a range request is made, '
    'then a 200 OK with full content is returned (a weak validator cannot satisfy a range, RFC 9110 13.1.5)',
    () async {
      final initialResponse = await makeRequest(handler, '/test_file.txt');
      final etag = initialResponse.headers.etag!.value;
      final headers = Headers.build(
        (mh) => mh
          ..range = RangeHeader(ranges: [Range(start: 0, end: 4)])
          ..ifRange = IfRangeHeader(
            etag: ETagHeader(value: etag, isWeak: true),
          ),
      );

      final response = await makeRequest(
        handler,
        '/test_file.txt',
        headers: headers,
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(response.body.contentLength, fileContent.length);
      expect(response.readAsString(), completion(fileContent));
    },
  );

  test('Given an If-Range header that is neither an ETag nor a date, '
      'when a range request is made, '
      'then a 200 OK status is returned with the full body.', () async {
    final headers = Headers.fromMap({
      'range': ['bytes=0-4'],
      'if-range': ['not-a-validator'],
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
    'Given an If-Range header with a matching Last-Modified date, '
    'when a range request is made, '
    'then a 206 Partial Content response with partial content is returned',
    () async {
      final rootPath = p.join(d.sandbox, 'test_file.txt');
      final modified = File(rootPath).statSync().modified.toUtc();
      final headers = Headers.build(
        (mh) => mh
          ..range = RangeHeader(ranges: [Range(start: 0, end: 4)])
          ..ifRange = IfRangeHeader(lastModified: modified),
      );

      final response = await makeRequest(
        handler,
        '/test_file.txt',
        headers: headers,
      );

      expect(response.statusCode, HttpStatus.partialContent);
      expect(response.body.contentLength, 5);
      expect(response.readAsString(), completion(fileContent.substring(0, 5)));
    },
  );

  test(
    'Given an If-Range header with a non-matching (earlier) Last-Modified date, '
    'when a range request is made, '
    'then a 200 OK status with full content is returned',
    () async {
      final rootPath = p.join(d.sandbox, 'test_file.txt');
      final modified = File(rootPath).statSync().modified.toUtc();
      final earlierModified = modified.subtract(const Duration(days: 1));
      final headers = Headers.build(
        (mh) => mh
          ..range = RangeHeader(ranges: [Range(start: 0, end: 4)])
          ..ifRange = IfRangeHeader(lastModified: earlierModified),
      );

      final response = await makeRequest(
        handler,
        '/test_file.txt',
        headers: headers,
      );

      expect(response.statusCode, HttpStatus.ok);
      expect(response.body.contentLength, fileContent.length);
      expect(response.readAsString(), completion(fileContent));
    },
  );

  test('Given an If-Range header with a date later than Last-Modified, '
      'when a range request is made, '
      'then a 200 OK status is returned with the full body.', () async {
    final rootPath = p.join(d.sandbox, 'test_file.txt');
    final modified = File(rootPath).statSync().modified.toUtc();
    final laterModified = modified.add(const Duration(days: 1));
    final headers = Headers.build(
      (mh) => mh
        ..range = RangeHeader(ranges: [Range(start: 0, end: 4)])
        ..ifRange = IfRangeHeader(lastModified: laterModified),
    );

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.ok);
    expect(response.readAsString(), completion(fileContent));
  });

  test(
    'Given a file modified at 03:04:05.450123 and an If-Range of 03:04:05, '
    'when a range request is made, '
    'then a 206 Partial Content status is returned with the range.',
    () async {
      File(
        d.path('test_file.txt'),
      ).setLastModifiedSync(DateTime.utc(2026, 1, 2, 3, 4, 5, 450, 123));
      final headers = Headers.fromMap({
        'range': ['bytes=0-4'],
        'if-range': ['Fri, 02 Jan 2026 03:04:05 GMT'],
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
}
