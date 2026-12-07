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

  test('Given an If-Modified-Since header with a matching date, '
      'when a request is made for the file, '
      'then a 304 Not Modified status is returned with no body', () async {
    final initialResponse = await makeRequest(handler, '/test_file.txt');
    final lastModified = initialResponse.headers.lastModified!;

    final headers = Headers.build((mh) => mh.ifModifiedSince = lastModified);

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.notModified);
    expect(response.body.contentLength, 0);
    expect(await response.readAsString(), isEmpty);
  });

  test('Given an If-Modified-Since header with an earlier date, '
      'when a request is made for the file, '
      'then a 200 OK status is returned with the full body', () async {
    final initialResponse = await makeRequest(handler, '/test_file.txt');
    final lastModified = initialResponse.headers.lastModified!;

    // Create an earlier date, simulating the client's cached date
    final earlierDate = lastModified.subtract(const Duration(days: 1));

    final headers = Headers.build((mh) => mh.ifModifiedSince = earlierDate);

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.ok);
    expect(response.body.contentLength, fileContent.length);
    expect(response.readAsString(), completion(fileContent));
  });

  test('Given an If-Modified-Since header with a future date, '
      'when a request is made for the file, '
      'then a 304 Not Modified status is returned with no body', () async {
    final initialResponse = await makeRequest(handler, '/test_file.txt');
    final lastModified = initialResponse.headers.lastModified!;

    // Create a future date, simulating a client with a somehow "newer" cached date
    final futureDate = lastModified.add(const Duration(days: 1));

    final headers = Headers.build((mh) => mh.ifModifiedSince = futureDate);

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.notModified);
    expect(response.body.contentLength, 0);
    expect(await response.readAsString(), isEmpty);
  });

  test(
    'Given a file modified at 03:04:05.450123 and an If-Modified-Since of 03:04:05, '
    'when a request is made for the file, '
    'then a 304 Not Modified status is returned with no body.',
    () async {
      File(
        d.path('test_file.txt'),
      ).setLastModifiedSync(DateTime.utc(2026, 1, 2, 3, 4, 5, 450, 123));
      final headers = Headers.fromMap({
        'if-modified-since': ['Fri, 02 Jan 2026 03:04:05 GMT'],
      });

      final response = await makeRequest(
        handler,
        '/test_file.txt',
        headers: headers,
      );

      expect(response.statusCode, HttpStatus.notModified);
      expect(await response.readAsString(), isEmpty);
    },
  );

  test('Given an If-Modified-Since header that is not a date, '
      'when a request is made for the file, '
      'then a 200 OK status is returned with the full body.', () async {
    final headers = Headers.fromMap({
      'if-modified-since': ['not-a-date'],
    });

    final response = await makeRequest(
      handler,
      '/test_file.txt',
      headers: headers,
    );

    expect(response.statusCode, HttpStatus.ok);
    expect(response.readAsString(), completion(fileContent));
  });
}
