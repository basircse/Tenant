import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:http_parser/http_parser.dart';
import 'package:mime/mime.dart';
import 'package:path/path.dart' as p;
import 'package:shelf/shelf.dart';

import '../http/api_error.dart';
import '../http/router.dart';
import '../util.dart';

/// One uploaded multipart request: the `file` part and any text fields.
class Upload {
  Upload(this.bytes, this.fileName, this.declaredType, this.fields);

  final Uint8List bytes;
  final String? fileName;
  final String? declaredType;
  final Map<String, String> fields;
}

/// Uploaded documents and photos, stored under `<dir>/<org id>/<random id>`; the database keeps
/// the key `<org id>/<random id>`. Client file names never become paths.
class FileStore {
  FileStore(this.dir);

  final String dir;

  static const maxBytes = 10 * 1024 * 1024;
  static const _allowed = {'application/pdf', 'image/jpeg', 'image/png', 'image/webp'};
  static final _uuid = RegExp(r'^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$');

  /// Reads a multipart/form-data request. A missing `file` part is a 400, an oversized
  /// request a 413, as on the cloud server.
  static Future<Upload> read(Req req, {int limit = maxBytes + 1024 * 1024}) async {
    final type = req.raw.headers['content-type'];
    final boundary = type == null ? null : MediaType.parse(type).parameters['boundary'];
    if (type == null || !type.toLowerCase().startsWith('multipart/form-data') || boundary == null) {
      throw ApiError.badRequest('Send the file as multipart/form-data field "file"');
    }
    final fields = <String, String>{};
    Uint8List? bytes;
    String? fileName;
    String? partType;
    var total = 0;
    try {
      await for (final part in req.raw.read().transform(MimeMultipartTransformer(boundary))) {
        final disposition = part.headers['content-disposition'] ?? '';
        final name = _param(disposition, 'name');
        final builder = BytesBuilder(copy: false);
        await for (final chunk in part) {
          total += chunk.length;
          if (total > limit) throw _tooLarge();
          builder.add(chunk);
        }
        if (name == 'file' && bytes == null) {
          bytes = builder.takeBytes();
          fileName = _param(disposition, 'filename');
          partType = part.headers['content-type'];
        } else if (name != null) {
          fields[name] = utf8.decode(builder.takeBytes(), allowMalformed: true);
        }
      }
    } on MimeMultipartException {
      throw ApiError.badRequest('Send the file as multipart/form-data field "file"');
    }
    if (bytes == null) throw ApiError.badRequest('Send the file as multipart/form-data field "file"');
    return Upload(bytes, fileName, partType, fields);
  }

  static String? _param(String header, String name) =>
      RegExp('(?:^|;)\\s*$name="([^"]*)"', caseSensitive: false).firstMatch(header)?.group(1);

  static ApiError _tooLarge() => ApiError(413, 'The file is too large (maximum 10 MB)', code: 'FILE_TOO_LARGE');

  /// Checks size and type; returns the content type to store. A part sent without a type (the
  /// apps send `application/octet-stream`) is accepted when its bytes are an allowed type.
  static String check(Upload u) {
    if (u.bytes.isEmpty) throw ApiError(400, 'Choose a file to upload', code: 'FILE_EMPTY');
    if (u.bytes.length > maxBytes) throw _tooLarge();
    final sniffed = sniff(u.bytes);
    var declared = (u.declaredType ?? '').split(';').first.trim().toLowerCase();
    if (declared == 'image/jpg' || declared == 'image/pjpeg') declared = 'image/jpeg';
    final untyped = declared.isEmpty || declared == 'application/octet-stream';
    if (sniffed == null || (!untyped && (declared != sniffed || !_allowed.contains(declared)))) {
      throw ApiError(400, 'Only PDF, JPEG, PNG or WebP files can be uploaded', code: 'FILE_TYPE');
    }
    return sniffed;
  }

  static String? sniff(List<int> b) {
    bool starts(List<int> sig, [int offset = 0]) {
      if (b.length < offset + sig.length) return false;
      for (var i = 0; i < sig.length; i++) {
        if (b[offset + i] != sig[i]) return false;
      }
      return true;
    }

    if (starts(ascii.encode('%PDF-'))) return 'application/pdf';
    if (starts([0xFF, 0xD8, 0xFF])) return 'image/jpeg';
    if (starts([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A])) return 'image/png';
    if (starts(ascii.encode('RIFF')) && starts(ascii.encode('WEBP'), 8)) return 'image/webp';
    return null;
  }

  /// The client's file name made safe to show: last path segment, no control or reserved
  /// characters, at most 255 characters; null when nothing useful is left.
  static String? cleanName(String? name) {
    if (name == null) return null;
    var n = name.replaceAll('\\', '/');
    n = n.substring(n.lastIndexOf('/') + 1);
    n = n.replaceAll(RegExp(r'[\x00-\x1f\x7f"<>|:*?;]'), '').trim();
    if (n.isEmpty || n == '.' || n == '..') return null;
    return n.length > 255 ? n.substring(n.length - 255) : n;
  }

  /// Saves new bytes for [orgId] and returns the key.
  String save(String orgId, List<int> bytes) {
    final id = newId();
    final file = File(p.join(dir, orgId, id));
    file.parent.createSync(recursive: true);
    file.writeAsBytesSync(bytes, flush: true);
    return '$orgId/$id';
  }

  /// The stored file for [key], if it exists and belongs to [orgId].
  File? open(String orgId, String? key) {
    if (key == null) return null;
    final parts = key.split('/');
    if (parts.length != 2 || parts[0] != orgId || !_uuid.hasMatch(parts[0]) || !_uuid.hasMatch(parts[1])) {
      return null;
    }
    final file = File(p.join(dir, parts[0], parts[1]));
    return file.existsSync() ? file : null;
  }

  void delete(String? key) {
    if (key == null) return;
    final parts = key.split('/');
    if (parts.length != 2 || !_uuid.hasMatch(parts[0]) || !_uuid.hasMatch(parts[1])) return;
    try {
      File(p.join(dir, parts[0], parts[1])).deleteSync();
    } on FileSystemException {
      // Already gone.
    }
  }

  /// The name a downloaded file gets: the original name with the right extension, or the
  /// record's name cleaned up.
  static String downloadName(String? originalName, String baseName, String? contentType) {
    final ext = switch (contentType) {
      'application/pdf' => 'pdf',
      'image/jpeg' => 'jpg',
      'image/png' => 'png',
      'image/webp' => 'webp',
      _ => 'bin',
    };
    final name = cleanName(originalName);
    if (name == null) {
      final base = baseName.replaceAll(RegExp(r'[^\p{L}\p{N} ._-]', unicode: true), '').trim();
      return '${base.isEmpty ? 'file' : base}.$ext';
    }
    final lower = name.toLowerCase();
    if (lower.endsWith('.$ext') || (ext == 'jpg' && lower.endsWith('.jpeg'))) return name;
    return '$name.$ext';
  }

  /// A file download response with a Content-Disposition the apps can read the name from.
  static Response download(List<int> bytes, String contentType, String fileName) => Response.ok(bytes, headers: {
        'content-type': contentType,
        'content-length': '${bytes.length}',
        'content-disposition': disposition(fileName),
      });

  static String disposition(String fileName) {
    final isAscii = fileName.codeUnits.every((c) => c >= 0x20 && c < 0x7f && c != 0x22 && c != 0x5c);
    if (isAscii) return 'attachment; filename="$fileName"';
    final encoded = StringBuffer();
    for (final b in utf8.encode(fileName)) {
      final c = String.fromCharCode(b);
      if (RegExp(r"[A-Za-z0-9!#$&+\-.^_`|~]").hasMatch(c) && b < 0x80) {
        encoded.write(c);
      } else {
        encoded.write('%${b.toRadixString(16).toUpperCase().padLeft(2, '0')}');
      }
    }
    return "attachment; filename*=UTF-8''$encoded";
  }
}
