import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:shelf/shelf.dart';
import 'package:sqlite3/open.dart';
import 'package:tms_server/tms_server.dart';

/// On Windows, tests use the SQLite that ships with Windows (the app bundles its own on Android).
void useSystemSqlite() {
  if (Platform.isWindows) open.overrideFor(OperatingSystem.windows, () => DynamicLibrary.open('winsqlite3.dll'));
}

/// A fresh in-memory server and a tiny JSON client for it.
class TestServer {
  TestServer() : server = TmsServer.open(dbPath: ':memory:', filesDir: Directory.systemTemp.path);

  /// A server on a real database file, as on the phone.
  TestServer.onDisk(String dbPath, String filesDir) : server = TmsServer.open(dbPath: dbPath, filesDir: filesDir);

  TmsServer server;

  Future<Res> call(String method, String path, {Object? body, String? token}) async {
    final response = await server.handler(Request(
      method,
      Uri.parse('http://localhost$path'),
      body: body == null ? null : jsonEncode(body),
      headers: {
        if (body != null) 'content-type': 'application/json',
        if (token != null) 'authorization': 'Bearer $token',
      },
    ));
    final text = await response.readAsString();
    return Res(response.statusCode, text.isEmpty ? null : jsonDecode(text));
  }

  /// Sends one file as multipart/form-data field `file`, like the apps' ApiClient.upload.
  Future<Res> upload(String path, List<int> bytes, String fileName,
      {Map<String, String> fields = const {}, String? token, String partType = 'application/octet-stream'}) async {
    const boundary = 'test-boundary-123';
    final body = BytesBuilder();
    void text(String s) => body.add(utf8.encode(s));
    fields.forEach((k, v) => text('--$boundary\r\ncontent-disposition: form-data; name="$k"\r\n\r\n$v\r\n'));
    text('--$boundary\r\ncontent-type: $partType\r\n'
        'content-disposition: form-data; name="file"; filename="$fileName"\r\n\r\n');
    body.add(bytes);
    text('\r\n--$boundary--\r\n');
    final response = await server.handler(Request('POST', Uri.parse('http://localhost$path'),
        body: body.takeBytes(),
        headers: {
          'content-type': 'multipart/form-data; boundary=$boundary',
          if (token != null) 'authorization': 'Bearer $token',
        }));
    final out = await response.readAsString();
    return Res(response.statusCode, out.isEmpty ? null : jsonDecode(out));
  }

  /// A raw response (file downloads).
  Future<Response> raw(String path, {String? token}) async => server.handler(Request('GET', Uri.parse('http://localhost$path'),
      headers: {if (token != null) 'authorization': 'Bearer $token'}));

  Future<Res> get(String path, {String? token}) => call('GET', path, token: token);
  Future<Res> delete(String path, {String? token}) => call('DELETE', path, token: token);
  Future<Res> post(String path, Object? body, {String? token}) => call('POST', path, body: body ?? {}, token: token);
  Future<Res> put(String path, Object? body, {String? token}) => call('PUT', path, body: body, token: token);

  /// Sets up the business with admin `owner` / `Owner1234`.
  Future<void> setUp() async {
    final r = await post('/api/auth/signup', {
      'organizationName': 'Rahman Properties',
      'name': 'Abdur Rahman',
      'username': 'owner',
      'password': 'Owner1234',
      'mobile': '01711000000',
    });
    if (r.status != 201) throw StateError('setup failed: ${r.body}');
  }

  /// Signs in and returns the token response.
  Future<Map<String, dynamic>> login(String username, String password) async {
    final r = await post('/api/auth/login', {'identifier': username, 'password': password, 'deviceKey': 'test'});
    if (r.status != 200) throw StateError('login failed: ${r.status} ${r.body}');
    return r.json;
  }

  Future<String> token(String username, String password) async => (await login(username, password))['accessToken'];
}

class Res {
  Res(this.status, this.body);

  final int status;
  final dynamic body;

  Map<String, dynamic> get json => body as Map<String, dynamic>;

  @override
  String toString() => '$status $body';
}
