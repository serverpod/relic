import 'dart:io';

import 'package:relic_core/adapter.dart';
import 'package:relic_core/relic_core.dart';

import 'http_response_extension.dart';
import 'ready_chunks.dart';

extension ResponseExIo on Response {
  /// Writes the response to an [HttpResponse].
  ///
  /// This method sets the status code, headers, and body on the [httpResponse]
  /// and returns a [Future] that completes when the body has been written.
  Future<void> writeHttpResponse(
    HttpResponse httpResponse, {
    required bool head,
    required HttpProtocol protocol,
    required bool keepAlive,
  }) async {
    final framing = ResponseFraming.of(
      this,
      head: head,
      protocol: protocol,
      keepAlive: keepAlive,
    );
    httpResponse.statusCode = statusCode;
    httpResponse.applyFraming(headers, framing);
    httpResponse.persistentConnection = !framing.closeAfter;

    final bytes = body.bytes;
    if (!framing.sendBody) {
      body.consume(); // a body is read once, sent or not
      // An empty stream writes the head. On close() dart:io would add a
      // zero Content-Length first, wrong on a 204 or 304 (RFC 9110 8.6).
      await httpResponse.addStream(const Stream.empty());
    } else if (bytes != null) {
      body.consume();
      httpResponse.add(bytes);
    } else {
      // dart:io holds up to 8 KB back while it buffers, and flush() does
      // not send it. A chunk would wait for the ones after it.
      httpResponse.bufferOutput = false;
      await httpResponse.addStream(joinReadyChunks(body.read()));
    }
    await httpResponse.flush();

    await httpResponse.close();
  }
}
