/// A gate that lets an idle drain linger while its lingers catch
/// requests.
///
/// A linger that catches the next request saves the waiter thread's
/// handoff. One that catches nothing holds the event loop for its whole
/// wait, and the drain parks all the same. That is every linger when
/// requests are further apart than a linger waits, and when what sends
/// them runs on this isolate and waits for the loop itself.
///
/// The gate shuts once one in eight or fewer of the last [window] lingers
/// caught a request, and is [open] again once half of them or more do.
/// While shut it admits one idle drain in [sample], so it sees when
/// lingers would catch again.
final class LingerGate {
  /// The lingers the gate counts before it decides again.
  static const window = 16;

  /// The idle drains of which a shut gate admits one.
  static const sample = 16;

  /// Whether lingers have been catching requests.
  bool get open => _open;
  var _open = true;

  var _lingers = 0;
  var _caught = 0;

  /// The idle drains a shut gate has turned away since it last admitted
  /// one.
  var _turnedAway = 0;

  /// Whether the drain that just went idle lingers.
  bool admit() {
    if (_open) return true;
    if (++_turnedAway < sample) return false;
    _turnedAway = 0;
    return true;
  }

  /// Counts a linger and whether it [caught] a request.
  void record({required bool caught}) {
    _lingers++;
    if (caught) _caught++;
    if (_lingers < window) return;
    if (_caught * 2 >= window) {
      _open = true;
    } else if (_caught * 8 <= window) {
      _open = false;
    }
    _lingers = 0;
    _caught = 0;
  }
}
