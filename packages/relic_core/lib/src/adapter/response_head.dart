import 'dart:convert';
import 'dart:typed_data';

import '../context/result.dart';
import '../headers/headers.dart';
import '../util/http_date.dart';
import 'response_framing.dart';

/// The status line and header block of a response, sized before it is
/// written so the caller can put it straight into the buffer the native
/// side takes over.
///
/// The response's headers go out except the ones a [ResponseFraming]
/// decides. The framing's own follow: the type, the date, the length or
/// the codings, and the Connection option the framing asks for.
final class ResponseHead {
  final Uint8List _statusLine;
  final Headers _headers;
  final ResponseFraming _framing;
  final String? _transferEncoding;

  /// An upper bound on the bytes [writeTo] produces.
  final int bound;

  /// Where [writeTo] last put the Date value, for an adapter that stamps
  /// the date on the wire. -1 when the head has no Date.
  int dateOffset = -1;

  factory ResponseHead(Response response, ResponseFraming framing) {
    final headers = response.headers;
    final statusLine = _statusLineFor(response.statusCode);
    final transferEncoding = framing.transferEncoding?.join(', ');
    var bound = statusLine.length + 2;
    // An empty Headers skips the name walk and its iterator.
    if (!headers.isEmpty) {
      for (final name in headers.names) {
        for (final value in headers.values(name)) {
          bound += name.lower.length + value.length + 4;
        }
      }
    }
    if (framing.contentType case final contentType?) {
      bound += 'content-type: '.length + contentType.length + 2;
    }
    if (framing.date case final date?) {
      bound += 'date: '.length + date.length + 2;
    }
    if (transferEncoding != null) {
      bound += 'transfer-encoding: '.length + transferEncoding.length + 2;
    }
    bound += 'content-length: '.length + _maxContentLengthDigits + 2;
    if (framing.connection case final connection?) {
      bound += 'connection: '.length + connection.value.length + 2;
    }
    return ResponseHead._(
      statusLine,
      headers,
      framing,
      transferEncoding,
      bound,
    );
  }

  ResponseHead._(
    this._statusLine,
    this._headers,
    this._framing,
    this._transferEncoding,
    this.bound,
  );

  /// Writes the head into [out], which holds at least [bound] bytes, and
  /// returns how many bytes it took.
  int writeTo(Uint8List out) {
    out.setRange(0, _statusLine.length, _statusLine);
    var off = _statusLine.length;
    if (!_headers.isEmpty) {
      for (final name in _headers.names) {
        if (ResponseFraming.isFramingHeader(name)) continue;
        for (final value in _headers.values(name)) {
          off = _field(out, off, name.lower, value);
        }
      }
    }
    if (_framing.contentType case final contentType?) {
      off = _copy(out, off, _contentTypeLine(contentType));
    }
    if (_framing.dateLine case final dateLine?) {
      dateOffset = off + _dateName.length;
      out.setRange(off, off + dateLine.length, dateLine);
      off += dateLine.length;
    } else if (_framing.date case final date?) {
      dateOffset = off + _dateName.length;
      off = identical(date, stampedDate)
          ? _copy(out, off, _stampedDateLine)
          : _field(out, off, 'date', date);
    }
    if (_framing.contentLength case final contentLength?) {
      off = _copy(out, off, _contentLengthName);
      off = _digits(out, off, contentLength);
      off = _crlf(out, off);
    }
    if (_transferEncoding case final transferEncoding?) {
      off = _field(out, off, 'transfer-encoding', transferEncoding);
    }
    if (_framing.connection case final connection?) {
      off = _field(out, off, 'connection', connection.value);
    }
    return _crlf(out, off);
  }
}

/// What precedes the value on a Date line.
const _dateName = 'date: ';

/// The Date line of the stand-in an adapter stamps.
final _stampedDateLine = latin1.encode('$_dateName$stampedDate\r\n');

/// What precedes the value on a Content-Length line.
final _contentLengthName = latin1.encode('content-length: ');

/// The Content-Type line last written, by its value. Bodies of one type
/// share the value's string, so a server that answers one type mostly
/// copies the line.
String? _contentType;
Uint8List _contentTypeBytes = Uint8List(0);

Uint8List _contentTypeLine(String value) {
  if (identical(value, _contentType)) return _contentTypeBytes;
  final line = Uint8List('content-type'.length + value.length + 4);
  _field(line, 0, 'content-type', value);
  _contentType = value;
  return _contentTypeBytes = line;
}

int _copy(Uint8List out, int off, Uint8List bytes) {
  out.setRange(off, off + bytes.length, bytes);
  return off + bytes.length;
}

/// The head of [response] as bytes, framed by [framing], for an adapter
/// that writes it from its own buffer.
Uint8List encodeResponseHead(Response response, ResponseFraming framing) {
  final head = ResponseHead(response, framing);
  final out = Uint8List(head.bound);
  return Uint8List.sublistView(out, 0, head.writeTo(out));
}

int _field(Uint8List out, int off, String name, String value) {
  var at = _latin1(out, off, name);
  out[at++] = 0x3a;
  out[at++] = 0x20;
  at = _latin1(out, at, value);
  return _crlf(out, at);
}

int _crlf(Uint8List out, int off) {
  out[off] = 0x0d;
  out[off + 1] = 0x0a;
  return off + 2;
}

/// One byte per character, as the Latin-1 encoder produces, and the same
/// rejection of anything beyond it.
int _latin1(Uint8List out, int off, String s) {
  for (var i = 0; i < s.length; i++) {
    final c = s.codeUnitAt(i);
    if (c > 0xff) {
      throw ArgumentError.value(s, 'value', 'Contains a non-Latin-1 character');
    }
    out[off + i] = c;
  }
  return off + s.length;
}

int _digits(Uint8List out, int off, int n) {
  if (n == 0) {
    out[off] = 0x30;
    return off + 1;
  }
  var digits = 0;
  for (var v = n; v > 0; v ~/= 10) {
    digits++;
  }
  var v = n;
  for (var i = off + digits - 1; i >= off; i--) {
    out[i] = 0x30 + v % 10;
    v ~/= 10;
  }
  return off + digits;
}

/// The digits of the largest content length, 2^63 - 1.
const _maxContentLengthDigits = 19;

/// The status lines by status, each built on first use.
final _statusLines = List<Uint8List?>.filled(600, null);

Uint8List _statusLineFor(int status) {
  // Always answered as HTTP/1.1, as dart:io does. A 1.0 client understands
  // it, and keep-alive follows the request, not the version here.
  if (status < 100 || status >= 600) return _statusLine(status);
  return _statusLines[status] ??= _statusLine(status);
}

Uint8List _statusLine(int status) =>
    latin1.encode('HTTP/1.1 $status ${_reason(status)}\r\n');

String _reason(int status) => switch (status) {
  100 => 'Continue',
  101 => 'Switching Protocols',
  200 => 'OK',
  201 => 'Created',
  202 => 'Accepted',
  204 => 'No Content',
  206 => 'Partial Content',
  301 => 'Moved Permanently',
  302 => 'Found',
  303 => 'See Other',
  304 => 'Not Modified',
  307 => 'Temporary Redirect',
  308 => 'Permanent Redirect',
  400 => 'Bad Request',
  401 => 'Unauthorized',
  403 => 'Forbidden',
  404 => 'Not Found',
  405 => 'Method Not Allowed',
  406 => 'Not Acceptable',
  408 => 'Request Timeout',
  409 => 'Conflict',
  410 => 'Gone',
  411 => 'Length Required',
  412 => 'Precondition Failed',
  413 => 'Content Too Large',
  414 => 'URI Too Long',
  415 => 'Unsupported Media Type',
  416 => 'Range Not Satisfiable',
  417 => 'Expectation Failed',
  422 => 'Unprocessable Content',
  426 => 'Upgrade Required',
  429 => 'Too Many Requests',
  431 => 'Request Header Fields Too Large',
  500 => 'Internal Server Error',
  501 => 'Not Implemented',
  502 => 'Bad Gateway',
  503 => 'Service Unavailable',
  504 => 'Gateway Timeout',
  505 => 'HTTP Version Not Supported',
  _ => '',
};
