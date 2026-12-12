import 'dart:typed_data';

import '../../../../relic_core.dart';
import '../primitives/byte_fields.dart';
import '../primitives/byte_scanner.dart' show latin1Bytes;
import 'wildcard_list_header.dart';

/// A class representing the HTTP Access-Control-Allow-Headers header.
///
/// This header specifies which HTTP headers can be used during the actual request
/// by listing them explicitly or using a wildcard (`*`) to allow all headers.
final class AccessControlAllowHeadersHeader extends WildcardListHeader<String> {
  static const codec = HeaderCodec.fields(_parseFields, _encode);

  /// Allows the named [headers], in order of first occurrence.
  ///
  /// Names are trimmed, lowercased (RFC 9110 5.1) and deduplicated.
  /// Throws [ArgumentError] if [headers] is empty or an entry is not a
  /// valid header name or is `*`. Use [AccessControlAllowHeadersHeader.wildcard]
  /// to allow all headers.
  AccessControlAllowHeadersHeader.headers(Iterable<String> headers)
    : super(
        {
          for (final header in headers) _normalizeName(header),
        }.toList(growable: false),
      );

  static String _normalizeName(String header) {
    final name = header.trim();
    if (name == '*') {
      throw ArgumentError.value(header, 'headers', 'Use wildcard() for *');
    }
    if (!HeaderName.isToken(name)) {
      throw ArgumentError.value(header, 'headers', 'Invalid header name');
    }
    return name.toLowerCase();
  }

  /// Constructs an instance allowing all headers to be allowed (`*`).
  const AccessControlAllowHeadersHeader.wildcard() : super.wildcard();

  /// Parses the header [values].
  factory AccessControlAllowHeadersHeader.parse(Iterable<String> values) =>
      _parseFields([for (final value in values) latin1Bytes(value)]);

  AccessControlAllowHeadersHeader._owned(super.headers) : super.owned();

  /// The list of headers that are allowed
  List<String> get headers => values;

  /// The header from the wire bytes of its [fields].
  static AccessControlAllowHeadersHeader _parseFields(List<Uint8List> fields) {
    final parsed = WildcardListHeader.parseFields(fields, lowerTextOf);
    if (parsed.isWildcard) {
      return const AccessControlAllowHeadersHeader.wildcard();
    }
    return AccessControlAllowHeadersHeader._owned(parsed.values);
  }

  static List<String> encodeHeader(AccessControlAllowHeadersHeader header) {
    return header.encode((String str) => str).toList();
  }

  static List<String> _encode(AccessControlAllowHeadersHeader header) {
    return encodeHeader(header);
  }
}
