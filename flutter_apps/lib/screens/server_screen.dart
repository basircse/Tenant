import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../server_mode.dart';
import '../widgets/common.dart';

/// The server phone's own page (server-mode builds, administrators): where other phones
/// connect, background running, and backups.
class ServerScreen extends StatefulWidget {
  const ServerScreen({super.key});

  @override
  State<ServerScreen> createState() => _ServerScreenState();
}

class _ServerScreenState extends State<ServerScreen> {
  Map<String, dynamic>? _info;
  bool? _unrestricted;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final info = asJson(await context.read<Session>().api.get('/api/server/info'));
      final unrestricted = await serverUnrestricted();
      if (mounted) {
        setState(() {
          _info = info;
          _unrestricted = unrestricted;
          _error = null;
        });
      }
    } on ApiException catch (e) {
      if (mounted) setState(() => _error = e.message);
    }
  }

  Future<void> _allowBackground() async {
    await requestServerUnrestricted();
    await _load();
  }

  Future<void> _saveBackup() async {
    final api = context.read<Session>().api;
    Download? backup;
    final ok = await runApi(context, () async => backup = await api.download('/api/server/backup'));
    if (!ok || backup == null || !mounted) return;
    final path = await FilePicker.platform.saveFile(
      dialogTitle: tr('Save backup'),
      fileName: backup!.fileName,
      bytes: backup!.bytes,
    );
    if (path != null && mounted) showSnack(context, tr('Backup saved'));
  }

  Future<void> _restore() async {
    final session = context.read<Session>();
    final picked = await FilePicker.platform.pickFiles(
      type: FileType.custom,
      allowedExtensions: ['zip'],
      withData: true,
    );
    final file = picked?.files.single;
    if (file?.bytes == null || !mounted) return;
    final sure = await confirmDialog(
      context,
      tr('Restore backup'),
      tr(
        'All current data on this server will be replaced by the backup "{name}". Everyone will be signed out. Continue?',
        {'name': file!.name},
      ),
      confirm: tr('Restore'),
      destructive: true,
    );
    if (!sure || !mounted) return;
    final ok = await runApi(
      context,
      () => session.api.upload('/api/server/restore', bytes: file.bytes!, fileName: file.name),
    );
    if (!ok || !mounted) return;
    showSnack(context, tr('Backup restored. Sign in again.'));
    await Future<void>.delayed(const Duration(seconds: 3));
    await session.logout();
  }

  void _copy(String text) {
    Clipboard.setData(ClipboardData(text: text));
    showSnack(context, tr('Copied'));
  }

  @override
  Widget build(BuildContext context) {
    final info = _info;
    if (_error != null) return EmptyState(icon: Icons.error_outline, message: _error!);
    if (info == null) return const Center(child: CircularProgressIndicator());
    final tailscale = List<String>.from(info['tailscale'] ?? const []);
    final local = List<String>.from(info['local'] ?? const []);
    final backups = List<String>.from(info['backups'] ?? const []);
    return RefreshIndicator(
      onRefresh: _load,
      child: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          InfoCard(
            title: tr('Address for the other phones'),
            children: [
              if (tailscale.isEmpty)
                ListTile(
                  leading: const Icon(Icons.warning_amber, color: Colors.orange),
                  title: Text(tr('Tailscale is not connected on this phone')),
                  subtitle: Text(tr('Open the Tailscale app, sign in and switch it on, then pull down to refresh.')),
                ),
              for (final a in tailscale)
                ListTile(
                  leading: const Icon(Icons.vpn_lock),
                  title: SelectableText(a),
                  subtitle: Text(tr('Tailscale: works from any network')),
                  trailing: IconButton(icon: const Icon(Icons.copy), onPressed: () => _copy(a)),
                ),
              for (final a in local)
                ListTile(
                  leading: const Icon(Icons.wifi),
                  title: SelectableText(a),
                  subtitle: Text(tr('Same Wi-Fi only')),
                  trailing: IconButton(icon: const Icon(Icons.copy), onPressed: () => _copy(a)),
                ),
            ],
          ),
          const SizedBox(height: 12),
          InfoCard(
            title: tr('Running in the background'),
            children: [
              ListTile(
                leading: Icon(
                  _unrestricted == true ? Icons.check_circle : Icons.battery_alert,
                  color: _unrestricted == true ? Colors.green : Colors.orange,
                ),
                title: Text(
                  _unrestricted == true
                      ? tr('Battery optimisation is off for TMS')
                      : tr('Android may stop the server to save battery'),
                ),
                subtitle: Text(
                  tr('Keep this phone charged and connected. The other phones cannot work while it is off.'),
                ),
                trailing: _unrestricted == true
                    ? null
                    : FilledButton(onPressed: _allowBackground, child: Text(tr('Allow'))),
              ),
            ],
          ),
          const SizedBox(height: 12),
          InfoCard(
            title: tr('Backups'),
            children: [
              InfoRow(tr('Last automatic backup'), fmtDateTime(parseDate(info['lastBackup'])?.toLocal())),
              InfoRow(tr('Kept on this phone'), '${backups.length}'),
              Padding(
                padding: const EdgeInsets.all(12),
                // One literal: the Bangla checker reads single string literals.
                child: Text(
                  tr(
                    'A backup is made every day. Save one regularly to Google Drive or another phone: if this phone is lost, the data can only come back from a saved backup.',
                  ),
                ),
              ),
              Padding(
                padding: const EdgeInsets.fromLTRB(12, 0, 12, 12),
                child: Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.icon(
                      onPressed: _saveBackup,
                      icon: const Icon(Icons.save_alt),
                      label: Text(tr('Save backup')),
                    ),
                    OutlinedButton.icon(
                      onPressed: _restore,
                      icon: const Icon(Icons.restore),
                      label: Text(tr('Restore backup')),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }
}
