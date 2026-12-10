import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:async/async.dart';
import 'package:mime/mime.dart';

import 'types/body_type.dart';
import 'types/mime_type.dart';

/// The body of a request or response.
///
/// This tracks whether the body has been read. It's separate from [Message]
/// because the message may be changed with [Message.copyWith], but each instance
/// should share a notion of whether the body was read.
///
/// ## Creating Response Bodies
///
/// ### Text Body
/// ```dart
/// Body.fromString('Hello, World!')
/// ```
///
/// ### JSON Body
/// ```dart
/// final data = {'name': 'Alice', 'age': 30};
/// Body.fromString(
///   jsonEncode(data),
///   mimeType: MimeType.json,
/// )
/// ```
///
/// ### HTML Body
/// ```dart
/// Body.fromString(
///   '<html><body><h1>Welcome!</h1></body></html>',
///   mimeType: MimeType.html,
/// )
/// ```
///
/// ### Binary Data
/// ```dart
/// final bytes = Uint8List.fromList([1, 2, 3, 4]);
/// Body.fromData(bytes)
/// ```
///
/// ### Streaming Data
/// ```dart
/// Stream<Uint8List> dataStream = getFileStream();
/// Body.fromDataStream(
///   dataStream,
///   contentLength: fileSize,
///   mimeType: MimeType.octetStream,
/// )
/// ```
///
/// ### Empty Body
/// ```dart
/// Body.empty()
/// ```
///
/// ## Reading Request Bodies
///
/// **Important**: The body can only be read once!
///
/// ```dart
/// // Read as string
/// final text = await request.readAsString();
///
/// // Parse JSON
/// final data = jsonDecode(await request.readAsString());
///
/// // Read as stream
/// final stream = request.read();
/// await for (final chunk in stream) {
///   // Process chunk
/// }
/// ```
class Body {
  /// The stream [read] hands out.
  ///
  /// Null for a body built from [bytes], or one that [_open] makes. [read]
  /// makes that stream on demand, and an adapter that writes the bytes
  /// itself, or sends no body, never asks for it.
  Stream<Uint8List>? _stream;

  /// What makes the stream on [read], for a body built without one.
  Stream<Uint8List> Function()? _open;
  var _isRead = false;

  /// Whether the body was read, by [read] or [BodyConsume.consume].
  ///
  /// A body is read once.
  bool get isRead => _isRead;

  /// The length of the stream returned by [read], or `null` if that can't be
  /// determined efficiently.
  final int? contentLength;

  /// The whole body, when it was built from bytes or a string.
  ///
  /// An adapter writes this in one call instead of draining [read]. Null
  /// for a streamed body. Reading it does not count as reading the body.
  final Uint8List? bytes;

  /// The media type, charset and parameters of this body, or null if it has
  /// no media type.
  ///
  /// For incoming requests, this is populated from the request content type
  /// header.
  ///
  /// For outgoing responses, this field is used to create the content type
  /// header.
  ///
  /// Example:
  /// ```dart
  /// var body = Body.fromString('hello', mimeType: MimeType.plainText);
  /// print(body.bodyType?.toHeaderValue()); // text/plain; charset=utf-8
  /// ```
  BodyType? get bodyType => _type;
  BodyType? _type;

  /// A body from one of [bytes], [stream] or [open], or an empty body from
  /// none of them.
  ///
  /// [bytes] when the whole body is in hand. Its length is the
  /// [contentLength]. [stream] when the body arrives as it is read. A body
  /// consumed unread cancels it. [open] when making the stream costs
  /// something, such as opening a file: it runs once, when the body is
  /// read, and never for a body consumed unread. [bodyType] types the body,
  /// and [BodyType.fromContentType] makes one from a Content-Type header.
  ///
  /// The `from` factories cover the common cases.
  ///
  /// Throws [ArgumentError] when more than one of [bytes], [stream] and
  /// [open] is given.
  Body({
    this.bytes,
    Stream<Uint8List>? stream,
    Stream<Uint8List> Function()? open,
    int? contentLength,
    BodyType? bodyType,
  }) : _stream = stream,
       _type = bodyType,
       _open = open ?? (bytes == null && stream == null ? _openEmpty : null),
       contentLength =
           bytes?.length ??
           contentLength ??
           (stream == null && open == null ? 0 : null) {
    if (bytes != null
        ? stream != null || open != null
        : stream != null && open != null) {
      throw ArgumentError('Pass at most one of bytes, stream and open');
    }
  }

  static BodyType? _bodyType(
    MimeType? mimeType,
    Encoding? encoding,
    Map<String, String> parameters,
  ) {
    if (mimeType == null) {
      if (parameters.isNotEmpty) {
        throw ArgumentError.value(
          parameters,
          'parameters',
          'Requires a mimeType',
        );
      }
      return null;
    }
    if (parameters.isNotEmpty) {
      return BodyType(
        mimeType: mimeType,
        encoding: encoding,
        parameters: parameters,
      );
    }
    return _sharedBodyType(mimeType, encoding);
  }

  /// The type of a body of [mimeType] in [encoding] with no parameters.
  static BodyType _sharedBodyType(MimeType mimeType, Encoding? encoding) {
    // The pairs most bodies have, told by identity before the maps below
    // are asked. Through the maps a plain text body costs two lookups, each
    // with an identity hash. In a profile of a server that was 1.6% of its
    // user-mode samples, about 90 cycles a request.
    if (identical(encoding, utf8)) {
      if (identical(mimeType, MimeType.plainText)) return _plainUtf8;
      if (identical(mimeType, MimeType.json)) return _jsonUtf8;
      if (identical(mimeType, MimeType.html)) return _htmlUtf8;
    }
    // A BodyType is immutable and builds its header value once, so the
    // pairs of a MIME type and a known encoding are shared. The map is
    // keyed by identity, since the MIME types in use are constants. The cap
    // stops a caller that makes a MIME type per request from growing it
    // without bound. Any other encoding instance is the one a reader of the
    // body gets, so a type with one is not shared.
    if (encoding != null && !_isSharedEncoding(encoding)) {
      return BodyType(mimeType: mimeType, encoding: encoding);
    }
    var byEncoding = _sharedBodyTypes[mimeType];
    if (byEncoding == null) {
      if (_sharedBodyTypes.length >= _sharedBodyTypesLimit) {
        return BodyType(mimeType: mimeType, encoding: encoding);
      }
      byEncoding = _sharedBodyTypes[mimeType] = HashMap.identity();
    }
    return byEncoding[encoding] ??= BodyType(
      mimeType: mimeType,
      encoding: encoding,
    );
  }

  static final _plainUtf8 = BodyType(
    mimeType: MimeType.plainText,
    encoding: utf8,
  );
  static final _jsonUtf8 = BodyType(mimeType: MimeType.json, encoding: utf8);
  static final _htmlUtf8 = BodyType(mimeType: MimeType.html, encoding: utf8);

  static final _sharedBodyTypes =
      HashMap<MimeType, Map<Encoding?, BodyType>>.identity();
  static const _sharedBodyTypesLimit = 256;

  static bool _isSharedEncoding(Encoding encoding) =>
      identical(encoding, utf8) ||
      identical(encoding, latin1) ||
      identical(encoding, ascii);

  /// Creates an empty body.
  ///
  /// Example:
  /// ```dart
  /// final emptyBody = Body.empty();
  /// print(emptyBody.contentLength); // 0
  /// ```
  factory Body.empty() => Body();

  static Stream<Uint8List> _openEmpty() => const Stream.empty();

  /// Creates a body from a string.
  ///
  /// If [mimeType] is not provided, it will be inferred from the string.
  /// It is more performant to set it explicitly.
  ///
  /// Examples:
  /// ```dart
  /// // Simple text
  /// final body = Body.fromString('Hello, World!');
  ///
  /// // JSON with automatic detection
  /// final jsonBody = Body.fromString('{"message": "Hello"}');
  /// // Automatically detects application/json MIME type
  ///
  /// // HTML with automatic detection
  /// final htmlBody = Body.fromString('<!DOCTYPE html><html>...</html>');
  /// // Automatically detects text/html MIME type
  ///
  /// // With explicit MIME type and custom encoding
  /// final customBody = Body.fromString(
  ///   'Héllo world',
  ///   mimeType: MimeType.plainText,
  ///   encoding: latin1,
  /// );
  /// ```
  factory Body.fromString(
    String body, {
    Encoding encoding = utf8,
    MimeType? mimeType,
  }) {
    final encoded = encoding is Utf8Codec
        ? _encodeUtf8(body)
        : Uint8List.fromList(encoding.encode(body));

    mimeType ??= _tryInferTextMimeTypeFrom(body) ?? MimeType.plainText;

    return Body(bytes: encoded, bodyType: _sharedBodyType(mimeType, encoding));
  }

  static MimeType? _tryInferTextMimeTypeFrom(String content) {
    final end = content.length;
    var at = 0;
    while (at < end && _isWhitespace(content.codeUnitAt(at))) {
      at++;
    }
    if (at == end) return null;

    final first = content.codeUnitAt(at);
    if (first == 0x7B || first == 0x5B) return MimeType.json; // { [
    if (first != 0x3C) return null; // <

    if (content.startsWith('<?xml', at)) return MimeType.xml;
    if (content.startsWith('<!DOCTYPE html', at) ||
        content.startsWith('<!doctype html', at) ||
        content.startsWith('<html', at)) {
      return MimeType.html;
    }
    return null; // give up
  }

  /// Checks if a character is whitespace.
  static bool _isWhitespace(int c) =>
      c == 0x20 || c == 0x09 || c == 0x0A || c == 0x0D;

  /// Creates a body from a [Stream] of [Uint8List].
  ///
  /// This is useful for large files or streaming data where you don't want
  /// to load everything into memory at once.
  ///
  /// Examples:
  /// ```dart
  /// // Stream with known length (recommended for better HTTP performance)
  /// final streamBody = Body.fromDataStream(
  ///   fileStream,
  ///   mimeType: MimeType.pdf,
  ///   contentLength: fileSize,
  /// );
  ///
  /// // Stream with unknown length (uses chunked encoding)
  /// final dynamicBody = Body.fromDataStream(
  ///   dynamicStream,
  ///   mimeType: MimeType.json,
  ///   // contentLength omitted for chunked encoding
  /// );
  ///
  /// // Multipart stream with its boundary
  /// final multipartBody = Body.fromDataStream(
  ///   partsStream,
  ///   mimeType: MimeType.multipartFormData,
  ///   parameters: {'boundary': boundary},
  /// );
  /// ```
  ///
  /// [parameters] holds media type parameters other than `charset`, which
  /// [encoding] sets. Throws [ArgumentError] if [parameters] has a `charset`,
  /// or is not empty while [mimeType] is null.
  ///
  /// The framing takes Content-Length from [contentLength]. A response that
  /// sends no body, such as the answer to a HEAD request, cancels the stream
  /// without reading it. Pass [Body.new] `open` for a stream that opens a
  /// file or a connection when listened to.
  factory Body.fromDataStream(
    Stream<Uint8List> body, {
    Encoding? encoding,
    MimeType? mimeType = MimeType.octetStream,
    Map<String, String> parameters = const {},
    int? contentLength,
  }) {
    return Body(
      stream: body,
      contentLength: contentLength,
      bodyType: _bodyType(
        mimeType,
        _charsetFor(encoding, mimeType),
        parameters,
      ),
    );
  }

  /// The charset of a body with [mimeType] when [encoding] does not name
  /// one. A text type defaults to utf8, any other to none.
  static Encoding? _charsetFor(Encoding? encoding, MimeType? mimeType) =>
      encoding ?? (mimeType?.isText == true ? utf8 : null);

  static final _resolver = MimeTypeResolver();

  /// Creates a body from a [Uint8List].
  ///
  /// Will try to infer the [mimeType] if it is not provided.
  /// This will only work for some binary formats, and falls
  /// back to [MimeType.octetStream].
  ///
  /// Examples:
  /// ```dart
  /// // Binary data with automatic format detection
  /// final imageData = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, ...]);
  /// final imageBody = Body.fromData(imageData);
  /// // Automatically detects image/png from magic bytes
  ///
  /// // Binary data with explicit MIME type
  /// final binaryBody = Body.fromData(
  ///   data,
  ///   mimeType: MimeType.octetStream,
  /// );
  ///
  /// // PDF document detection
  /// final pdfBytes = utf8.encode('%PDF-1.4...');
  /// final pdfBody = Body.fromData(pdfBytes);
  /// // Automatically detects application/pdf
  /// ```
  ///
  /// [parameters] holds media type parameters other than `charset`, which
  /// [encoding] sets. Throws [ArgumentError] if [parameters] has a `charset`.
  factory Body.fromData(
    Uint8List body, {
    Encoding? encoding,
    MimeType? mimeType,
    Map<String, String> parameters = const {},
  }) {
    if (mimeType == null) {
      final mimeString = _resolver.lookup('', headerBytes: body);
      mimeType = mimeString == null ? null : MimeType.parse(mimeString);
    }
    return Body(
      bytes: body,
      bodyType: _bodyType(
        mimeType ?? MimeType.octetStream,
        _charsetFor(encoding, mimeType),
        parameters,
      ),
    );
  }

  /// The whole body as one buffer.
  ///
  /// Synchronous when the body was built from bytes or a string, and a
  /// [MaxBodySizeExceeded] is then thrown synchronously too. Counts as
  /// reading the body, like [read].
  FutureOr<Uint8List> readAll({int? maxLength}) {
    final bytes = this.bytes;
    if (bytes != null) {
      consume();
      if (maxLength != null && bytes.length > maxLength) {
        throw MaxBodySizeExceeded(maxLength);
      }
      return bytes;
    }
    return collectBytes(read(maxLength: maxLength));
  }

  /// Returns a [Stream] representing the body.
  ///
  /// Can only be called once to prevent accidental double-consumption
  /// and ensure predictable behavior.
  ///
  /// If [maxLength] is provided, the stream will throw a [MaxBodySizeExceeded]
  /// exception if the total bytes exceed the limit. This is useful for
  /// preventing denial-of-service attacks from unbounded body reads.
  ///
  /// **Note**: When [contentLength] is known and exceeds [maxLength], the
  /// exception is thrown immediately without consuming any data. When
  /// [contentLength] is unknown (chunked encoding), the exception is thrown
  /// as soon as the cumulative size exceeds the limit. On Windows the rest
  /// of the body is read and discarded first, since a socket closed with
  /// unread data there resets the connection before the response is sent.
  ///
  /// Examples:
  /// ```dart
  /// final body = Body.fromString('test');
  ///
  /// // First read - OK
  /// final stream1 = body.read();
  ///
  /// // Second read - throws StateError
  /// try {
  ///   final stream2 = body.read(); // ❌ Error!
  /// } catch (e) {
  ///   print(e); // "The 'read' method can only be called once"
  /// }
  ///
  /// // For processing large uploads chunk by chunk:
  /// final uploadStream = request.body.read();
  /// await for (final chunk in uploadStream) {
  ///   // Process chunk by chunk
  ///   await processChunk(chunk);
  /// }
  ///
  /// // With size limit (10 MB):
  /// try {
  ///   final limitedStream = request.body.read(maxLength: 10 * 1024 * 1024);
  ///   await for (final chunk in limitedStream) {
  ///     // Process chunk
  ///   }
  /// } on MaxBodySizeExceeded {
  ///   // Handle oversized body
  /// }
  /// ```
  Stream<Uint8List> read({int? maxLength}) {
    // A known length over maxLength fails before the stream is made. A lazy
    // open then never runs, and consume() cancels a stream the body holds.
    final knownLength = contentLength;
    if (maxLength != null && knownLength != null && knownLength > maxLength) {
      consume();
      throw MaxBodySizeExceeded(maxLength);
    }
    _markRead();
    final stream = _stream ?? _open?.call() ?? Stream.value(bytes!);
    _stream = null;
    _open = null;

    if (maxLength == null) {
      return stream;
    }

    // Wrap stream to track cumulative size.
    return _limitedStream(stream, maxLength);
  }

  /// Marks the body as read, as [read] does, and cancels its stream
  /// without reading it.
  ///
  /// For a body that is not sent, such as one held as [bytes] that an
  /// adapter writes directly, or the body of a response with none. The
  /// cancel lets the producer of the stream release what it holds. A body
  /// built with `open` has no stream until it is read.
  ///
  /// Errors the stream delivers are discarded.
  ///
  /// Throws a [StateError] when the body was already read.
  void consume() {
    _markRead();
    _stream?.listen(null).cancel().ignore();
    _stream = null;
    _open = null;
  }

  void _markRead() {
    if (_isRead) {
      throw StateError(
        "The 'read' method can only be called once on a "
        'Request/Response object.',
      );
    }
    _isRead = true;
  }

  static Stream<Uint8List> _limitedStream(
    Stream<Uint8List> source,
    int maxLength,
  ) async* {
    var totalBytes = 0;
    await for (final chunk in source) {
      totalBytes += chunk.length;
      if (totalBytes > maxLength) {
        // Windows TCP behavior:
        // When you close a socket with unread data in the receive buffer,
        // Windows sends RST instead of FIN. This nukes the connection before
        // send buffer flushes.
        //
        // To avoid this causing missed responses on a client we keep draining
        // the socket, but discard the content, before throwing.
        if (Platform.isWindows) continue;
        break; // other platforms send FIN, so just raise immediately
      } else {
        yield chunk;
      }
    }
    // check again to not throw on success
    if (totalBytes > maxLength) throw MaxBodySizeExceeded(maxLength);
  }
}

/// Members of [Body] for relic_core, not exported from relic_core.dart.
extension BodyInternal on Body {
  /// Types a request body that its adapter handed over untyped.
  ///
  /// The type goes on the instance the adapter built. An adapter may keep
  /// that instance to see whether the body was read, which a typed copy
  /// would hide from it.
  void typeAs(BodyType type) {
    assert(_type == null, 'The body has a type already');
    _type = type;
  }
}

/// Exception thrown when the body size exceeds the maximum allowed length.
class MaxBodySizeExceeded implements Exception {
  /// The maximum allowed body size in bytes.
  final int maxLength;

  /// Creates a new [MaxBodySizeExceeded] exception.
  MaxBodySizeExceeded(this.maxLength);

  @override
  String toString() => 'MaxBodySizeExceeded: Body exceeded $maxLength bytes';
}

/// The UTF-8 bytes of [text].
///
/// An ASCII code unit is its own UTF-8 byte, so the loops copy units up to
/// the first that is not ASCII and the encoder takes over from there. Over
/// ASCII text `utf8.encode` runs 49 instructions a character and the first
/// loop 11, measured in AOT on x64.
///
/// The first loop takes four units a turn with one ASCII test for the four.
/// Every index it uses is below `text.length`, the length of the output as
/// well, so the bounds checks are off. With the checks on, AOT runs the
/// loop slower than one unit a turn.
@pragma('vm:unsafe:no-bounds-checks')
Uint8List _encodeUtf8(String text) {
  final length = text.length;
  final out = Uint8List(length);
  var i = 0;
  for (final end = length - 3; i < end; i += 4) {
    final a = text.codeUnitAt(i);
    final b = text.codeUnitAt(i + 1);
    final c = text.codeUnitAt(i + 2);
    final d = text.codeUnitAt(i + 3);
    if ((a | b | c | d) >= 0x80) break;
    out[i] = a;
    out[i + 1] = b;
    out[i + 2] = c;
    out[i + 3] = d;
  }
  for (; i < length; i++) {
    final unit = text.codeUnitAt(i);
    if (unit >= 0x80) return _encodeUtf8Tail(text, out, i);
    out[i] = unit;
  }
  return out;
}

/// The UTF-8 bytes of [text], given [prefix] holds its first [from] code
/// units, all ASCII.
Uint8List _encodeUtf8Tail(String text, Uint8List prefix, int from) {
  final rest = utf8.encoder.convert(text, from);
  return Uint8List(from + rest.length)
    ..setRange(0, from, prefix)
    ..setRange(from, from + rest.length, rest);
}
