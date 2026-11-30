import 'dart:io';
import 'dart:convert';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import 'paper_page.dart';
import 'package:path/path.dart' as p;

import '../data/library_backup.dart';
import '../data/selective_restore.dart';
import '../data/backup_envelope.dart';
import '../data/backup_credentials.dart';
import '../ai/key_vault.dart';
import '../ai/models.dart';
import 'backup_password.dart';
import 'book_storage_page.dart';
import 'original_identity_page.dart';
import 'selective_restore_dialog.dart';
import '../data/library_files.dart';
import '../data/reader_store.dart';
import '../data/library_content_usage.dart';

Future<PlatformFile?> chooseBackupFile() async {
  final selection = await FilePicker.platform.pickFiles(
    type: FileType.custom,
    allowedExtensions: ['bandu'],
    withData: false,
    withReadStream: true,
  );
  return selection?.files.single;
}

class LibraryMaintenancePage extends StatefulWidget {
  const LibraryMaintenancePage({
    super.key,
    required this.store,
    required this.root,
    required this.container,
    this.pickBackup = chooseBackupFile,
    this.saveFile = saveGeneratedFile,
    this.vault,
    this.restoreVaultFactory,
  });
  final ReaderStore store;
  final KeyVault? vault;
  final KeyVault Function(Directory)? restoreVaultFactory;
  final Directory root, container;
  final Future<PlatformFile?> Function() pickBackup;
  final Future<bool> Function(File) saveFile;
  @override
  State<LibraryMaintenancePage> createState() => _LibraryMaintenancePageState();
}

class _LibraryMaintenancePageState extends State<LibraryMaintenancePage> {
  Map<String, int>? _usage;
  LibraryContentUsage? _contentUsage;
  int _refreshGeneration = 0, _sharedOriginalPaths = 0;
  String _message = '';
  bool _busy = false, _restart = false;
  late final _backup = LibraryBackup(
    widget.store,
    widget.root,
    widget.container,
    restoreVaultFactory: widget.restoreVaultFactory,
  );
  late final _selective = SelectiveRestore(
    widget.store,
    widget.root,
    widget.container,
  );

  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    final generation = ++_refreshGeneration;
    try {
      final reader = LibraryContentUsageReader(widget.store);
      final sources = await reader.sources(widget.root);
      final usage = await libraryDiskUsage(
        widget.container,
        widget.root,
        sourceCategories: sources.categories,
      );
      final content = await reader.all(
        cancelled: () => !mounted || generation != _refreshGeneration,
      );
      if (mounted && generation == _refreshGeneration) {
        setState(() {
          _usage = usage;
          _contentUsage = content;
          _sharedOriginalPaths = sources.sharedOriginalPaths;
        });
      }
    } catch (_) {
      if (mounted && generation == _refreshGeneration) {
        setState(() => _message = '读取存储占用失败，请检查目录权限');
      }
    }
  }

  Future<void> _task(Future<void> Function(Directory) operation) async {
    if (_busy || _restart) return;
    setState(() {
      _busy = true;
      _message = '正在分块处理，请保持应用开启…';
    });
    final work = Directory(
      p.join(
        widget.root.path,
        '.maintenance',
        '${DateTime.now().microsecondsSinceEpoch}',
      ),
    );
    try {
      await work.create(recursive: true);
      await operation(work);
    } on RestoreActivationUncertain {
      if (mounted) {
        setState(() {
          _restart = true;
          _message = '恢复状态暂时无法确认。请完全退出并重新打开后核对书库。';
        });
      }
    } on FormatException catch (e) {
      if (mounted) setState(() => _message = '${e.message}，当前书库未切换');
    } catch (_) {
      if (mounted) setState(() => _message = '操作未完成，请检查可用空间、文件权限与备份格式。当前书库保留。');
    } finally {
      try {
        if (await work.exists()) await work.delete(recursive: true);
      } catch (_) {}
      if (mounted) {
        setState(() => _busy = false);
        await _refresh();
      }
    }
  }

  Future<BackupCredentials> _collectCredentials(String password) async {
    final rows = await widget.store
        .customSelect(
          'SELECT id,config FROM api_profiles ORDER BY id LIMIT 1001',
        )
        .get();
    if (rows.length > 1000) {
      throw const FormatException('接口数量超过含密钥备份上限，可使用不含密钥备份');
    }
    validateBackupCredentialProfiles(
      rows.map((row) => row.read<String>('id')).toSet(),
    );
    final vault =
        widget.vault ??
        SystemKeyVault(Directory(p.join(widget.root.path, 'secrets')));
    final values = <String, String>{};
    final captures = <CapturedCredential>[];
    final configs = <String, String>{};
    try {
      for (final row in rows) {
        final id = row.read<String>('id');
        final config = row.read<String>('config');
        final profile = ApiProfile.fromJson(
          jsonDecode(config) as Map<String, dynamic>,
        );
        profile.validate();
        if (profile.id != id) throw const FormatException('接口配置身份不匹配');
        configs[id] = config;
        final captured = await captureCredential(
          vault,
          profile.credentialStorageId,
        );
        captures.add(captured);
        if (captured.key != null) values[id] = captured.key!;
      }
      for (final captured in captures) {
        await captured.requireCurrent();
      }
      return BackupCredentials(values, password, profileConfigs: configs);
    } finally {
      values.clear();
    }
  }

  Future<void> _export(
    Directory work, {
    bool? json,
    String? password,
    bool includeCredentials = false,
  }) async {
    if (includeCredentials && (password == null || json != null)) {
      throw const FormatException('包含密钥的完整备份必须设置密码');
    }
    final credentials = includeCredentials
        ? await _collectCredentials(password!)
        : null;
    final credentialCount = credentials?.count ?? 0;
    var file = json == null
        ? await _backup.create(work, credentials: credentials)
        : await exportIdeas(widget.store, work, json: json);
    if (password != null) {
      if (mounted) setState(() => _message = '正在分块加密备份，请保持应用开启…');
      file = await encryptBackupEnvelope(
        file,
        File(p.join(work.path, 'library-encrypted.bandu')),
        password,
      );
    }
    if (mounted) {
      setState(
        () => _message = '文件已生成（${formatBytes(file.lengthSync())}），请选择保存位置',
      );
    }
    final saved = await widget.saveFile(file);
    if (mounted) {
      setState(
        () => _message = saved
            ? (includeCredentials
                  ? '已保存。包含 $credentialCount 份 API 密钥，受备份密码保护。'
                  : '已保存。备份和导出均不包含 API 密钥。')
            : '已取消保存',
      );
    }
  }

  Future<void> _restore(Directory work) async {
    final picked = await widget.pickBackup();
    if (picked == null) {
      if (mounted) setState(() => _message = '已取消');
      return;
    }
    final source = File(p.join(work.path, 'restore.bandu'));
    final stream =
        picked.readStream ??
        (picked.path == null ? null : File(picked.path!).openRead());
    if (stream == null) throw const FormatException('无法读取所选备份');
    final sink = source.openWrite();
    try {
      await sink.addStream(stream);
      await sink.flush();
    } finally {
      await sink.close();
    }
    if (mounted) setState(() => _message = '正在验证每个文件的 SHA-256 和数据库，请稍候…');
    var inspected = source;
    String? password;
    if (await isEncryptedBackup(source)) {
      if (!mounted) return;
      password = await askBackupPassword(context, confirm: false);
      if (password == null) {
        if (mounted) setState(() => _message = '已取消解锁，当前书库未切换');
        return;
      }
      if (mounted) setState(() => _message = '正在解密并验证备份，请保持应用开启…');
      inspected = await decryptBackupEnvelope(
        source,
        File(p.join(work.path, 'decrypted.bandu')),
        password,
      );
    }
    final preview = await _backup.inspect(inspected, password: password);
    var activated = false;
    try {
      if (!mounted) return;
      final confirm = await showDialog<String>(
        context: context,
        builder: (context) => AlertDialog(
          title: const Text('切换到恢复的书库？'),
          content: SingleChildScrollView(
            child: Text(
              '备份已校验：${preview.logicalBooks} 本书${preview.sourceVersions == preview.logicalBooks ? '' : '、${preview.sourceVersions} 个原文版本'}、${preview.ideas} 条点子，${formatBytes(preview.bytes)}。\n'
              '创建时间：${preview.metadata['created']}\n\n'
              '下次启动将使用恢复的书库。当前书库保留，不合并数据。'
              '${preview.includesCredentials ? '包含 ${preview.credentialsCount} 份 API 密钥；确认后只写入新的恢复书库，当前书库密钥保留。' : 'API 密钥需要重新填写；'}'
              '不会自动继续 AI 任务。\n\n'
              '也可选择性合并，逐书决定跳过、另存副本或替换指定书籍；先预览依赖，备份密钥不导入。',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(context, 'cancel'),
              child: const Text('取消'),
            ),
            OutlinedButton(
              key: const ValueKey('selective-restore'),
              onPressed: () => Navigator.pop(context, 'selective'),
              child: const Text('选择性合并'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(context, 'full'),
              child: const Text('确认恢复'),
            ),
          ],
        ),
      );
      if (confirm == 'selective') {
        preview.discardCredentials();
        if (!mounted) return;
        final prepared = await showSelectiveRestoreDialog(
          context,
          service: _selective,
          backup: preview,
        );
        if (prepared == null) {
          if (mounted) setState(() => _message = '已取消合并，当前书库未切换');
          return;
        }
        var mergedActivated = false;
        try {
          await _selective.activate(prepared.preview, prepared.review);
          mergedActivated = true;
          if (mounted) {
            setState(() {
              _restart = true;
              _message = '合并书库已验证并准备完成。请完全退出伴读，再重新打开。\n安卓请从最近任务划掉伴读后重开。原书库仍保留在本机；未导入备份密钥，不会自动继续 AI 任务。';
            });
          }
        } finally {
          prepared.preview.discardCredentials();
          if (!mergedActivated) {
            await _selective.discardPrepared(prepared.preview);
          }
        }
        return;
      }
      if (confirm != 'full') {
        if (mounted) setState(() => _message = '已取消恢复，当前书库未切换');
        return;
      }
      await _backup.activate(preview);
      activated = true;
      if (mounted) {
        setState(() {
          _restart = true;
          _message = '恢复已准备完成。请完全退出伴读，再重新打开。\n安卓请从最近任务划掉伴读后重开。原书库仍保留在本机。';
        });
      }
    } finally {
      preview.discardCredentials();
      if (!activated) {
        await _backup.discardPrepared(preview);
      }
    }
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !_busy && !_restart,
    child: PaperPage(
      appBar: AppBar(
        title: const Text('存储与备份'),
        automaticallyImplyLeading: !_busy && !_restart,
      ),
      body: Column(
        children: [
          if (_busy) const LinearProgressIndicator(),
          if (_message.isNotEmpty)
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(context).height * .3,
              ),
              child: SingleChildScrollView(
                padding: const EdgeInsets.all(16),
                child: SelectableText(_message),
              ),
            ),
          Expanded(
            child: ListView(
              key: const ValueKey('maintenance-content'),
              padding: const EdgeInsets.all(20),
              children: [
                Text('本机书库占用', style: Theme.of(context).textTheme.titleLarge),
                const SizedBox(height: 8),
                const Text('这是磁盘存储量，不是运行内存；包含保留的旧书库。统计期间的数据库写入可能带来少量变化。'),
                if (_usage != null) ...[
                  ListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('总计'),
                    trailing: Text(
                      formatBytes(_usage!.values.fold(0, (a, b) => a + b)),
                    ),
                  ),
                  for (final item in _usage!.entries)
                    ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      title: Text(item.key),
                      trailing: Text(formatBytes(item.value)),
                    ),
                ],
                const Text(
                  '原文路径按书架当前版本优先归类，其次为仅旧版、仅回收站；共用原文与封面只按实际文件计一次。保留书库不再并入当前书库明细，另存到书库外的导出文件不计入。',
                ),
                if (_sharedOriginalPaths > 0)
                  Text('$_sharedOriginalPaths 个原文路径有多本书或多个版本共用，可能同时关联旧版或回收站。'),
                if (_contentUsage case final content?) ...[
                  const SizedBox(height: 16),
                  Text(
                    '当前书库数据库内容分类',
                    key: const ValueKey('library-content-heading'),
                    style: Theme.of(context).textTheme.titleMedium,
                  ),
                  const Text(
                    '以下为已保存文本的 UTF-8 字节与图片 BLOB 载荷，不含 SQLite 页、索引、数值字段及页开销；不与磁盘总计相加。旧版和回收站归属均包含在各行合计中，公共记录只计一次。',
                  ),
                  for (final item in content.categories.entries)
                    ListTile(
                      key: ValueKey('library-content-${item.key}'),
                      contentPadding: EdgeInsets.zero,
                      title: Text(item.key),
                      subtitle: Text(
                        [
                          for (final scope in databaseContentScopes)
                            '$scope ${formatBytes(item.value[scope] ?? 0)}',
                        ].join(' · '),
                      ),
                      trailing: Text(
                        formatBytes(item.value.values.fold(0, (a, b) => a + b)),
                      ),
                    ),
                ],
                TextButton.icon(
                  onPressed: _busy || _restart ? null : _refresh,
                  icon: const Icon(Icons.refresh),
                  label: const Text('刷新占用'),
                ),
                OutlinedButton.icon(
                  onPressed: _busy || _restart
                      ? null
                      : () => Navigator.push<void>(
                          context,
                          MaterialPageRoute(
                            builder: (_) => BookStoragePage(
                              store: widget.store,
                              root: widget.root,
                            ),
                          ),
                        ),
                  icon: const Icon(Icons.storage_outlined),
                  label: const Text('逐书存储与缓存'),
                ),
                OutlinedButton.icon(
                  onPressed: _busy || _restart
                      ? null
                      : () => Navigator.push<void>(
                          context,
                          MaterialPageRoute(
                            builder: (_) => OriginalIdentityPage(
                              store: widget.store,
                              originals: Directory(
                                p.join(widget.root.path, 'originals'),
                              ),
                            ),
                          ),
                        ),
                  icon: const Icon(Icons.find_in_page_outlined),
                  label: const Text('核对旧书文件'),
                ),
                const Divider(),
                const Text(
                  '完整备份包含原书、阅读进度、划线、已读索引、每书设置、API 配置（默认不含密钥）、解释版本、追问、点子、讨论、总结与草稿。图片缓存和升级快照不重复打包。',
                ),
                const SizedBox(height: 12),
                const Text(
                  '备份使用 .bandu 文件，逐文件校验 SHA-256，不压缩；需预留数据库快照、备份包及目标文件的空间。恢复另需解包空间，原书库不会被覆盖。',
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 12,
                  runSpacing: 12,
                  children: [
                    FilledButton.icon(
                      key: const ValueKey('create-backup'),
                      onPressed: _busy || _restart
                          ? null
                          : () => _task((work) => _export(work)),
                      icon: const Icon(Icons.archive_outlined),
                      label: const Text('导出完整备份'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('create-encrypted-backup'),
                      onPressed: _busy || _restart
                          ? null
                          : () async {
                              final password = await askBackupPassword(
                                context,
                                confirm: true,
                              );
                              if (password != null && mounted) {
                                await _task(
                                  (work) => _export(work, password: password),
                                );
                              }
                            },
                      icon: const Icon(Icons.lock_outline),
                      label: const Text('创建密码备份（无密钥）'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('create-credential-backup'),
                      onPressed: _busy || _restart
                          ? null
                          : () async {
                              final password = await askBackupPassword(
                                context,
                                confirm: true,
                                includesCredentials: true,
                              );
                              if (password != null && mounted) {
                                await _task(
                                  (work) => _export(
                                    work,
                                    password: password,
                                    includeCredentials: true,
                                  ),
                                );
                              }
                            },
                      icon: const Icon(Icons.vpn_key_outlined),
                      label: const Text('创建密码备份（包含密钥）'),
                    ),
                    OutlinedButton.icon(
                      onPressed: _busy || _restart
                          ? null
                          : () => _task(_restore),
                      icon: const Icon(Icons.restore),
                      label: const Text('从备份恢复'),
                    ),
                  ],
                ),
                const SizedBox(height: 24),
                Text('导出灵感', style: Theme.of(context).textTheme.titleLarge),
                const Text(
                  '导出全部书籍的原始点子、带入片段和讨论／总结的所有版本。Markdown 便于阅读，JSON 便于自行整理；完整恢复请使用备份包。',
                ),
                Wrap(
                  spacing: 12,
                  children: [
                    TextButton(
                      onPressed: _busy || _restart
                          ? null
                          : () => _task((work) => _export(work, json: false)),
                      child: const Text('导出 Markdown'),
                    ),
                    TextButton(
                      onPressed: _busy || _restart
                          ? null
                          : () => _task((work) => _export(work, json: true)),
                      child: const Text('导出 JSON'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ],
      ),
    ),
  );
}
