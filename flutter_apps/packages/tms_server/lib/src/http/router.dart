import 'dart:async';
import 'dart:convert';

import 'package:shelf/shelf.dart';

import '../auth/auth_user.dart';
import 'api_error.dart';

/// What a handler returns: any JSON-encodable value (sent as 200), a [Reply] for another status,
/// or a shelf [Response] for files.
typedef Handler = FutureOr<Object?> Function(Req req);

/// A JSON reply with a status other than 200 (201 created, 202 accepted, 204 no content).
class Reply {
  const Reply(this.status, [this.body]);

  const Reply.created(Object? body) : this(201, body);
  static const noContent = Reply(204);
  static const accepted = Reply(202);

  final int status;
  final Object? body;
}

/// Who may call a route.
enum Access {
  /// No token needed (login, refresh…).
  public,

  /// Any signed-in user.
  user,

  /// Administrators and managers.
  staff,

  /// Administrators only.
  admin,

  /// Tenants only (the tenant app's portal).
  tenant,
}

/// One incoming request with its path parameters and signed-in user.
class Req {
  Req(this.raw, this.params, this._user);

  final Request raw;
  final Map<String, String> params;
  final AuthUser? _user;

  /// The signed-in user; only call on routes that are not [Access.public].
  AuthUser get user => _user!;
  AuthUser? get userOrNull => _user;

  String get path => '/${raw.url.path}';
  Map<String, String> get query => raw.url.queryParameters;
  Map<String, List<String>> get queryAll => raw.url.queryParametersAll;

  String param(String name) => params[name]!;

  Map<String, Object?>? _json;

  /// The JSON object body; an empty body reads as `{}`.
  Future<Map<String, Object?>> json() async {
    if (_json != null) return _json!;
    final text = await raw.readAsString(utf8);
    if (text.trim().isEmpty) return _json = {};
    try {
      final decoded = jsonDecode(text);
      if (decoded is! Map) throw const FormatException();
      return _json = Map<String, Object?>.from(decoded);
    } on FormatException {
      throw ApiError.badRequest('Malformed request');
    }
  }
}

class _Route {
  _Route(this.method, String pattern, this.access, this.handler)
      : names = [],
        regex = RegExp('^${_compile(pattern, [])}\$') {
    _compile(pattern, names);
  }

  final String method;
  final Access access;
  final Handler handler;
  final List<String> names;
  final RegExp regex;

  /// `/api/users/{id}/block` → `/api/users/([^/]+)/block`, collecting the names.
  static String _compile(String pattern, List<String> names) =>
      pattern.replaceAllMapped(RegExp(r'\{(\w+)\}'), (m) {
        names.add(m[1]!);
        return '([^/]+)';
      });
}

/// Matches method + path to a handler, checks the caller's role and turns results and errors
/// into HTTP responses.
class Router {
  Router({required this.authenticate});

  /// Reads the bearer token and checks the account. Returns null when there is no valid token;
  /// throws [ApiError] when the account may no longer use the server (blocked, inactive).
  final AuthUser? Function(Request request) authenticate;

  final _routes = <_Route>[];

  void get(String pattern, Access access, Handler h) => _routes.add(_Route('GET', pattern, access, h));
  void post(String pattern, Access access, Handler h) => _routes.add(_Route('POST', pattern, access, h));
  void put(String pattern, Access access, Handler h) => _routes.add(_Route('PUT', pattern, access, h));
  void delete(String pattern, Access access, Handler h) => _routes.add(_Route('DELETE', pattern, access, h));

  Future<Response> call(Request request) async {
    final path = '/${request.url.path}';
    try {
      var pathMatched = false;
      for (final route in _routes) {
        final m = route.regex.firstMatch(path);
        if (m == null) continue;
        pathMatched = true;
        if (route.method != request.method && !(route.method == 'GET' && request.method == 'HEAD')) continue;
        final params = {
          for (var i = 0; i < route.names.length; i++) route.names[i]: Uri.decodeComponent(m.group(i + 1)!),
        };
        AuthUser? user;
        if (route.access != Access.public) {
          user = authenticate(request);
          if (user == null) return Response(401, headers: {'www-authenticate': 'Bearer'});
          if (!_allowed(route.access, user)) return Response(403);
        }
        return _toResponse(await route.handler(Req(request, params, user)));
      }
      return pathMatched
          ? problem(405, 'Method not allowed', path: path)
          : problem(404, 'No endpoint ${request.method} $path', path: path);
    } on ApiError catch (e) {
      return e.toResponse(path);
    }
  }

  static bool _allowed(Access access, AuthUser u) => switch (access) {
        Access.public || Access.user => true,
        Access.staff => u.isStaff,
        Access.admin => u.isAdmin,
        Access.tenant => u.isTenant,
      };

  static Response _toResponse(Object? result) {
    if (result is Response) return result;
    if (result is Reply) {
      if (result.body == null) return Response(result.status);
      return _json(result.status, result.body);
    }
    return _json(200, result);
  }

  static Response _json(int status, Object? body) =>
      Response(status, body: jsonEncode(withoutNulls(body)), headers: {'content-type': 'application/json'});
}

/// Drops null-valued map entries at every level, as the cloud server's JSON did
/// (Jackson `non_null`): the apps treat a missing field and null the same way.
Object? withoutNulls(Object? value) => switch (value) {
      Map() => {
          for (final e in value.entries)
            if (e.value != null) e.key: withoutNulls(e.value),
        },
      List() => [for (final v in value) withoutNulls(v)],
      _ => value,
    };
