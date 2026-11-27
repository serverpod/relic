import 'package:relic_native/src/linger_budget.dart';
import 'package:test/test.dart';

void main() {
  test('Given a new budget, '
      'when a linger starts, '
      'then it may wait the long wait.', () {
    final budget = LingerBudget();

    expect(budget.take(0), LingerBudget.long);
  });

  test('Given lingers that each come back within the short wait, '
      'when a hundred follow one another at once, '
      'then each may wait the long wait.', () {
    final budget = LingerBudget();
    final waits = <int>[];
    var now = 0;
    for (var i = 0; i < 100; i++) {
      waits.add(budget.take(now));
      budget.held(LingerBudget.short);
      now += LingerBudget.short;
    }

    expect(waits, everyElement(LingerBudget.long));
  });

  test('Given two lingers that waited the long wait out, '
      'when a third starts at once, '
      'then it may wait the short wait.', () {
    final budget = LingerBudget()
      ..take(0)
      ..held(LingerBudget.long)
      ..take(0)
      ..held(LingerBudget.long);

    expect(budget.take(0), LingerBudget.short);
  });

  test('Given a budget that no linger drew on for a second, '
      'when two lingers wait the long wait out after it, '
      'then a third at once may wait the short wait.', () {
    const aSecond = 1000000;
    final budget = LingerBudget()
      ..take(aSecond)
      ..held(LingerBudget.long)
      ..take(aSecond)
      ..held(LingerBudget.long);

    expect(budget.take(aSecond), LingerBudget.short);
  });

  test('Given two lingers that waited the long wait out, '
      'when less time has passed than earns one long wait back, '
      'then the next linger may wait the short wait.', () {
    final budget = LingerBudget()
      ..take(0)
      ..held(LingerBudget.long)
      ..take(0)
      ..held(LingerBudget.long);
    const earnsOneBack =
        LingerBudget.share * (LingerBudget.long - LingerBudget.short);

    expect(budget.take(earnsOneBack - 1), LingerBudget.short);
  });

  test('Given two lingers that waited the long wait out, '
      'when the time has passed that earns one long wait back, '
      'then the next linger may wait the long wait.', () {
    final budget = LingerBudget()
      ..take(0)
      ..held(LingerBudget.long)
      ..take(0)
      ..held(LingerBudget.long);
    const earnsOneBack =
        LingerBudget.share * (LingerBudget.long - LingerBudget.short);

    expect(budget.take(earnsOneBack), LingerBudget.long);
  });

  test('Given a linger with the short wait that came back late, '
      'when the time has passed that earns one long wait back, '
      'then the next linger may wait the long wait.', () {
    final budget = LingerBudget()
      ..take(0)
      ..held(LingerBudget.long)
      ..take(0)
      ..held(LingerBudget.long)
      ..take(0)
      ..held(10 * LingerBudget.long);
    const earnsOneBack =
        LingerBudget.share * (LingerBudget.long - LingerBudget.short);

    expect(budget.take(earnsOneBack), LingerBudget.long);
  });

  test('Given a linger with the long wait that came back far later, '
      'when the next starts at once, '
      'then it may wait the long wait.', () {
    final budget = LingerBudget()
      ..take(0)
      ..held(1000 * LingerBudget.long);

    expect(budget.take(0), LingerBudget.long);
  });

  test('Given a linger that waited the long wait out, '
      'when it is charged a second time, '
      'then the next linger may still wait the long wait.', () {
    final budget = LingerBudget()
      ..take(0)
      ..held(LingerBudget.long)
      ..held(LingerBudget.long);

    expect(budget.take(0), LingerBudget.long);
  });

  test('Given lingers that wait out whatever they may, '
      'when they follow one another for a second, '
      'then the time held past the short wait stays within the budget.', () {
    final budget = LingerBudget();
    var now = 0;
    var pastShort = 0;
    while (now < 1000000) {
      final wait = budget.take(now);
      budget.held(wait);
      pastShort += wait - LingerBudget.short;
      now += wait;
    }

    expect(
      pastShort,
      lessThanOrEqualTo(now ~/ LingerBudget.share + 2 * LingerBudget.long),
    );
  });
}
