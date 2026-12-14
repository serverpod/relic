import 'package:relic_core/relic_core.dart';
import 'package:test/test.dart';

void main() {
  test('Given a route at root, '
      'when use is applied to root, '
      'then the value is transformed', () {
    final router = Router<int>();
    router.get('/', 1);
    router.use('/', (i) => i * 2);
    final result = router.lookup(Method.get, '/') as RouterMatch<int>;
    expect(result.value, 2, reason: 'Should double');
  });

  test('Given a route at path, '
      'when use is applied twice to path, '
      'then the mappings compose', () {
    final router = Router<int>();
    router.get('/a', 1);
    router.use('/a', (i) => i * 2);
    router.use('/a', (i) => i + 3);
    final result = router.lookup(Method.get, '/a') as RouterMatch<int>;
    expect(result.value, 8, reason: 'Should add 3 and then double');
  });

  test('Given an empty router, '
      'when use is applied before add, '
      'then the value is transformed', () {
    final router = Router<int>();
    router.use('/', (i) => i * 2);
    router.get('/', 1);
    final result = router.lookup(Method.get, '/') as RouterMatch<int>;
    expect(result.value, 2, reason: 'Should double');
  });

  test('Given routes at multiple paths, '
      'when use is applied to root, '
      'then all descendant routes are transformed', () {
    final router = Router<int>();
    router.get('/', 1);
    router.get('/a', 10);
    router.get('/b', 100);
    router.use('/', (i) => i * 2);
    expect(
      (router.lookup(Method.get, '/') as RouterMatch<int>).value,
      2,
      reason: 'Should double',
    );
    expect(
      (router.lookup(Method.get, '/a') as RouterMatch<int>).value,
      20,
      reason: 'Should double',
    );
    expect(
      (router.lookup(Method.get, '/b') as RouterMatch<int>).value,
      200,
      reason: 'Should double',
    );
  });

  test('Given routes at multiple paths, '
      'when use is applied to a specific path, '
      'then only descendants of that path are transformed', () {
    final router = Router<int>();
    router.get('/', 1);
    router.get('/a', 10);
    router.get('/b', 100);
    router.use('/a', (i) => i * 2);
    expect(
      (router.lookup(Method.get, '/') as RouterMatch<int>).value,
      1,
      reason: 'Should not change',
    );
    expect(
      (router.lookup(Method.get, '/a') as RouterMatch<int>).value,
      20,
      reason: 'Should double',
    );
    expect(
      (router.lookup(Method.get, '/b') as RouterMatch<int>).value,
      100,
      reason: 'Should not change',
    );
  });

  test('Given routes with different HTTP methods, '
      'when use is applied, '
      'then all methods at that path are transformed', () {
    final router = Router<int>();
    router.get('/api', 1);
    router.post('/api', 2);
    router.put('/api', 3);
    router.use('/api', (i) => i * 10);
    expect((router.lookup(Method.get, '/api') as RouterMatch<int>).value, 10);
    expect((router.lookup(Method.post, '/api') as RouterMatch<int>).value, 20);
    expect((router.lookup(Method.put, '/api') as RouterMatch<int>).value, 30);
  });

  group('Given GET and POST routes with middleware at the same path,', () {
    late Router<int> router;
    final mapped = <int>[];

    setUp(() {
      mapped.clear();
      router = Router<int>()
        ..get('/api', 1)
        ..post('/api', 2)
        ..use('/api', (value) {
          mapped.add(value);
          return value * 10;
        });
    });

    test('when looking up POST, '
        'then only the POST route is mapped.', () {
      final match = router.lookup(Method.post, '/api') as RouterMatch<int>;

      expect(match.value, 20);
      expect(match.registered, {Method.get, Method.post});
      expect(mapped, [2]);
    });

    test('when looking up HEAD, '
        'then only the GET route is mapped.', () {
      final match = router.lookup(Method.head, '/api') as RouterMatch<int>;

      expect(match.headFallback, isTrue);
      expect(match.value, 10);
      expect(mapped, [1]);
    });

    test('when looking up a method with no route, '
        'then no route is mapped.', () {
      final miss = router.lookup(Method.put, '/api') as MethodMiss<int>;

      expect(miss.allowed, {Method.get, Method.head, Method.post});
      expect(mapped, isEmpty);
    });
  });

  group(
    'Given a route that has been looked up with middleware on its path,',
    () {
      late Router<String> router;

      setUp(() {
        router = Router<String>()
          ..get('/a/b', 'route')
          ..use('/a/b', (value) => 'first($value)')
          ..lookup(Method.get, '/a/b');
      });

      test('when use is applied to a parent path, '
          'then the next lookup applies both.', () {
        router.use('/a', (value) => 'parent($value)');

        final match = router.lookup(Method.get, '/a/b') as RouterMatch<String>;
        expect(match.value, 'parent(first(route))');
      });

      test('when use is applied to its path again, '
          'then the next lookup applies both.', () {
        router.use('/a/b', (value) => 'second($value)');

        final match = router.lookup(Method.get, '/a/b') as RouterMatch<String>;
        expect(match.value, 'first(second(route))');
      });
    },
  );

  test('Given an attached sub-router with a route that has been looked up, '
      'when use is applied to the sub-router, '
      'then the next lookup applies it.', () {
    final subRouter = Router<String>()..get('/b', 'route');
    final router = Router<String>()
      ..attach('/a', subRouter)
      ..lookup(Method.get, '/a/b');

    subRouter.use('/', (value) => 'sub($value)');

    final match = router.lookup(Method.get, '/a/b') as RouterMatch<String>;
    expect(match.value, 'sub(route)');
  });

  test('Given two routers where one is attached to the other, '
      'when use is applied to the prefix on the parent, '
      'then only attached router routes are transformed', () {
    final routerA = Router<int>();
    final routerB = Router<int>();
    routerA.get('/a', 10);
    routerB.get('/b', 100);
    routerA.attach('/prefix', routerB);
    routerA.use('/prefix', (i) => i * 2);
    expect(
      (routerA.lookup(Method.get, '/a') as RouterMatch<int>).value,
      10,
      reason: 'Should not change',
    );
    expect(
      (routerA.lookup(Method.get, '/prefix/b') as RouterMatch<int>).value,
      200,
      reason: 'Should double',
    );
  });

  test('Given two routers with use applied, '
      'when attaching one to the other such that use collide, '
      'then map functions are composed', () {
    final routerA = Router<int>();
    final routerB = Router<int>();
    routerA.use('/prefix', (i) => i * 2);
    routerB.get('/suffix', 1);
    routerB.use('/', (i) => i + 3);
    routerA.attach('/prefix', routerB);
    expect(
      (routerA.lookup(Method.get, '/prefix/suffix') as RouterMatch<int>).value,
      8,
      reason: 'Should add 3 and then double',
    );
  });

  test('Given hierarchical use mappings, '
      'when looking up a route, '
      'then transformations are applied from leaf to root', () {
    final router = Router<int>();
    router.get('/a/b', 1);
    router.use('/a', (i) => i * 2);
    router.use('/a/b', (i) => i + 3);
    expect(
      (router.lookup(Method.get, '/a/b') as RouterMatch<int>).value,
      8,
      reason: 'Should add 3 and then double',
    );
  });

  group('Given a catch-all route with use applied to the same catch-all', () {
    late Router<int> router;

    setUp(() {
      router = Router<int>();
      router.get('/api/**', 1);
      router.use('/api/**', (i) => i * 2);
    });

    for (final path in ['/api/keys', '/api', '/api/', '/api/x/..']) {
      test('when looking up $path, '
          'then the value is transformed', () {
        final result = router.lookup(Method.get, path) as RouterMatch<int>;
        expect(
          result.value,
          2,
          reason: 'Every path under the catch-all must get the mapping',
        );
      });
    }
  });

  test('Given a router of middleware functions with hierarchical use, '
      'when looking up and applying the route function, '
      'then the call order is root to leaf', () {
    final router = Router<String Function(String)>();
    router.use(
      '/a',
      (next) =>
          (s) => '<a>${next(s)}</a>',
    );
    router.use(
      '/a/b',
      (next) =>
          (s) => '<b>${next(s)}</b>',
    );
    router.use(
      '/a/b/c',
      (next) =>
          (s) => '<c>${next(s)}</c>',
    );
    router.get('/a/b/c/d', (s) => s);
    final result =
        router.lookup(Method.get, '/a/b/c/d')
            as RouterMatch<String Function(String)>;
    expect(result.value('request'), '<a><b><c>request</c></b></a>');
  });
}
