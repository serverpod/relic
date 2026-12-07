import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;

import 'package:relic_core/relic_core.dart';
import 'cache_busting_config.dart';
import 'extension/datetime_extension.dart';

/// The default resolver for MIME types based on file extensions.
final _defaultMimeTypeResolver = MimeTypeResolver();

/// Cached file information including MIME type, file stats, and ETag.
class FileInfo {
  final File file;
  final MimeType? mimeType;
  final FileStat stat;
  final String etag;

  bool isStale(FileStat freshStat) {
    return stat.size != freshStat.size ||
        stat.changed.isBefore(freshStat.changed);
  }

  const FileInfo(this.file, this.mimeType, this.stat, this.etag);
}

typedef CacheControlFactory =
    CacheControlHeader? Function(Request req, FileInfo fileInfo);

/// LRU cache for file information to avoid repeated file system operations.
final _fileInfoCache = LruCache<String, FileInfo>(10000);

/// Public accessor for retrieving [FileInfo] for a given [file].
///
/// Uses the same logic as the internal cache/population used by the static
/// file handler and respects MIME type detection.
Future<FileInfo> getStaticFileInfo(
  File file, {
  MimeTypeResolver? mimeResolver,
}) async => _getFileInfo(file, mimeResolver ?? _defaultMimeTypeResolver);

/// A [HandlerObject] that serves static files from a directory or a single file.
///
/// When serving from a directory, files are served with appropriate headers including
/// ETag, Last-Modified, and Cache-Control. The handler supports:
/// - Conditional requests (If-None-Match, If-Modified-Since, If-Range (for range request))
/// - Range requests for partial content (multi-range is supported, but ranges are not coalesced)
/// - Proper MIME type detection (from magic-bytes prefixes, or file extension)
///
/// A Range header that does not parse, or that names a unit other than bytes,
/// is treated as absent (RFC 9110 14.2). So is an If-Modified-Since header that
/// is not a date. An If-None-Match header that does not parse matches no ETag,
/// and If-Modified-Since is ignored beside it (RFC 9110 13.1.3). An If-Range
/// header that does not parse cannot match, so the whole file is served (RFC
/// 9110 13.1.5).
///
/// When serving a directory:
/// - If the requested path doesn't correspond to a file, the [defaultHandler] is called.
/// - If no [defaultHandler] is provided, a 404 Not Found response is returned.
/// - Directory listings are not supported for security reasons.
///
/// The handler requires the request method to be either GET, or HEAD.
/// Otherwise, a 405 Method Not Allowed response is returned with an
/// appropriate Allow header.
///
/// The [mimeResolver] can be provided to customize MIME type detection.
/// The [cacheControl] header can be customized using [cacheControl] callback.
///
/// If [cacheBustingConfig] is provided, the handler will strip cache-busting
/// hashes from the URL path before looking up the file.
/// See [CacheBustingConfig] for details.
///
/// ---
///
/// ### Examples
///
/// ```dart
///   // Basic directory, 1 day cache
///   StaticHandler.directory(
///     Directory('static'),
///     cacheControl: (_, __) => CacheControlHeader(maxAge: 86400),
///   );
///
///   // Long term/immutable + cache busting
///   final staticDir = Directory('static');
///   final buster = CacheBustingConfig(
///     mountPrefix: '/static',
///     fileSystemRoot: staticDir,
///   );
///   StaticHandler.directory(
///     staticDir,
///     cacheControl: (_, __) => CacheControlHeader(
///       maxAge: 31536000,
///       publicCache: true,
///       immutable: true,
///     ),
///     cacheBustingConfig: buster,
///   );
///
///   // Single file, 1 day cache
///   StaticHandler.file(
///     File('assets/favicon.ico'),
///     cacheControl: (_, __) => CacheControlHeader(maxAge: 86400),
///   );
/// ```
///
/// ## Security Features
///
/// The handler includes built-in security protections:
/// - **Path traversal protection**: Prevents access to files outside the directory
/// - **Symbolic link handling**: Safely resolves symlinks within the allowed directory
///
/// These protections are automatically applied and cannot be disabled.
///
/// They confine serving to the directory. They do not filter what within it is
/// served. There is no hidden file rule, so a dot file such as `.env`, or the
/// contents of `.git`, is served like any other. Point the handler at a
/// directory of public assets rather than at a project or build root.
class StaticHandler extends HandlerObject {
  final FileSystemEntity entity;
  final Handler? defaultHandler;
  final MimeTypeResolver? mimeResolver;
  final CacheControlFactory cacheControl;
  final CacheBustingConfig? cacheBustingConfig;
  final Future<void>? _indexFuture;

  @override
  void injectIn(RelicRouter router) {
    final path = entity is Directory ? '/**' : '/';
    router.anyOf({Method.get, Method.head}, path, call);
  }

  const StaticHandler._(
    this.entity, {
    this.defaultHandler,
    this.mimeResolver,
    required this.cacheControl,
    this.cacheBustingConfig,
    Future<void>? indexFuture,
  }) : _indexFuture = indexFuture;

  /// Creates a [StaticHandler] for serving files from a [Directory].
  factory StaticHandler.directory(
    Directory directory, {
    Handler? defaultHandler,
    MimeTypeResolver? mimeResolver,
    required CacheControlFactory cacheControl,
    CacheBustingConfig? cacheBustingConfig,
  }) {
    if (!directory.existsSync()) {
      throw ArgumentError('Directory "${directory.path}" does not exist');
    }
    return StaticHandler._(
      directory,
      defaultHandler: defaultHandler,
      mimeResolver: mimeResolver,
      cacheControl: cacheControl,
      cacheBustingConfig: cacheBustingConfig,
      indexFuture: cacheBustingConfig?.indexAssets(),
    );
  }

  /// Creates a [StaticHandler] for serving a single [File].
  ///
  /// Note: Cache busting is not supported for single file handlers as the file
  /// is directly specified and URL-to-file mapping is handled by the router.
  /// For cache-busted URLs with single files, use query parameters or router
  /// path parameters instead.
  factory StaticHandler.file(
    File file, {
    MimeTypeResolver? mimeResolver,
    required CacheControlFactory cacheControl,
  }) {
    if (!file.existsSync()) {
      throw ArgumentError('File "${file.path}" does not exist');
    }
    return StaticHandler._(
      file,
      mimeResolver: mimeResolver,
      cacheControl: cacheControl,
    );
  }

  @override
  FutureOr<Result> call(Request req) async {
    final indexFuture = _indexFuture;
    if (indexFuture != null) await indexFuture;

    return switch (entity) {
      Directory() => _handleDirectory(req, entity as Directory),
      File() => _handleFile(req, entity as File),
      // coverage: ignore-line
      _ => throw StateError('Unsupported entity type: ${entity.runtimeType}'),
    };
  }

  Future<Result> _handleDirectory(Request req, Directory directory) async {
    final resolvedRootPath = directory.resolveSymbolicLinksSync();
    final fallbackHandler =
        defaultHandler ?? respondWith((_) => Response.notFound());

    final resolveFilePath = switch (cacheBustingConfig) {
      null =>
        (String resolvedRootPath, List<String> requestSegments) =>
            p.joinAll([resolvedRootPath, ...requestSegments]),
      final cfg => (String resolvedRootPath, List<String> requestSegments) {
        if (requestSegments.isEmpty) {
          return resolvedRootPath;
        }

        final fileName = cfg.tryStripHashFromFilename(requestSegments.last);
        return p.joinAll([
          resolvedRootPath,
          ...requestSegments.sublist(0, requestSegments.length - 1),
          fileName,
        ]);
      },
    };

    final filePath = resolveFilePath(
      resolvedRootPath,
      req.remainingPath.segments,
    );

    // Ensure file exists and is not a directory
    final entityType = FileSystemEntity.typeSync(filePath, followLinks: false);
    if (entityType == FileSystemEntityType.notFound ||
        entityType == FileSystemEntityType.directory) {
      return fallbackHandler(req);
    }

    // Security check for symbolic links: ensure resolved path stays within root directory
    var file = File(filePath);
    final resolvedFilePath = file.resolveSymbolicLinksSync();
    if (!p.isWithin(resolvedRootPath, resolvedFilePath)) {
      return fallbackHandler(req);
    }
    file = File(resolvedFilePath);

    return await _serveFile(
      file,
      mimeResolver ?? _defaultMimeTypeResolver,
      cacheControl,
      req,
    );
  }

  Future<Result> _handleFile(Request req, File file) async {
    return await _serveFile(
      file,
      mimeResolver ?? _defaultMimeTypeResolver,
      cacheControl,
      req,
    );
  }
}

/// Serves a file with full HTTP semantics including conditional requests and ranges.
Future<Response> _serveFile(
  File file,
  MimeTypeResolver mimeResolver,
  CacheControlFactory cacheControl,
  Request req,
) async {
  // Validate HTTP method
  final method = req.method;
  if (!_isMethodAllowed(method)) return _methodNotAllowedResponse();

  // Get or update cached file information
  final fileInfo = await _getFileInfo(file, mimeResolver);
  final headers = _buildBaseHeaders(fileInfo, cacheControl(req, fileInfo));

  // Handle conditional requests
  final conditionalResponse = _checkConditionalHeaders(req, fileInfo, headers);
  if (conditionalResponse != null) return conditionalResponse;

  // Handle range requests
  final rangeHeader = req.headers.tryGet(Headers.range);
  if (rangeHeader != null && _isBytesUnit(rangeHeader.unit)) {
    return await _handleRangeRequest(req, fileInfo, headers, rangeHeader);
  }

  // Serve full file
  return _serveFullFile(fileInfo, headers);
}

/// Whether [unit] is the bytes range unit, in any case (RFC 9110 14.1).
bool _isBytesUnit(String unit) =>
    unit == 'bytes' || unit.toLowerCase() == 'bytes';

/// Checks if the HTTP method is allowed for file serving.
bool _isMethodAllowed(Method method) {
  return method == Method.get || method == Method.head;
}

/// Returns a 405 Method Not Allowed response.
Response _methodNotAllowedResponse() {
  return Response(
    HttpStatus.methodNotAllowed,
    headers: Headers.build((mh) => mh.allow = {Method.get, Method.head}),
  );
}

/// Gets file information from cache or creates new cache entry.
Future<FileInfo> _getFileInfo(File file, MimeTypeResolver mimeResolver) async {
  final cachedInfo = _fileInfoCache[file.path];

  final stat = await file.stat();

  // Check if cache is valid
  if (cachedInfo != null && !cachedInfo.isStale(stat)) return cachedInfo;

  // Generate new file info
  final (etag, mimeType) = await Isolate.run(
    () => (_generateETag(file), _detectMimeType(file, mimeResolver)).wait,
  );

  final fileInfo = FileInfo(file, mimeType, stat, etag);
  _fileInfoCache[file.path] = fileInfo;
  return fileInfo;
}

/// Generates an ETag for the file using SHA-1 hash.
Future<String> _generateETag(File file) async {
  final hash = await sha1.bind(file.openRead()).last;
  return hash.toString();
}

/// Detects MIME type using file path and content magic numbers.
Future<MimeType?> _detectMimeType(
  File file,
  MimeTypeResolver mimeResolver,
) async {
  final headerBytes = await file
      .openRead(0, mimeResolver.magicNumbersMaxLength)
      .cast<Uint8List>()
      .firstOrNull;

  final mimeString = mimeResolver.lookup(file.path, headerBytes: headerBytes);
  return mimeString != null ? MimeType.parse(mimeString) : null;
}

/// Builds base response headers common to all responses.
Headers _buildBaseHeaders(FileInfo fileInfo, CacheControlHeader? cacheControl) {
  return Headers.build(
    (mh) => mh
      ..acceptRanges = AcceptRangesHeader.bytes()
      ..etag = ETagHeader(value: fileInfo.etag)
      ..lastModified = fileInfo.stat.modified
      ..cacheControl = cacheControl,
  );
}

/// Checks conditional request headers and returns 304 response if appropriate.
Response? _checkConditionalHeaders(
  Request req,
  FileInfo fileInfo,
  Headers headers,
) {
  // Handle If-None-Match
  final ifNoneMatch = req.headers.tryGet(Headers.ifNoneMatch);
  if (ifNoneMatch != null) {
    if (ifNoneMatch.isWildcard) return Response.notModified(headers: headers);
    for (final etag in ifNoneMatch.etags) {
      if (etag.value == fileInfo.etag) {
        return Response.notModified(headers: headers);
      }
    }
    return null;
  }
  // An If-None-Match that does not parse still rules out If-Modified-Since
  // (RFC 9110 13.1.3).
  if (req.headers.contains(HeaderName.ifNoneMatch)) return null;

  // Handle If-Modified-Since
  final ifModifiedSince = req.headers.tryGet(Headers.ifModifiedSince);
  if (ifModifiedSince != null &&
      !ifModifiedSince.isBefore(fileInfo.stat.modified.toSecondResolution)) {
    return Response.notModified(headers: headers);
  }

  return null;
}

/// Handles HTTP range requests for partial content.
Future<Response> _handleRangeRequest(
  Request req,
  FileInfo fileInfo,
  Headers headers,
  RangeHeader rangeHeader,
) async {
  // Check If-Range header
  if (!_isRangeRequestValid(req, fileInfo)) {
    return _serveFullFile(fileInfo, headers);
  }

  final ranges = rangeHeader.ranges;
  if (ranges.length > _maxRanges) {
    return _rangeNotSatisfiable(fileInfo, headers);
  }

  // A range that selects no bytes is unsatisfiable, and the request is
  // satisfiable when any of its ranges is (RFC 9110 14.1.1).
  final size = fileInfo.stat.size;
  final bounds = [
    for (final range in ranges) _calculateRangeBounds(range, size),
  ]..removeWhere((bounds) => bounds.$1 == bounds.$2);
  return switch (bounds) {
    [] => _rangeNotSatisfiable(fileInfo, headers),
    [final only] => _serveSingleRange(fileInfo, headers, only),
    _ => _serveMultipleRanges(fileInfo, headers, bounds),
  };
}

/// A 416 response whose Content-Range gives the size of the file (RFC 9110
/// 15.5.17).
Response _rangeNotSatisfiable(FileInfo fileInfo, Headers headers) => Response(
  HttpStatus.requestedRangeNotSatisfiable,
  headers: headers.transform(
    (mh) => mh.contentRange = ContentRangeHeader(size: fileInfo.stat.size),
  ),
);

/// The greatest number of ranges honoured in a single multipart response.
///
/// Real clients ask for a handful at most: a browser seeking in a video sends
/// one, and a document viewer a few. The limit exists so the count cannot be
/// used to amplify a request.
const _maxRanges = 16;

/// Validates If-Range header for range requests.
bool _isRangeRequestValid(Request req, FileInfo fileInfo) {
  final IfRangeHeader? ifRange;
  try {
    ifRange = req.headers.ifRange;
  } on InvalidHeaderException {
    return false;
  }
  if (ifRange == null) return true;

  // Check ETag match. A weak validator cannot satisfy a range request
  // (RFC 9110 13.1.5): treat it as a no-match so the full file is served.
  final etag = ifRange.etag;
  if (etag != null) return !etag.isWeak && etag.value == fileInfo.etag;

  // Check Last-Modified match. The match is exact (RFC 9110 13.1.5).
  final lastModified = ifRange.lastModified;
  if (lastModified != null) {
    return lastModified.toSecondResolution.isAtSameMomentAs(
      fileInfo.stat.modified.toSecondResolution,
    );
  }

  // Unreachable, ifRange parser would throw on first access
  assert(false, 'Invalid If-Range header');
  return false;
}

/// Serves the complete file without ranges.
Response _serveFullFile(FileInfo fileInfo, Headers headers) {
  return Response.ok(headers: headers, body: _createFileBody(fileInfo));
}

/// Serves the bytes of [bounds], from its start up to but not including its
/// end.
Response _serveSingleRange(
  FileInfo fileInfo,
  Headers headers,
  (int start, int end) bounds,
) {
  final (start, end) = bounds;
  return Response(
    HttpStatus.partialContent,
    headers: headers.transform(
      (mh) => mh
        ..contentRange = ContentRangeHeader(
          start: start,
          end: end - 1,
          size: fileInfo.stat.size,
        ),
    ),
    body: _createRangeBody(fileInfo, start, end),
  );
}

/// Serves multiple ranges as multipart response.
///
/// Sections are produced as the body is consumed, so only the chunk in flight
/// is held in memory rather than the whole response.
Response _serveMultipleRanges(
  FileInfo fileInfo,
  Headers headers,
  List<(int start, int end)> bounds,
) {
  final boundary = 'RelicMultipartBoundary-${_boundaryToken()}';
  final footer = utf8.encode('\r\n--$boundary--\r\n');
  var totalLength = footer.length;
  for (final (start, end) in bounds) {
    totalLength +=
        _multipartSectionHeader(fileInfo, boundary, start, end).length +
        (end - start);
  }

  return Response(
    HttpStatus.partialContent,
    headers: headers,
    body: Body(
      open: () => _multipartSections(fileInfo, boundary, bounds, footer),
      contentLength: totalLength,
      bodyType: BodyType(
        mimeType: MimeType.multipartByteranges,
        parameters: {'boundary': boundary},
      ),
    ),
  );
}

/// Generates the random part of a multipart boundary.
///
/// A boundary delimits attacker-influenced bytes, so it is drawn from a
/// cryptographic generator over a space wide enough that it can neither
/// repeat across responses nor be guessed from earlier ones.
String _boundaryToken() {
  final random = Random.secure();
  return List.generate(
    4,
    (_) => random.nextInt(1 << 16).toRadixString(16).padLeft(4, '0'),
  ).join();
}

/// Emits the multipart sections for [bounds], reading each range from disk
/// only when the consumer asks for it.
Stream<Uint8List> _multipartSections(
  FileInfo fileInfo,
  String boundary,
  List<(int start, int end)> bounds,
  Uint8List footer,
) async* {
  for (final (start, end) in bounds) {
    yield _multipartSectionHeader(fileInfo, boundary, start, end);
    yield* fileInfo.file.openRead(start, end).cast<Uint8List>();
  }
  yield footer;
}

/// Builds the header bytes introducing one multipart section.
Uint8List _multipartSectionHeader(
  FileInfo fileInfo,
  String boundary,
  int start,
  int end,
) {
  final mimeType = fileInfo.mimeType ?? MimeType.octetStream;
  return utf8.encode(
    '\r\n--$boundary\r\n'
    'Content-Type: ${mimeType.toHeaderValue()}\r\n'
    'Content-Range: bytes $start-${end - 1}/${fileInfo.stat.size}\r\n\r\n',
  );
}

/// Calculates actual start and end positions for a range.
/// Returns the original range bounds (not clamped to file size) for Content-Range headers,
/// but file.openRead() will naturally clamp the actual reading.
(int start, int end) _calculateRangeBounds(Range range, int fileSize) {
  int start;
  int end;
  if (range.start != null) {
    start = range.start!;
    final last = range.end;
    end = last == null || last >= fileSize ? fileSize : last + 1;
  } else {
    start = fileSize - (range.end ?? 0);
    end = fileSize;
  }
  // Ensure start is within bounds
  start = start.clamp(0, fileSize);
  end = end.clamp(start, fileSize);
  return (start, end);
}

/// Creates a Body for the full file.
Body _createFileBody(FileInfo fileInfo) {
  return Body(
    open: () => fileInfo.file.openRead().cast(),
    contentLength: fileInfo.stat.size,
    bodyType: _fileBodyType(fileInfo),
  );
}

/// Creates a Body for a specific range of the file.
Body _createRangeBody(FileInfo fileInfo, int start, int end) {
  return Body(
    open: () => fileInfo.file.openRead(start, end).cast(),
    contentLength: end - start,
    bodyType: _fileBodyType(fileInfo),
  );
}

/// The type of a file body: its MIME type, utf-8 for a text type.
BodyType _fileBodyType(FileInfo fileInfo) {
  final mimeType = fileInfo.mimeType ?? MimeType.octetStream;
  return BodyType(mimeType: mimeType, encoding: mimeType.isText ? utf8 : null);
}

extension<T> on Stream<T> {
  Future<T?> get firstOrNull async {
    await for (final value in this) {
      return value;
    }
    return null;
  }
}
