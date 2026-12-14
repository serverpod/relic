import 'dart:typed_data';

import '../../../../relic_core.dart';
import '../primitives/byte_fields.dart';
import '../primitives/byte_scanner.dart' show latin1Bytes;

/// A class representing the HTTP Cache-Control header.
///
/// This class manages cache directives like `no-cache`, `no-store`, `max-age`,
/// `must-revalidate`, etc. It supports parsing header values and generating
/// the appropriate header string.
final class CacheControlHeader {
  static const codec = HeaderCodec.fields(_parseLenient, __encode);
  static List<String> __encode(CacheControlHeader value) => [value._encode()];
  // Cache-Control directive constants
  static const String _noCacheDirective = 'no-cache';
  static const String _noStoreDirective = 'no-store';
  static const String _mustRevalidateDirective = 'must-revalidate';
  static const String _proxyRevalidateDirective = 'proxy-revalidate';
  static const String _noTransformDirective = 'no-transform';
  static const String _onlyIfCachedDirective = 'only-if-cached';
  static const String _immutableDirective = 'immutable';
  static const String _mustUnderstandDirective = 'must-understand';
  static const String _publicDirective = 'public';
  static const String _privateDirective = 'private';
  static const String _maxAgeDirective = 'max-age';
  static const String _staleWhileRevalidateDirective = 'stale-while-revalidate';
  static const String _sMaxAgeDirective = 's-maxage';
  static const String _staleIfErrorDirective = 'stale-if-error';
  static const String _maxStaleDirective = 'max-stale';
  static const String _minFreshDirective = 'min-fresh';

  static const Iterable<String> _validDirectives = [
    _noCacheDirective,
    _noStoreDirective,
    _mustRevalidateDirective,
    _proxyRevalidateDirective,
    _noTransformDirective,
    _onlyIfCachedDirective,
    _immutableDirective,
    _mustUnderstandDirective,
    _publicDirective,
    _privateDirective,
    _maxAgeDirective,
    _staleWhileRevalidateDirective,
    _sMaxAgeDirective,
    _staleIfErrorDirective,
    _maxStaleDirective,
    _minFreshDirective,
  ];

  /// Specifies that the response should not be cached.
  final bool noCache;

  /// Specifies that the cache should not store the response.
  final bool noStore;

  /// Specifies the maximum amount of time (in seconds) a resource is considered fresh.
  final int? maxAge;

  /// Specifies the maximum amount of time (in seconds) a stale resource can be used.
  final int? staleWhileRevalidate;

  /// Specifies whether the cache can be shared by different users (public caching).
  final bool? publicCache;

  /// Specifies that the resource is only for private use (specific to a single user).
  final bool? privateCache;

  /// Specifies that the response must be revalidated with the origin server before use.
  final bool mustRevalidate;

  /// Specifies that the shared cache must revalidate with the origin server before use.
  final bool proxyRevalidate;

  /// Specifies the maximum amount of time (in seconds) a resource is considered fresh for shared caches.
  final int? sMaxAge;

  /// Indicates that the response is allowed to be transformed by intermediaries.
  final bool noTransform;

  /// Indicates that the response should only be returned from cache and not fetch from origin.
  final bool onlyIfCached;

  /// Specifies the maximum amount of time (in seconds) a stale resource can be used while the cache is being refreshed.
  final int? staleIfError;

  /// Specifies the maximum amount of time (in seconds) a stale resource can be used.
  final int? maxStale;

  /// Specifies the minimum amount of time (in seconds) a resource is considered fresh.
  final int? minFresh;

  /// Indicates that the response is immutable.
  final bool immutable;

  /// Indicates that the response must be understood by the cache.
  final bool mustUnderstand;

  /// Constructs a [CacheControlHeader] instance with the specified directives.
  CacheControlHeader({
    this.noCache = false,
    this.noStore = false,
    this.maxAge,
    this.staleWhileRevalidate,
    this.publicCache,
    this.privateCache,
    this.mustRevalidate = false,
    this.proxyRevalidate = false,
    this.sMaxAge,
    this.noTransform = false,
    this.onlyIfCached = false,
    this.staleIfError,
    this.maxStale,
    this.minFresh,
    this.immutable = false,
    this.mustUnderstand = false,
  }) {
    if (publicCache == true && privateCache == true) {
      throw const FormatException('Must be either public or private');
    }
  }

  static final Set<String> _validDirectiveSet = _validDirectives.toSet();

  /// Parses a `delta-seconds` directive value (`1*DIGIT`, RFC 9111 1.2.2).
  ///
  /// A malformed value returns `null` so the directive is ignored (RFC 9111
  /// 5.2), or throws a [FormatException] when [strict].
  static int? _delta(String name, String? raw, {required bool strict}) {
    if (raw == null || raw.isEmpty) {
      if (strict) {
        throw FormatException(
          'Missing delta-seconds value for Cache-Control directive "$name"',
        );
      }
      return null;
    }
    final n = int.tryParse(raw);
    if (n == null || n < 0) {
      if (strict) {
        throw FormatException(
          'Invalid delta-seconds value "$raw" for Cache-Control directive '
          '"$name"',
        );
      }
      return null;
    }
    return n;
  }

  /// Parses the Cache-Control header value and returns a [CacheControlHeader] instance.
  ///
  /// This method splits the header value by commas, trims each directive, and processes
  /// common cache directives like `no-cache`, `no-store`, `max-age`, etc.
  ///
  /// Unrecognized directives and malformed values are ignored (RFC 9111 5.2);
  /// use [parseStrict] to reject them instead.
  factory CacheControlHeader.parse(Iterable<String> values) =>
      CacheControlHeader._parseFields([
        for (final value in values) latin1Bytes(value),
      ], strict: false);

  /// Like [parse], but throws a [FormatException] for an unrecognized
  /// directive or a malformed delta-seconds value instead of ignoring it.
  ///
  /// Intended for values under the sender's own control, such as server
  /// configuration, where a typo should fail fast.
  factory CacheControlHeader.parseStrict(Iterable<String> values) =>
      CacheControlHeader._parseFields([
        for (final value in values) latin1Bytes(value),
      ], strict: true);

  /// The directives in [fields], split on every comma when a `quoted-string`
  /// is malformed.
  static List<Uint8List> _splitDirectives(List<Uint8List> fields) {
    try {
      return splitFieldsQuoted(fields);
    } on FormatException {
      return splitFieldsUnique(fields);
    }
  }

  /// [parse] over the wire bytes of every field.
  static CacheControlHeader _parseLenient(List<Uint8List> fields) =>
      CacheControlHeader._parseFields(fields, strict: false);

  factory CacheControlHeader._parseFields(
    List<Uint8List> fields, {
    required bool strict,
  }) {
    final directives = _splitDirectives(fields);

    if (directives.isEmpty) {
      throw const FormatException('Directives cannot be empty');
    }

    bool noCache = false;
    bool noStore = false;
    bool mustRevalidate = false;
    bool proxyRevalidate = false;
    bool noTransform = false;
    bool onlyIfCached = false;
    bool immutable = false;
    bool mustUnderstand = false;
    bool publicCache = false;
    bool privateCache = false;
    int? maxAge;
    int? staleWhileRevalidate;
    int? sMaxAge;
    int? staleIfError;
    int? maxStale;
    int? minFresh;

    for (final directive in directives) {
      // Directive names are matched exactly (so `max-age-extended` is not
      // mistaken for `max-age`) and case-insensitively (RFC 9111 5.2). The
      // optional `="..."` argument is split off here; `no-cache`/`private`
      // are recognized even when carrying a field-list.
      final eq = indexOfByte(directive, 0x3D);
      final name = lowerTextOf(
        trimmed(directive, 0, eq < 0 ? directive.length : eq),
      );
      final rawValue = eq < 0
          ? null
          : textOf(trimmed(directive, eq + 1, directive.length));

      // RFC 9111 5.2: a recipient MUST ignore cache directives it does not
      // recognize (the directive set is extensible), rather than rejecting the
      // whole header. Exact-name matching still keeps `max-age-extended` from
      // being mistaken for `max-age`. Strict parsing rejects them instead.
      if (!_validDirectiveSet.contains(name)) {
        if (strict) {
          throw FormatException(
            'Unrecognized Cache-Control directive: "$name"',
          );
        }
        continue;
      }

      switch (name) {
        case _noCacheDirective:
          noCache = true;
        case _noStoreDirective:
          noStore = true;
        case _mustRevalidateDirective:
          mustRevalidate = true;
        case _proxyRevalidateDirective:
          proxyRevalidate = true;
        case _noTransformDirective:
          noTransform = true;
        case _onlyIfCachedDirective:
          onlyIfCached = true;
        case _immutableDirective:
          immutable = true;
        case _mustUnderstandDirective:
          mustUnderstand = true;
        case _publicDirective:
          publicCache = true;
        case _privateDirective:
          privateCache = true;
        case _maxAgeDirective:
          maxAge = _delta(name, rawValue, strict: strict);
        case _staleWhileRevalidateDirective:
          staleWhileRevalidate = _delta(name, rawValue, strict: strict);
        case _sMaxAgeDirective:
          sMaxAge = _delta(name, rawValue, strict: strict);
        case _staleIfErrorDirective:
          staleIfError = _delta(name, rawValue, strict: strict);
        case _maxStaleDirective:
          maxStale = _delta(name, rawValue, strict: strict);
        case _minFreshDirective:
          minFresh = _delta(name, rawValue, strict: strict);
      }
    }

    if (publicCache && privateCache) {
      throw const FormatException('Cannot be both public and private');
    }

    return CacheControlHeader(
      noCache: noCache,
      noStore: noStore,
      mustRevalidate: mustRevalidate,
      proxyRevalidate: proxyRevalidate,
      noTransform: noTransform,
      onlyIfCached: onlyIfCached,
      maxAge: maxAge,
      staleWhileRevalidate: staleWhileRevalidate,
      sMaxAge: sMaxAge,
      publicCache: publicCache,
      privateCache: privateCache,
      staleIfError: staleIfError,
      maxStale: maxStale,
      minFresh: minFresh,
      immutable: immutable,
      mustUnderstand: mustUnderstand,
    );
  }

  /// The header value, which lists the directives that are set in a fixed
  /// order with `, ` between them.
  ///
  /// The directives go as bytes into [_scratch] and become a string in one
  /// step. A list of directive strings and a join ran 3,178 instructions
  /// for `private, max-age=60` where this runs 650, measured in AOT on
  /// x64. One flag alone costs the same either way, with the writers
  /// inlined.
  String _encode() {
    final out = _scratch;
    var end = 0;
    end = _writeFlag(out, end, noCache, _noCacheDirective);
    end = _writeFlag(out, end, noStore, _noStoreDirective);
    end = _writeFlag(out, end, mustRevalidate, _mustRevalidateDirective);
    end = _writeFlag(out, end, proxyRevalidate, _proxyRevalidateDirective);
    end = _writeFlag(out, end, noTransform, _noTransformDirective);
    end = _writeFlag(out, end, onlyIfCached, _onlyIfCachedDirective);
    end = _writeFlag(out, end, immutable, _immutableDirective);
    end = _writeFlag(out, end, mustUnderstand, _mustUnderstandDirective);
    end = _writeFlag(out, end, publicCache == true, _publicDirective);
    end = _writeFlag(out, end, privateCache == true, _privateDirective);
    end = _writeSeconds(out, end, maxAge, _maxAgeDirective);
    end = _writeSeconds(
      out,
      end,
      staleWhileRevalidate,
      _staleWhileRevalidateDirective,
    );
    end = _writeSeconds(out, end, sMaxAge, _sMaxAgeDirective);
    end = _writeSeconds(out, end, staleIfError, _staleIfErrorDirective);
    end = _writeSeconds(out, end, maxStale, _maxStaleDirective);
    end = _writeSeconds(out, end, minFresh, _minFreshDirective);
    return String.fromCharCodes(out, 0, end);
  }

  /// Where [_encode] writes. The longest value, every directive but
  /// `public` with each number at the 20 characters of the smallest int,
  /// takes 327 bytes.
  static final _scratch = Uint8List(512);

  /// Writes [directive] at [end] when [isSet], after a separator unless it
  /// comes first, and returns the end of what [out] holds.
  @pragma('vm:prefer-inline')
  static int _writeFlag(Uint8List out, int end, bool isSet, String directive) =>
      isSet ? _writeText(out, _writeSeparator(out, end), directive) : end;

  /// Writes [directive] with [seconds] as its value the way [_writeFlag]
  /// writes a flag, when [seconds] is not null.
  @pragma('vm:prefer-inline')
  static int _writeSeconds(
    Uint8List out,
    int end,
    int? seconds,
    String directive,
  ) {
    if (seconds == null) return end;
    final equals = _writeText(out, _writeSeparator(out, end), directive);
    out[equals] = 0x3d;
    return _writeText(out, equals + 1, seconds.toString());
  }

  @pragma('vm:prefer-inline')
  static int _writeSeparator(Uint8List out, int end) {
    if (end == 0) return 0;
    out[end] = 0x2c;
    out[end + 1] = 0x20;
    return end + 2;
  }

  @pragma('vm:prefer-inline')
  static int _writeText(Uint8List out, int end, String text) {
    for (var i = 0; i < text.length; i++) {
      out[end + i] = text.codeUnitAt(i);
    }
    return end + text.length;
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is CacheControlHeader &&
          noCache == other.noCache &&
          noStore == other.noStore &&
          maxAge == other.maxAge &&
          staleWhileRevalidate == other.staleWhileRevalidate &&
          publicCache == other.publicCache &&
          privateCache == other.privateCache &&
          mustRevalidate == other.mustRevalidate &&
          proxyRevalidate == other.proxyRevalidate &&
          sMaxAge == other.sMaxAge &&
          noTransform == other.noTransform &&
          onlyIfCached == other.onlyIfCached &&
          staleIfError == other.staleIfError &&
          maxStale == other.maxStale &&
          minFresh == other.minFresh &&
          immutable == other.immutable &&
          mustUnderstand == other.mustUnderstand;

  @override
  int get hashCode => Object.hashAll([
    noCache,
    noStore,
    maxAge,
    staleWhileRevalidate,
    publicCache,
    privateCache,
    mustRevalidate,
    proxyRevalidate,
    sMaxAge,
    noTransform,
    onlyIfCached,
    staleIfError,
    maxStale,
    minFresh,
    immutable,
    mustUnderstand,
  ]);

  @override
  String toString() {
    return 'CacheControlHeader('
        'noCache: $noCache, '
        'noStore: $noStore, '
        'maxAge: $maxAge, '
        'staleWhileRevalidate: $staleWhileRevalidate, '
        'publicCache: $publicCache, '
        'privateCache: $privateCache, '
        'mustRevalidate: $mustRevalidate, '
        'proxyRevalidate: $proxyRevalidate, '
        'sMaxAge: $sMaxAge, '
        'noTransform: $noTransform, '
        'onlyIfCached: $onlyIfCached, '
        'staleIfError: $staleIfError, '
        'maxStale: $maxStale, '
        'minFresh: $minFresh, '
        'immutable: $immutable, '
        'mustUnderstand: $mustUnderstand'
        ')';
  }
}
