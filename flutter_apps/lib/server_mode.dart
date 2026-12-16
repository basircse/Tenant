import 'dart:async';
import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:path_provider/path_provider.dart';
import 'package:tms_server/tms_server.dart';

/// True in the server phone's build: `--dart-define=TMS_SERVER=true`. Such a build also sets
/// `--dart-define=TMS_API_URL=http://127.0.0.1:8980` so its own screens use the local server.
const serverMode = bool.fromEnvironment('TMS_SERVER');

/// Port the phone server listens on; client apps use `http://<server phone>:8980`.
const serverPort = 8980;

/// Starts the TMS server and waits until it answers.
///
/// On Android it runs inside a foreground service ("TMS server is running" notification), in
/// its own background isolate, so it keeps serving the other phones when this app is in the
/// background or swiped away, and starts again after a reboot. Elsewhere (desktop testing) it
/// runs inside the app.
Future<void> startLocalServer() async {
  if (Platform.isAndroid) {
    FlutterForegroundTask.initCommunicationPort();
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'tms_server',
        channelName: 'TMS server',
        channelDescription: 'Shown while this phone serves the TMS apps',
        onlyAlertOnce: true,
      ),
      iosNotificationOptions: const IOSNotificationOptions(showNotification: false),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: true,
        autoRunOnMyPackageReplaced: true,
        allowWakeLock: true,
        allowWifiLock: true,
        allowAutoRestart: true,
      ),
    );
    if (await FlutterForegroundTask.checkNotificationPermission() != NotificationPermission.granted) {
      await FlutterForegroundTask.requestNotificationPermission();
    }
    if (!await FlutterForegroundTask.isRunningService) {
      await FlutterForegroundTask.startService(
        serviceId: 8980,
        serviceTypes: [ForegroundServiceTypes.specialUse],
        notificationTitle: 'TMS server is running',
        notificationText: 'Other phones can use the TMS apps while this stays on.',
        callback: serverTaskCallback,
      );
    }
  } else {
    await _ServerHost.instance.start();
  }
  await _waitUntilUp();
}

/// Polls the health check for up to 20 seconds (opening the database can take a moment).
Future<void> _waitUntilUp() async {
  final client = HttpClient()..connectionTimeout = const Duration(seconds: 1);
  try {
    for (var i = 0; i < 100; i++) {
      try {
        final res = await (await client.getUrl(Uri.parse('http://127.0.0.1:$serverPort/actuator/health'))).close();
        await res.drain<void>();
        if (res.statusCode == 200) return;
      } catch (_) {
        // Not listening yet.
      }
      await Future<void>.delayed(const Duration(milliseconds: 200));
    }
    debugPrint('TMS server did not answer in time');
  } finally {
    client.close(force: true);
  }
}

/// Whether Android lets the server run without battery restrictions.
Future<bool> serverUnrestricted() =>
    Platform.isAndroid ? FlutterForegroundTask.isIgnoringBatteryOptimizations : Future.value(true);

/// Asks Android to stop restricting the server's battery use.
Future<void> requestServerUnrestricted() async {
  if (Platform.isAndroid) await FlutterForegroundTask.requestIgnoreBatteryOptimization();
}

/// Entry point of the foreground service's background isolate.
@pragma('vm:entry-point')
void serverTaskCallback() => FlutterForegroundTask.setTaskHandler(_ServerTask());

class _ServerTask extends TaskHandler {
  @override
  Future<void> onStart(DateTime timestamp, TaskStarter starter) => _ServerHost.instance.start();

  @override
  void onRepeatEvent(DateTime timestamp) {}

  @override
  Future<void> onDestroy(DateTime timestamp, bool isTimeout) => _ServerHost.instance.stop();
}

/// Owns the running server; restarts it after a backup has been restored.
class _ServerHost {
  _ServerHost._();

  static final instance = _ServerHost._();

  TmsServer? _server;

  Future<void> start() async {
    if (_server != null) return;
    final dir = await getApplicationSupportDirectory();
    final sep = Platform.pathSeparator;
    final files = Directory('${dir.path}${sep}files')..createSync(recursive: true);
    final server = TmsServer.open(dbPath: '${dir.path}${sep}tms.db', filesDir: files.path);
    server.admin.onRestoreStaged = () => unawaited(_restart());
    await server.listen(port: serverPort);
    _server = server;
    debugPrint('TMS server listening on port $serverPort');
  }

  Future<void> stop() async {
    final server = _server;
    _server = null;
    await server?.close();
  }

  Future<void> _restart() async {
    await stop();
    await start();
  }
}
