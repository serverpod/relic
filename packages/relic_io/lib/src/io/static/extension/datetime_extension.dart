/// Extensions on [DateTime].
extension DatetimeExtension on DateTime {
  /// This time, truncated to whole seconds.
  DateTime get toSecondResolution {
    final micros = microsecondsSinceEpoch;
    return DateTime.fromMicrosecondsSinceEpoch(
      micros - micros % Duration.microsecondsPerSecond,
      isUtc: isUtc,
    );
  }
}
