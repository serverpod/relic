import 'package:meta/meta.dart';

import '../headers/codec.dart';

/// A read-only accessor for extracting typed values from a keyed storage.
///
/// This is a flyweight pattern where the accessor defines how to decode
/// a value, and an [AccessorStateMixin] holds the actual data.
///
/// Type parameters:
/// - [T]: The decoded type
/// - [K]: The key type used to identify values in storage
/// - [R]: The raw storage type
abstract class ReadOnlyAccessor<T extends Object, K, R> {
  /// The key used to identify this value in storage.
  final K key;

  const ReadOnlyAccessor(this.key);

  /// Decodes [raw] into the typed value.
  ///
  /// Throws for a value that does not decode.
  T decode(R raw);
}

/// A [ReadOnlyAccessor] that decodes with a function.
///
/// The base for the path, query and form accessors, whose decoder is a
/// plain function such as `int.parse`.
abstract class FunctionAccessor<T extends Object, K, R>
    extends ReadOnlyAccessor<T, K, R> {
  final Decoder<T, R> _decode;

  const FunctionAccessor(super.key, this._decode);

  @override
  T decode(R raw) => _decode(raw);
}

/// Typed reads over a keyed storage, with a cache of decoded values.
///
/// Path, query and form parameters and headers all mix this in, so they
/// read the same way. [call] gives the value or null, [get] throws when it
/// is absent, and [tryGet] gives null for a value that does not decode.
mixin AccessorStateMixin<K, R> {
  /// Decoded values by accessor, each with the raw it was decoded from, as
  /// flat triples of accessor, raw and value.
  ///
  /// The raw is the raw value, or whatever else the value was decoded
  /// from, such as a byte view. Accessors compare by identity, and a
  /// message decodes a handful, so a linear scan finds one without
  /// hashing. A read with another raw for the same accessor decodes again
  /// and replaces the entry.
  List<Object>? _cache;

  /// The index of [accessor] in [cache], or -1.
  static int _indexOf(List<Object> cache, Object accessor) {
    for (var i = 0; i < cache.length; i += 3) {
      if (identical(cache[i], accessor)) return i;
    }
    return -1;
  }

  void _put(Object accessor, Object raw, Object value) {
    final cache = _cache ??= [];
    final i = _indexOf(cache, accessor);
    if (i < 0) {
      cache
        ..add(accessor)
        ..add(raw)
        ..add(value);
    } else {
      cache[i + 1] = raw;
      cache[i + 2] = value;
    }
  }

  /// The raw value for [key], or null when absent.
  R? lookup(K key);

  /// Returns the raw value for the given [accessor], or `null` if not present.
  R? operator [](ReadOnlyAccessor<dynamic, K, R> accessor) =>
      lookup(accessor.key);

  /// Returns the decoded value for the given [accessor].
  ///
  /// Throws if the value is missing or if decoding fails.
  T get<T extends Object>(ReadOnlyAccessor<T, K, R> accessor) =>
      call(accessor) ??
      (throw StateError('Missing value for key: ${accessor.key}'));

  /// Returns the decoded value for the given [accessor], or `null` if missing.
  ///
  /// Throws if decoding fails.
  T? call<T extends Object>(ReadOnlyAccessor<T, K, R> accessor) {
    final rawValue = lookup(accessor.key);
    if (rawValue == null) return null;
    final cached = cachedFor(accessor, rawValue);
    if (cached != null) return cached;
    final value = accessor.decode(rawValue);
    _put(accessor, rawValue, value);
    return value;
  }

  /// The value decoded for [accessor] from [raw], or null when there is
  /// none.
  @protected
  T? cachedFor<T extends Object>(
    ReadOnlyAccessor<T, K, R> accessor,
    Object raw,
  ) {
    if (_cache case final cache?) {
      final i = _indexOf(cache, accessor);
      if (i >= 0) {
        final cached = cache[i + 1];
        if (identical(cached, raw) || cached == raw) return cache[i + 2] as T;
      }
    }
    return null;
  }

  /// The value [decode] produces for [accessor] from [raw], decoded once
  /// per (accessor, raw) pair.
  @protected
  T decodeCached<T extends Object>(
    ReadOnlyAccessor<T, K, R> accessor,
    Object raw,
    T Function() decode,
  ) {
    final cached = cachedFor(accessor, raw);
    if (cached != null) return cached;
    final value = decode();
    _put(accessor, raw, value);
    return value;
  }

  /// Returns the decoded value for the given [accessor], or `null` if missing
  /// or if decoding fails.
  T? tryGet<T extends Object>(ReadOnlyAccessor<T, K, R> accessor) {
    try {
      return call(accessor);
    } catch (_) {
      return null;
    }
  }

  /// Copies every decoded value [other] holds into this cache.
  ///
  /// A value assigned on a mutable then stays the same object on the
  /// headers built from it, with no second decode.
  @protected
  void adoptCache(AccessorStateMixin<K, R> other) {
    final adopted = other._cache;
    if (adopted == null) return;
    if (_cache == null) {
      // Nothing to merge with, so one copy of the triples does.
      _cache = List.of(adopted);
      return;
    }
    for (var i = 0; i < adopted.length; i += 3) {
      _put(adopted[i], adopted[i + 1], adopted[i + 2]);
    }
  }

  /// Takes the cache of [other] in place of this one's, with no copy.
  ///
  /// [other] is left without a cache and decodes again on its next read.
  /// This fits an owner that takes over the storage of [other] as well
  /// and lets [other] go.
  @protected
  void takeCache(AccessorStateMixin<K, R> other) {
    _cache = other._cache;
    other._cache = null;
  }

  /// Records [value] as the decoded form of [raw] for [accessor].
  ///
  /// [raw] is whatever [call] will decode from for this accessor, so a
  /// value just encoded is not decoded again on read.
  @protected
  void prime<T extends Object>(
    ReadOnlyAccessor<T, K, R> accessor,
    Object raw,
    T value,
  ) {
    _put(accessor, raw, value);
  }
}

/// Holds the externalized state for [ReadOnlyAccessor] instances in a map.
class AccessorState<K, R> with AccessorStateMixin<K, R> {
  /// The raw key-value storage.
  final Map<K, R> raw;

  /// Creates a new accessor state with the given raw values.
  AccessorState(this.raw);

  @override
  R? lookup(K key) => raw[key];
}

extension RawEx<K, R> on Map<K, R> {
  /// A non-nullable lookup of [key]
  ///
  /// Throws a [StateError] if the value is missing.
  R get(K key) =>
      this[key] ?? (throw StateError('Missing value for key: $key'));
}
