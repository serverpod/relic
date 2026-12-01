import 'dart:collection';
import 'dart:convert';
import 'dart:typed_data';

import '../router/normalized_path.dart';

/// The path and query of a request, as received.
///
/// Bytes first, text on demand. An adapter that parses the request line
/// hands over the bytes with [RequestTarget.fromHead] or
/// [RequestTarget.fromBytes], and nothing decodes until a handler asks. An
/// adapter that already has a [Uri] hands that over with
/// [RequestTarget.fromUri], and the bytes are derived on demand.
///
/// [pathSegments] splits on `/` before percent-decoding, exactly as
/// [Uri.pathSegments] does, so an encoded separator (`%2F`) stays inside
/// its segment. The router relies on that.
final class RequestTarget {
  Uri? _uri;
  Uint8List? _pathBytes;
  Uint8List? _queryBytes;
  bool _queryBytesKnown;
  String? _path;
  String? _query;
  List<String>? _pathSegments;
  Map<String, List<String>>? _queryParametersAll;

  /// The head a target from [RequestTarget.fromHead] sits in, from [_start]
  /// to [_end], with its `?` at [_queryAt], which is [_end] without one.
  final Uint8List? _head;
  final int _start;
  final int _queryAt;
  final int _end;

  /// What the one scan of a target in a head found: the marks in the low
  /// byte, the number of `/` in the path above it. [_splitInHead] adds
  /// [_normalMark] to the marks.
  int _scan;

  RequestTarget._(
    this._uri,
    this._pathBytes,
    this._queryBytes,
    this._queryBytesKnown,
  ) : _head = null,
      _start = 0,
      _queryAt = 0,
      _end = 0,
      _scan = 0;

  RequestTarget._inHead(
    Uint8List head,
    this._start,
    this._queryAt,
    this._end,
    this._scan,
  ) : _head = head,
      _queryBytesKnown = false;

  /// The path and query of [uri].
  ///
  /// Its scheme, authority and fragment are ignored.
  factory RequestTarget.fromUri(Uri uri) =>
      RequestTarget._(uri, null, null, false);

  /// The percent-encoded [path] and [query] bytes of an origin-form target.
  ///
  /// [query] excludes the `?` and is null when the target has none.
  factory RequestTarget.fromBytes(Uint8List path, [Uint8List? query]) =>
      RequestTarget._(null, path, query, true);

  /// The origin-form target that [head] holds from [start] to [end].
  ///
  /// The path runs to the first `?` and the query follows it. The bytes are
  /// read in place and never copied, so [head] must not change afterwards.
  ///
  /// Throws a [RangeError] when [start] and [end] are not a range of
  /// [head].
  factory RequestTarget.fromHead(Uint8List head, int start, int end) {
    RangeError.checkValidRange(start, end, head.length);
    var marks = 0;
    var slashes = 0;
    var queryAt = end;
    var i = start;
    for (; i < end; i++) {
      final byte = head[i];
      // Letters are most of a path, and all of them sort above `?`.
      if (byte > 0x3f) {
        if (byte == 0x5c) marks |= _backslashMark;
      } else if (byte == 0x2f) {
        slashes++;
      } else if (byte == 0x3f) {
        queryAt = i;
        break;
      } else if (byte == 0x25) {
        marks |= _escapeMark;
      } else if (byte == 0x23) {
        marks |= _fragmentMark;
      }
    }
    for (i++; i < end; i++) {
      final byte = head[i];
      if (byte == 0x25) {
        marks |= _queryEscapeMark;
      } else if (byte == 0x23) {
        marks |= _fragmentMark;
      }
    }
    return RequestTarget._inHead(
      head,
      start,
      queryAt,
      end,
      marks | slashes << _slashesShift,
    );
  }

  /// The percent-encoded path bytes.
  ///
  /// A target from [RequestTarget.fromHead] gives a view of the head, and
  /// one from [RequestTarget.fromBytes] the list it was given. Neither is a
  /// copy, so the bytes must not be written.
  Uint8List get pathBytes {
    final head = _head;
    return _pathBytes ??= head == null
        ? ascii.encode(_uri!.path)
        : Uint8List.sublistView(head, _start, _queryAt);
  }

  /// The raw query bytes without `?`, or null when there is no query.
  ///
  /// As with [pathBytes], they are not a copy and must not be written.
  Uint8List? get queryBytes {
    if (!_queryBytesKnown) {
      final head = _head;
      if (head != null) {
        if (_queryAt < _end) {
          _queryBytes = Uint8List.sublistView(head, _queryAt + 1, _end);
        }
      } else {
        final uri = _uri!;
        if (uri.hasQuery) _queryBytes = ascii.encode(uri.query);
      }
      _queryBytesKnown = true;
    }
    return _queryBytes;
  }

  /// The percent-encoded path text.
  ///
  /// From bytes it is as received, dot segments included. From a Uri it is
  /// [Uri.path], normalized.
  String get path {
    final head = _head;
    return _path ??=
        _uri?.path ??
        (head == null
            ? String.fromCharCodes(_pathBytes!)
            : String.fromCharCodes(head, _start, _queryAt));
  }

  /// The raw query text without `?`, empty when there is none.
  String get query {
    final head = _head;
    return _query ??=
        _uri?.query ??
        (head == null
            ? (_queryBytes == null ? '' : String.fromCharCodes(_queryBytes!))
            : (_queryAt < _end
                  ? String.fromCharCodes(head, _queryAt + 1, _end)
                  : ''));
  }

  bool get _hasQuery =>
      _uri?.hasQuery ?? (_head == null ? _queryBytes != null : _queryAt < _end);

  /// The decoded path segments.
  ///
  /// Throws [FormatException] for a segment that does not decode.
  List<String> get pathSegments => _pathSegments ??=
      _uri?.pathSegments ?? (_head == null ? _splitPath(path) : _splitInHead());

  /// Splits [path] as [Uri.pathSegments] does: a leading `/` dropped, no
  /// segment for what is then empty, the rest split on `/`.
  ///
  /// A path with an escape or a backslash, which [Uri] takes as a
  /// separator, goes through [Uri] so both origins decode alike. [Uri]
  /// removes dot segments. A path split here keeps them for the router's
  /// [NormalizedPath] to remove.
  static List<String> _splitPath(String path) {
    if (path.contains('%') || path.contains(r'\')) {
      return Uri(path: path).pathSegments;
    }
    return _splitPlain(path);
  }

  /// [_splitPath] for a path without an escape or a backslash.
  static List<String> _splitPlain(String path) {
    final from = path.isNotEmpty && path.codeUnitAt(0) == 0x2f ? 1 : 0;
    if (from == path.length) return const [];
    return UnmodifiableListView(path.substring(from).split('/'));
  }

  /// [_splitPath] for a target in a head, straight from its bytes when the
  /// scan found no escape and no backslash in the path.
  ///
  /// Sets [_normalMark] when it split the bytes itself and no segment is
  /// empty, `.` or `..`.
  List<String> _splitInHead() {
    if (_scan & (_escapeMark | _backslashMark) != 0) return _splitPath(path);
    final head = _head!;
    final leading = _start < _queryAt && head[_start] == 0x2f ? 1 : 0;
    var from = _start + leading;
    if (from == _queryAt) {
      _scan |= _normalMark;
      return const [];
    }
    final count = (_scan >> _slashesShift) - leading + 1;
    final segments = List<String>.filled(count, '');
    var normal = true;
    var index = 0;
    for (var i = from; i <= _queryAt; i++) {
      if (i < _queryAt && head[i] != 0x2f) continue;
      final length = i - from;
      if (length == 0 ||
          (length <= 2 &&
              head[from] == 0x2e &&
              (length == 1 || head[from + 1] == 0x2e))) {
        normal = false;
      }
      segments[index++] = String.fromCharCodes(head, from, i);
      from = i + 1;
    }
    assert(index == count);
    if (normal) _scan |= _normalMark;
    return UnmodifiableListView(segments);
  }

  /// The decoded query parameters.
  ///
  /// Throws [FormatException] for a parameter that does not decode.
  Map<String, List<String>> get queryParametersAll => _queryParametersAll ??=
      _uri?.queryParametersAll ??
      (_hasQuery ? Uri(query: query).queryParametersAll : const {});

  /// Decodes the segments and parameters now.
  ///
  /// Throws [FormatException] for a target that does not decode, so an
  /// adapter can answer 400 before a handler runs. From bytes, a query
  /// without an escape is left for a handler that asks, since it cannot
  /// fail.
  void validate() {
    if (_uri != null) {
      pathSegments;
      queryParametersAll;
      return;
    }
    if (_head != null) {
      if (_scan & _fragmentMark != 0) {
        throw FormatException('A request target has no fragment', originForm);
      }
      pathSegments;
      if (_scan & _queryEscapeMark != 0) queryParametersAll;
      return;
    }
    // One pass over the bytes answers what the checks below ask.
    final pathMarks = _marks(_pathBytes!);
    final queryBytes = _queryBytes;
    final queryMarks = queryBytes == null ? 0 : _marks(queryBytes);
    if ((pathMarks | queryMarks) & _fragmentMark != 0) {
      throw FormatException('A request target has no fragment', originForm);
    }
    _pathSegments ??= pathMarks & (_escapeMark | _backslashMark) == 0
        ? _splitPlain(path)
        : _splitPath(path);
    if (queryMarks & _escapeMark != 0) queryParametersAll;
  }

  static const _fragmentMark = 1;
  static const _escapeMark = 2;
  static const _backslashMark = 4;

  /// A `%` in the query of a target in a head.
  static const _queryEscapeMark = 8;

  /// The segments of a target in a head were split straight from its bytes
  /// and none of them is empty, `.` or `..`.
  static const _normalMark = 16;
  static const _slashesShift = 8;

  /// Which of `#`, `%` and `\` [bytes] holds, as marks.
  static int _marks(Uint8List bytes) {
    var marks = 0;
    for (var i = 0; i < bytes.length; i++) {
      final b = bytes[i];
      if (b == 0x23) {
        marks |= _fragmentMark;
      } else if (b == 0x25) {
        marks |= _escapeMark;
      } else if (b == 0x5c) {
        marks |= _backslashMark;
      }
    }
    return marks;
  }

  /// The encoded path, then `?` and the query when there is one.
  String get originForm => _hasQuery ? '$path?$query' : path;

  /// An absolute URL for this target under [scheme] and [authority].
  Uri toUri({required String scheme, required String authority}) =>
      Uri.parse('$scheme://$authority$originForm');

  @override
  String toString() => originForm;
}

/// The routing path of a target, not exported from relic_core.dart.
extension RequestTargetInternal on RequestTarget {
  /// The path the router looks up: [RequestTarget.pathSegments] without
  /// empty and `.` segments and with `..` resolved.
  ///
  /// Throws [FormatException] for a segment that does not decode.
  NormalizedPath get normalizedPath {
    final segments = pathSegments;
    return _scan & RequestTarget._normalMark != 0
        ? NormalizedPathInternal.fromNormalSegments(segments)
        : NormalizedPathInternal.fromPathSegments(segments);
  }
}
