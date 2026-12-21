import 'dart:async';
import 'dart:developer';

import 'package:vm_service/vm_service.dart' as vm;
import 'package:vm_service/vm_service_io.dart' as vmi;

import '../../relic_core.dart';

part 'lookup_result.dart';
part 'relic_app.dart';

/// A wrapper around a fixed-length list used for mapping between method and value
/// for each registered path.
final class _RouterEntry<T extends Object> {
  final List<T?> _routeByVerb;
  final T Function(T)? _map;

  _RouterEntry()
    : _routeByVerb = List<T?>.filled(
        Method.values.length,
        null,
        growable: false,
      ),
      _map = null;

  _RouterEntry._(this._routeByVerb, this._map);

  // Share the method table and defer middleware until a route is selected.
  _RouterEntry<T> mapped(T Function(T) outer) {
    final inner = _map;
    return _RouterEntry._(
      _routeByVerb,
      inner == null ? outer : (route) => outer(inner(route)),
    );
  }

  @pragma('vm:prefer-inline')
  void add(
    Method method,
    NormalizedPath normalizedPath, // only used for error message
    T route,
  ) {
    final idx = method.index;
    if (_routeByVerb[idx] != null) {
      throw ArgumentError('"$method" already registered for "$normalizedPath"');
    }
    _routeByVerb[idx] = route;
  }

  /// The route registered for [method], without fallback.
  @pragma('vm:prefer-inline')
  T? find(Method method) => _routeByVerb[method.index];

  /// The route a [method] request takes.
  ///
  /// A HEAD request takes the GET route when there is no HEAD route (RFC
  /// 9110 9.1).
  @pragma('vm:prefer-inline')
  T? match(Method method) =>
      find(method) ?? (method == Method.head ? find(Method.get) : null);

  /// The methods with a route of their own.
  Set<Method> get registered =>
      Method.values.where((method) => find(method) != null).toSet();

  /// The methods [match] finds a route for.
  Set<Method> get allowed =>
      Method.values.where((method) => match(method) != null).toSet();
}

extension<T extends Object> on _RouterEntry<T>? {
  _RouterEntry<T> get orNew => this ?? _RouterEntry<T>();
}

/// Interface for objects that can be injected in others. This allows
/// an object to delegate setup to another object.
///
/// Used by [Router.inject] which takes an [InjectableIn<Router<T>>].
abstract interface class InjectableIn<T> {
  /// Overwrite this to define how to inject this object in [owner].
  void injectIn(T owner);
}

/// A URL router that maps path patterns to values of type [T].
///
/// Supports static paths (e.g., `/users/profile`) and paths with named parameters
/// (e.g., `/users/:id`). Normalizes paths before matching.

final class Router<T extends Object> {
  /// Stores all routes (with or without parameters) in a [PathTrie] for efficient
  /// matching and parameter extraction.
  final _allRoutes = PathTrie<_RouterEntry<T>>();

  /// The fallback value returned when no route matches the request path.
  ///
  /// When set, this value is returned on path miss instead of returning
  /// [PathMiss]. This does not apply to method misses (405), which still
  /// return [MethodMiss].
  ///
  /// When composing routers with [attach] or [group] only the top-most
  /// [fallback] will be used.
  ///
  /// Example:
  /// ```dart
  /// final router = RelicRouter()
  ///   ..get('/users', usersHandler)
  ///   ..fallback = notFoundHandler;
  /// ```
  T? fallback;

  /// Adds a route definition to the router.
  ///
  /// The [path] string defines the route pattern. Segments starting with `:` (e.g.,
  /// `:id`) are treated as parameters. The associated [value] (e.g., a request
  /// handler) is stored for this route.
  void add(Method method, String path, T route) {
    final normalizedPath = NormalizedPath(path); // Normalize upfront
    _allRoutes.addOrUpdateInPlace(
      normalizedPath,
      (r) => (r.orNew)..add(method, normalizedPath, route),
    );
  }

  /// Adds a middleware function to the router.
  ///
  /// The [path] defines the route pattern. Segments starting with `:` (e.g.,
  /// `:id`) are treated as parameters. The [map] function transforms only the
  /// route selected for the requested method, without modifying stored routes.
  ///
  /// Example (apply logging middleware to all routes under `/api`):
  /// ```dart
  /// final router = RelicRouter()
  ///   ..get('/api/users', listUsers)
  ///   ..get('/api/users/:id', getUser)
  ///   // `use` accepts a mapping function. For handlers, this matches `Middleware`.
  ///   ..use('/api', logRequests());
  /// ```
  ///
  /// Example (apply auth middleware only to `/admin/*`):
  /// ```dart
  /// final router = RelicRouter()
  ///   ..get('/admin/dashboard', adminDashboard)
  ///   ..use('/admin', authMiddleware());
  /// ```
  void use(String path, T Function(T) map) {
    _allRoutes.use(NormalizedPath(path), (entry) => entry.mapped(map));
  }

  /// Attaches a sub-router to this router at the specified [path].
  ///
  /// The [path] string defines the route prefix for the sub-router. All routes
  /// defined in the sub-router will be prefixed with this path when matched.
  ///
  /// If [consume] is `true`, the sub-router is reset after attachment,
  /// preventing further modifications to it from affecting this router.
  /// This also allows attaching a single-value router at a tail path (`/**`).
  void attach(String path, Router<T> subRouter, {bool consume = false}) {
    _allRoutes.attach(
      NormalizedPath(path),
      subRouter._allRoutes,
      consume: consume,
    );
  }

  /// Injects an [injectable] into the router. Unlike [add] it allows
  /// the [injectable] object to determine how to be mounted on the router.
  void inject(InjectableIn<Router<T>> injectable) => injectable.injectIn(this);

  /// Looks up a route matching the provided [path].
  ///
  /// The input [path] string is normalized before lookup. If [backtrack] is
  /// true (default), the router is allowed to backtrack through the trie to
  /// find a matching route.
  ///
  /// Returns a [RouterMatch] containing the associated value and any extracted
  /// parameters if a match is found. Returns [PathMiss] if no matching route
  /// exists, or [MethodMiss] if a route exists for the path, but the method
  /// don't match.
  ///
  /// A HEAD lookup on a path without a HEAD route matches its GET route.
  LookupResult<T> lookup(Method method, String path, {bool backtrack = true}) =>
      lookupPath(method, NormalizedPath(path), backtrack: backtrack);

  /// Looks up a route matching an already normalized [normalizedPath].
  ///
  /// Use when the caller already holds a normalized path (e.g. a routing key
  /// assembled from host and path). Walks the trie directly. Results are not
  /// cached.
  LookupResult<T> lookupPath(
    Method method,
    NormalizedPath normalizedPath, {
    bool backtrack = true,
  }) {
    final match = _allRoutes.lookup(normalizedPath, backtrack: backtrack);
    if (match == null) return PathMiss(normalizedPath);

    final route = match.value.match(method);
    if (route == null) return MethodMiss(match.value.allowed);

    return RouterMatch._(match, method, match.value._map?.call(route) ?? route);
  }

  /// Looks up a route for the [Uri] of a request.
  ///
  /// The entry point for request routing: derives the path via
  /// [NormalizedPath.fromUri] (splitting before decoding, so an encoded
  /// separator cannot alter routing), then looks it up with [lookupPath].
  LookupResult<T> lookupUri(Method method, Uri url, {bool backtrack = true}) =>
      lookupPath(method, NormalizedPath.fromUri(url), backtrack: backtrack);

  /// Returns all registered path patterns, including attached routes.
  ///
  /// Each pattern appears once, regardless of how many methods are registered
  /// for it. Literal segments are sorted alphabetically before dynamic ones.
  Iterable<String> get paths => _allRoutes.paths;

  /// Returns true if the router has no routes.
  bool get isEmpty => _allRoutes.isEmpty;

  /// Returns true if the router has a single root route ('/').
  bool get isSingle => _allRoutes.isSingle;

  /// Injects [injectable] at [path], creating a consumed sub-router.
  void injectAt(String path, InjectableIn<Router<T>> injectable) {
    final subRouter = Router<T>()..inject(injectable);
    attach(path, subRouter, consume: true);
  }
}

extension RouteEx<T extends Object> on Router<T> {
  /// Adds a route definition for the GET HTTP method.
  ///
  /// Equivalent to calling `add(Method.get, path, value)`. A HEAD request
  /// to [path] takes this route too, unless [path] has a HEAD route.
  void get(String path, T value) => add(Method.get, path, value);

  /// Adds a route definition for the HEAD HTTP method.
  ///
  /// Equivalent to calling `add(Method.head, path, value)`.
  void head(String path, T value) => add(Method.head, path, value);

  /// Adds a route definition for the POST HTTP method.
  ///
  /// Equivalent to calling `add(Method.post, path, value)`.
  void post(String path, T value) => add(Method.post, path, value);

  /// Adds a route definition for the PUT HTTP method.
  ///
  /// Equivalent to calling `add(Method.put, path, value)`.
  void put(String path, T value) => add(Method.put, path, value);

  /// Adds a route definition for the DELETE HTTP method.
  ///
  /// Equivalent to calling `add(Method.delete, path, value)`.
  void delete(String path, T value) => add(Method.delete, path, value);

  /// Adds a route definition for the PATCH HTTP method.
  ///
  /// Equivalent to calling `add(Method.patch, path, value)`.
  void patch(String path, T value) => add(Method.patch, path, value);

  /// Adds a route definition for the OPTIONS HTTP method.
  ///
  /// Equivalent to calling `add(Method.options, path, value)`.
  void options(String path, T value) => add(Method.options, path, value);

  /// Adds a route definition for the TRACE HTTP method.
  ///
  /// Equivalent to calling `add(Method.trace, path, value)`.
  void trace(String path, T value) => add(Method.trace, path, value);

  /// Adds a route definition for the CONNECT HTTP method.
  ///
  /// Equivalent to calling `add(Method.connect, path, value)`.
  void connect(String path, T value) => add(Method.connect, path, value);

  /// Adds a route definition for a set of HTTP methods.
  ///
  /// This is a convenience method that calls `add` for each method in the provided set
  /// [methods].
  void anyOf(Set<Method> methods, String path, T value) {
    for (final method in methods) {
      add(method, path, value);
    }
  }

  /// Adds a route definition for all HTTP methods (GET, POST, PUT, etc.).
  void any(String path, T value) => anyOf(Method.values.toSet(), path, value);

  /// Create and attach a subrouter for a path. If one already exists they are merged.
  Router<T> group(String path) {
    final subRouter = Router<T>();
    attach(path, subRouter);
    return subRouter;
  }
}

/// Just a typedef for better auto-complete
/// ///
/// ## Basic Routing
///
/// ```dart
/// final router = Router<Handler>();
///
/// // Static routes
/// router.get('/', (req) {
///   return Response.ok(
///     body: Body.fromString('Home'),
///   );
/// });
///
/// // Route with parameters
/// router.get('/users/:id', (req) {
///   final id = req.pathParameters['id'];
///   return Response.ok(
///     body: Body.fromString('User $id'),
///   );
/// });
///
/// // Multiple parameters
/// router.get('/posts/:year/:month/:slug', (req) {
///   final year = req.pathParameters['year'];
///   final month = req.pathParameters['month'];
///   final slug = req.pathParameters['slug'];
///   return Response.ok();
/// });
/// ```
///
/// ## HTTP Methods
///
/// ```dart
/// router.get('/users', (req) => /* list users */);
/// router.post('/users', (req) => /* create user */);
/// router.put('/users/:id', (req) => /* update user */);
/// router.patch('/users/:id', (req) => /* partial update */);
/// router.delete('/users/:id', (req) => /* delete user */);
/// ```
///
/// ## Sub-routers
///
/// ```dart
/// final apiRouter = Router<Handler>();
/// apiRouter.get('/users', (req) => /* users */);
/// apiRouter.get('/posts', (req) => /* posts */);
///
/// final mainRouter = Router<Handler>();
/// mainRouter.attach('/api', apiRouter);
/// // Results in: /api/users, /api/posts
/// ```
///
/// ## Using with Pipeline
///
/// ```dart
/// final handler = const Pipeline()
///     .addMiddleware(routeWith(router))
///     .addHandler(respondWith((_) => Response.notFound()));
/// ```
typedef RelicRouter = Router<Handler>;

/// A contract for modular route registration in Relic applications.
///
/// Classes that know how to setup [Handler]s or [Middleware] on a
/// [RelicRouter] should implement this.
///
/// This is typically used by modules that setup multiple different but
/// related routes.
///
/// Example:
/// ```dart
/// class CrudModule<T> implements RouterInjectable {
///   @override
///   void injectIn(final RelicRouter router) {
///     final group = router.group('/:id/');
///     group
///       ..post('/', create)
///       ..get('/', read)
///       ..anyOf({Method.put, Method.patch}, '/', update)
///       ..delete('/', delete);
///   }
///
///   Response create(final Request req) { }
///   Response read(final Request req) { }
///   Response update(final Request req) { }
///   Response delete(final Request req) { }
/// }
/// ```
typedef RouterInjectable = InjectableIn<RelicRouter>;
