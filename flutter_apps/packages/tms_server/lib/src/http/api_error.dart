import 'dart:convert';

import 'package:shelf/shelf.dart';

/// A refused request, sent as the same RFC 9457 problem JSON the cloud server used:
/// `{"type":"about:blank","title":"Bad Request","status":400,"detail":"…","code":"…","errors":{…}}`.
/// The apps show `detail` (or the field `errors`) and react to `code`.
class ApiError implements Exception {
  ApiError(this.status, this.detail, {this.code, this.errors});

  /// 400: a business rule was broken.
  ApiError.badRequest(String detail) : this(400, detail);
  ApiError.unauthorized(String detail, {String? code}) : this(401, detail, code: code);
  ApiError.forbidden(String detail, {String? code}) : this(403, detail, code: code);
  ApiError.notFound(String what) : this(404, '$what not found');
  ApiError.conflict(String detail) : this(409, detail);

  /// 400 "Validation failed" with one message per field, like bean validation.
  ApiError.validation(Map<String, String> errors) : this(400, 'Validation failed', errors: errors);

  final int status;
  final String detail;
  final String? code;
  final Map<String, String>? errors;

  Response toResponse(String path) => problem(status, detail, path: path, code: code, errors: errors);

  @override
  String toString() => 'ApiError($status${code == null ? '' : ' $code'}: $detail)';
}

const _titles = {
  400: 'Bad Request',
  401: 'Unauthorized',
  403: 'Forbidden',
  404: 'Not Found',
  405: 'Method Not Allowed',
  409: 'Conflict',
  413: 'Payload Too Large',
  500: 'Internal Server Error',
};

Response problem(int status, String detail, {required String path, String? code, Map<String, String>? errors}) {
  final body = <String, Object?>{
    'type': 'about:blank',
    'title': _titles[status] ?? 'Error',
    'status': status,
    'detail': detail,
    'instance': path,
    'code': ?code,
    'errors': ?errors,
  };
  return Response(status, body: jsonEncode(body), headers: {'content-type': 'application/problem+json'});
}
