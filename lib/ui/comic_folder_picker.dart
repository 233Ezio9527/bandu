import 'dart:io';
import 'dart:async';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;

import '../core/comic_folder_worker.dart';
import '../data/comic_folder_import.dart';

class ComicFolderSelection {
  const ComicFolderSelection(this.name, {this.directory, this.tree});
  final String name;
  final String? directory, tree;
}

class ComicFolderPicker {
  ComicFolderPicker({bool? android}) : android = android ?? Platform.isAndroid;
  final bool android;
  static const _channel = MethodChannel('dev.bandu/comic_folder');
  Future<ComicFolderSelection?> pick() async {
    if (android) {
      final result = await _channel.invokeMapMethod<String, dynamic>('pick');
      return result == null
          ? null
          : ComicFolderSelection(
              result['name'] as String? ?? '图片文件夹',
              tree: result['uri'] as String,
            );
    }
    final directory = await FilePicker.platform.getDirectoryPath(
      dialogTitle: '选择漫画图片文件夹',
    );
    return directory == null
        ? null
        : ComicFolderSelection(p.basename(directory), directory: directory);
  }

  Future<void> run(
    ComicFolderImportJob job,
    ComicFolderSelection selection,
    String destination,
    void Function(ComicFolderProgress) progress,
  ) async {
    final token = '${DateTime.now().microsecondsSinceEpoch}';
    job.cancelPlatform = () {
      unawaited(
        _channel
            .invokeMethod<void>('cancel', {'job': token})
            .catchError((Object _) {}),
      );
    };
    _channel.setMethodCallHandler((call) async {
      if (call.method != 'progress') return;
      final m = call.arguments as Map;
      if (m['job'] != token) return;
      progress(
        ComicFolderProgress(
          m['files'] as int,
          m['totalFiles'] as int,
          m['bytes'] as int,
          m['totalBytes'] as int,
          scanning: m['scanning'] as bool,
        ),
      );
    });
    try {
      await _channel.invokeMethod<void>('pack', {
        'uri': selection.tree,
        'path': destination,
        'job': token,
      });
    } finally {
      job.cancelPlatform = null;
      _channel.setMethodCallHandler(null);
    }
  }
}
