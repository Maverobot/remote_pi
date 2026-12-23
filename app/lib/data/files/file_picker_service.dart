import 'dart:typed_data';

import 'package:app/domain/session_state.dart';
import 'package:file_selector/file_selector.dart';
import 'package:flutter/foundation.dart'
    show TargetPlatform, defaultTargetPlatform;
import 'package:flutter/services.dart' show MethodChannel, PlatformException;
import 'package:mime/mime.dart';

/// Bytes live only in the composer and outgoing request, not the chat cache.
class PickedFile {
  const PickedFile({
    required this.name,
    required this.mime,
    required this.bytes,
  });

  final String name;
  final String mime;
  final Uint8List bytes;

  MessageFile get metadata =>
      MessageFile(name: name, mime: mime, size: bytes.length);
}

/// A selection is metadata only until the composer approves a byte limit.
class SelectedFile {
  SelectedFile({
    required this.name,
    required String? mime,
    required this.size,
    required this.read,
  }) : mime = mime != null && mime.isNotEmpty
           ? mime
           : lookupMimeType(name) ?? 'application/octet-stream';

  final String name;
  final String mime;
  final int? size;
  final Future<Uint8List> Function(int maxBytes) read;
}

class FileTooLargeException implements Exception {
  const FileTooLargeException();
}

abstract interface class IFilePickerService {
  /// A null item reports a metadata query failure without losing its siblings.
  Future<List<SelectedFile?>> pick();
}

class FilePickerService implements IFilePickerService {
  const FilePickerService({this.select});

  final Future<List<XFile>> Function()? select;
  static const _channel = MethodChannel('remote_pi/files');

  @override
  Future<List<SelectedFile?>> pick() async {
    if (select == null && defaultTargetPlatform == TargetPlatform.android) {
      final files = await _channel.invokeListMethod<Object?>('pick');
      return [for (final item in files ?? const []) _androidFileOrNull(item)];
    }
    // iOS file_selector returns paths from UIDocumentPicker, not bytes.
    return [
      for (final file in await (select ?? openFiles)())
        SelectedFile(
          name: file.name,
          mime: file.mimeType,
          size: await file.length(),
          read: (_) => file.readAsBytes(),
        ),
    ];
  }

  static String _uriBasename(String uri) {
    // Document IDs can contain encoded directory separators. Decode once,
    // then keep only the basename; never rewrite its extension from MIME.
    String segment;
    try {
      segment = Uri.tryParse(uri)?.pathSegments.lastOrNull ?? '';
    } on FormatException {
      // Malformed percent-encoding in the document ID.
      segment = '';
    }
    final name = segment
        .split(RegExp(r'[/\\]'))
        .last
        .replaceAll(RegExp(r'[\x00-\x1f\x7f]'), '')
        .trim();
    return name.isEmpty || name == '.' || name == '..' ? 'file' : name;
  }

  /// One malformed item must not discard its valid siblings.
  static SelectedFile? _androidFileOrNull(Object? item) {
    if (item is! Map<Object?, Object?>) return null;
    try {
      return _androidFile(item);
    } on Object {
      return null;
    }
  }

  static SelectedFile _androidFile(Map<Object?, Object?> item) {
    final name = item['name'] as String?;
    final size = item['size'] as int?;
    return SelectedFile(
      name: name == null || name.trim().isEmpty
          ? _uriBasename(item['uri'] as String)
          : name,
      mime: item['mime'] as String?,
      size: size != null && size >= 0 ? size : null,
      read: (maxBytes) async {
        try {
          final bytes = await _channel.invokeMethod<Uint8List>('read', {
            'uri': item['uri'],
            'maxBytes': maxBytes,
          });
          if (bytes == null) throw const FormatException('Missing file data');
          return bytes;
        } on PlatformException catch (error) {
          if (error.code == 'too_large') throw const FileTooLargeException();
          rethrow;
        }
      },
    );
  }
}
