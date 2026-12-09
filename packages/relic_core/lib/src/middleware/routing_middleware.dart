import 'dart:async';

import '../accessor/accessor.dart';
import '../adapter/request_target.dart';
import '../context/result.dart';
import '../handler/handler.dart';
import '../headers/headers.dart';
import '../headers/standard_headers_extensions.dart';
import '../router/method.dart';
import '../router/normalized_path.dart';
import '../router/router.dart';
import '../router/router_handler_extension.dart';
import 'context_property.dart';
import 'middleware.dart';

part 'path_params.dart';

final _routingContext = ContextProperty<RouterMatch<Object>>();

/// The routing middleware that routed the request to a handler. Its router
/// is the request's [RoutingRequestEx.router], and [forwardTo] routes a
/// forwarded request with its options.
final _routingProperty = ContextProperty<_RoutingMiddlewareBuilder<Handler>>();

/// Creates middleware that routes requests using the provided [router].
///
/// This function converts a [Router] into middleware that can be used in a
/// [Pipeline]. When a request matches a route, the associated value is
/// converted to a [Handler] (via [toHandler], if needed) and invoked. The
/// [backtrack] parameter determines if the router can use backtracking while
/// searching for a match.
///
/// If no route matches (path miss), the next handler in the pipeline is called.
/// If the path matches but the method doesn't (method miss), a 405 response is
/// returned with the Allow header listing supported methods.
///
/// Path parameters, matched path, and remaining path from the routing lookup
/// are accessible via [RequestEx] extensions on the context passed to handlers.
///
/// **Note:** For [RelicRouter], prefer using [Router.use] for middleware
/// composition, [Router.fallback] for 404 handling, and
/// [RouterHandlerEx.asHandler] to use the router directly as a handler. This
/// avoids the need for [Pipeline] and provides better composability.
///
/// Preferred approach:
/// ```dart
/// final router = RelicRouter()
///   ..get('/users/:id', userHandler)
///   ..use('/', logRequests())
///   ..fallback = notFoundHandler;
///
/// await serve(router.asHandler, ...);
/// ```
///
/// This function is primarily useful for [Router<T>] where `T` is not
/// [Handler], requiring conversion via [toHandler]:
///
/// ```dart
/// final router = Router<String>()
///   ..get('/hello', 'Hello World');
///
/// final handler = const Pipeline()
///     .addMiddleware(routeWith(
///       router,
///       toHandler: (message) => respondWith(
///         (_) => Response.ok(body: Body.fromString(message))
///       ),
///     ))
///     .addHandler(notFoundHandler);
/// ```
Middleware routeWith<T extends Object>(
  Router<T> router, {
  bool backtrack = true,
  bool useHostWhenRouting = false,
  Handler Function(T)? toHandler,
}) => _RoutingMiddlewareBuilder(
  router,
  backtrack: backtrack,
  useHostWhenRouting: useHostWhenRouting,
  toHandler: toHandler,
).asMiddleware;

bool _isSubtype<S, T>() => <S>[] is List<T>;

Handler _itself(Handler handler) => handler;

class _RoutingMiddlewareBuilder<T extends Object> {
  final Router<T> _router;
  final bool backtrack;
  final bool useHostWhenRouting;
  late final Handler Function(T) _toHandler;

  /// Whether the routed values are handlers, so the router itself is
  /// exposed to them. Decided once: the check allocates.
  final bool _routesHandlers = _isSubtype<T, Handler>();

  /// This builder as what [_routingProperty] holds, or null when the
  /// routed values are not handlers.
  late final _RoutingMiddlewareBuilder<Handler>? _ofHandlers = _routesHandlers
      ? this as _RoutingMiddlewareBuilder<Handler>
      : null;

  _RoutingMiddlewareBuilder(
    this._router, {
    this.backtrack = true,
    this.useHostWhenRouting = false,
    Handler Function(T)? toHandler,
  }) {
    if (toHandler != null) {
      _toHandler = toHandler;
    } else if (_routesHandlers) {
      // One cast of the function, where a closure that casts its argument
      // would test the routed value of every request.
      _toHandler = _itself as Handler Function(T);
    }
    ArgumentError.checkNotNull(_toHandler, 'toHandler');
  }

  Middleware get asMiddleware => call;

  /// Routes [req] as a [RelicRouter.asHandler] would, with this
  /// middleware's options, answering a miss with the router's fallback.
  FutureOr<Result> forward(Request req) {
    final fallback = (_router as RelicRouter).fallback;
    return call(fallback ?? _notFound)(req);
  }

  static Result _notFound(Request _) => Response.notFound();

  /// The 405 for a path with routes for [allowed] and none for the
  /// request's method.
  ///
  /// A function of its own, so its closure captures nothing of [call]'s
  /// handler. A capture there costs every request a context.
  static Response _methodNotAllowed(Set<Method> allowed) =>
      Response(405, headers: Headers.build((mh) => mh.allow = allowed));

  /// Passes a sync handler's response through without a Future, so a
  /// route that answers synchronously reaches the adapter without a
  /// microtask hop.
  Handler call(Handler next) {
    return (req) {
      final result = useHostWhenRouting
          ? _lookupWithHost(req)
          : _router.lookupPath(
              req.method,
              req.target.normalizedPath,
              backtrack: backtrack,
            );
      final match = result.matchOrNull;
      if (match == null) {
        if (result is MethodMiss<T>) return _methodNotAllowed(result.allowed);
        return next(req);
      }
      _routingContext.store(req, match);
      final routing = _ofHandlers;
      if (routing != null) _routingProperty.store(req, routing);
      final handler = _toHandler(match.value);
      return handler(req);
    };
  }

  /// The lookup result for the host of [req] followed by its path.
  ///
  /// A host that is empty, `.` or `..` has no route.
  LookupResult<T> _lookupWithHost(Request req) {
    final segments = req.target.pathSegments;
    final path = NormalizedPathInternal.fromHostAndPathSegments(
      req.url.host,
      segments,
    );
    if (path == null) {
      return PathMiss(NormalizedPathInternal.fromPathSegments(segments));
    }
    return _router.lookupPath(req.method, path, backtrack: backtrack);
  }
}

/// Extension on [Request] providing access to routing information.
///
/// These properties are populated when a request is routed using [routeWith]
/// or [RouterHandlerEx.asHandler], and are available to all handlers in the processing
/// chain.
extension RoutingRequestEx on Request {
  /// The portion of the request path that was matched by the route.
  ///
  /// For example, if the route pattern is `/api/**` and the request is to
  /// `/api/users/123`, this returns `/api`. For exact matches, this is the
  /// entire path.
  ///
  /// This replaces the deprecated `handlerPath` property from earlier versions.
  ///
  /// Returns [NormalizedPath.empty] if the request was not routed through
  /// a router.
  NormalizedPath get matchedPath =>
      _routingContext[this]?.matched ?? NormalizedPath.empty;

  /// Raw path parameters extracted from the matched route.
  ///
  /// Parameters are defined in route patterns using `:` prefix (e.g., `:id`).
  /// The map keys are [Symbol]s of the parameter names, and values are the
  /// extracted strings from the request path.
  ///
  /// Example:
  /// ```dart
  /// router.get('/users/:id', (req) {
  ///   final id = req.rawPathParameters[#id]; // Extract 'id' parameter
  ///   return Response.ok();
  /// });
  /// ```
  ///
  /// Returns an empty map if no parameters were extracted or if the request
  /// was not routed through a router. The map is unmodifiable.
  Map<Symbol, String> get rawPathParameters =>
      _routingContext[this]?.parameters ?? const <Symbol, String>{};

  /// The portion of the request path that was not consumed by the matched route.
  ///
  /// This is primarily useful with tail segment routes (those ending with `/**`).
  /// For example, if the route pattern is `/static/**` and the request is to
  /// `/static/css/main.css`, this returns `/css/main.css`.
  ///
  /// For routes without tail segments, this is typically empty. If the request
  /// was not routed through a router, this returns the full request path.
  NormalizedPath get remainingPath =>
      _routingContext[this]?.remaining ?? NormalizedPath.fromUri(url);

  /// The [RelicRouter] that routed this request, if available.
  ///
  /// Returns `null` if the request was not routed through a [RelicRouter].
  RelicRouter? get router => _routingProperty[this]?._router;
}

/// Extension on [Request] for forwarding requests through the current router.
/// What the server reads off a routed request, not exported from
/// relic_core.dart. A handler checks `request.method`.
extension RoutingRequestInternal on Request {
  /// Whether this HEAD request matched the GET route of its path (RFC
  /// 9110 9.1), for lack of a HEAD route.
  ///
  /// The server answers 405 instead of running a [Hijack] built on such a
  /// match, since a hijacked channel bypasses the stripping of the body.
  bool get isHeadFallback => _routingContext[this]?.headFallback ?? false;

  /// The methods with a route on this request's path, for the `Allow`
  /// header of a 405. Empty when no router matched the request.
  Set<Method> get registeredMethods =>
      _routingContext[this]?.registered ?? const <Method>{};
}

extension ForwardingRequestEx on Request {
  /// Forwards [request] through the [RelicRouter] that routed this request.
  ///
  /// This re-routes [request] through the same router that handled
  /// the current request, with the same routing options (`backtrack` and
  /// `useHostWhenRouting`), enabling URL rewriting and internal redirects.
  ///
  /// Typically used with [Request.copyWith] to change the URL:
  /// ```dart
  /// router.get('/old-path', (req) {
  ///   final newReq = req.copyWith(
  ///     url: req.url.replace(path: '/new-path'),
  ///   );
  ///   return req.forwardTo(newReq);
  /// });
  /// ```
  ///
  /// Throws a [StateError] if this request was not routed through a
  /// [RelicRouter].
  FutureOr<Result> forwardTo(Request request) {
    final routing = _routingProperty[this];
    if (routing == null) {
      throw StateError(
        'Cannot forward: no RelicRouter found. '
        'Ensure this request was routed through a RelicRouter.',
      );
    }
    return routing.forward(request);
  }
}
