import 'dart:math';

/// The time a drain's lingers may hold the event loop in the kernel.
///
/// A linger is a tick that waits for the next request, so the isolate
/// takes it without the waiter thread's handoff. Every linger may wait
/// [short]. A wait that short is the earliest timer on its CPU most of the
/// time, so the kernel programs the timer hardware when the wait starts
/// and again when a request ends it. A wait of [long] expires behind the
/// next scheduler tick of a 1000 Hz kernel and programs nothing. On a GCP
/// c4 guest that took the CPUs of the server and its network stack from
/// 47.4k to 42.1k cycles a request, at 150k requests a second over 4
/// isolates. A counter attached to the server process alone shows no
/// difference.
///
/// A timer or a message from another isolate is late by as long as a
/// linger holds the loop. So the lingers together may hold it past
/// [short] for one part in [share] of the time that passes. A linger gets
/// [long] while that budget covers the whole of it, and [short]
/// otherwise.
final class LingerBudget {
  /// The microseconds every linger may wait.
  static const short = 100;

  /// The microseconds a linger may wait while the budget covers it.
  static const long = 1000;

  /// The part of the time that passes which the lingers may hold the loop
  /// past [short], as its reciprocal.
  static const share = 8;

  /// The most the budget holds, two lingers that wait [long] out.
  static const _capacity = 2 * (long - short);

  var _left = _capacity;

  /// The time up to which [_left] has its share, on the clock of [take].
  var _toppedUpTo = 0;

  var _tookLong = false;

  /// The microseconds the linger that starts at [now] may wait.
  ///
  /// [now] is a monotonic time in microseconds. [held] must follow, with
  /// how long the linger took.
  int take(int now) {
    final gained = (now - _toppedUpTo) ~/ share;
    _toppedUpTo += gained * share;
    _left = min(_capacity, _left + gained);
    _tookLong = _left >= long - short;
    return _tookLong ? long : short;
  }

  /// Charges the linger [take] last sized, which came back after [waited]
  /// microseconds.
  ///
  /// A linger that got [short] costs nothing, however late it came back,
  /// and so does a second call for the same linger.
  void held(int waited) {
    if (!_tookLong) return;
    _tookLong = false;
    _left -= min(waited, long) - min(waited, short);
  }
}
