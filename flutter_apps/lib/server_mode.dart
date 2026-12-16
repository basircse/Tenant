import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:path_provider/path_provider.dart';
import 'package:tms_server/tms_server.dart';

/// True in the server phone's build: `--dart-define=TMS_SERVER=true`. Such a build also sets
/// `--dart-define=TMS_API_URL=http://127.0.0.1:8980` so its own screens use the local server.
const serverMode = bool.fromEnvironment('TMS_SERVER');

/// Port the phone server listens on; client apps use `http://<server phone>:8980`.
const serverPort = 8980;

TmsServer? _server;

/// Starts the embedded TMS server: the database and uploaded files live in the app's private
/// storage. Safe to call more than once.
Future<void> startLocalServer() async {
  if (_server != null) return;
  final dir = await getApplicationSupportDirectory();
  final files = Directory('${dir.path}${Platform.pathSeparator}files')..createSync(recursive: true);
  final server = TmsServer.open(dbPath: '${dir.path}${Platform.pathSeparator}tms.db', filesDir: files.path);
  await server.listen(port: serverPort);
  _server = server;
  debugPrint('TMS server listening on port $serverPort');
}
