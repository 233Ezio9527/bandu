part of 'reader_store.dart';

class LocalFontEntry {
  const LocalFontEntry(this.id, this.name, this.size);
  final String id, name;
  final int size;
}

extension LocalFonts on ReaderStore {
  Future<void> _createLocalFonts() => customStatement(
    '''CREATE TABLE local_fonts (
    id TEXT PRIMARY KEY, name TEXT NOT NULL, bytes BLOB NOT NULL) WITHOUT ROWID''',
  );

  Future<List<LocalFontEntry>> localFonts() async => [
    for (final row in await customSelect(
      'SELECT id,name,length(bytes) n FROM local_fonts ORDER BY name,id LIMIT 128',
    ).get())
      LocalFontEntry(
        row.read<String>('id'),
        row.read<String>('name'),
        row.read<int>('n'),
      ),
  ];

  Future<LocalFontEntry> importLocalFont(String name, Uint8List bytes) async {
    final label = name.trim();
    if (label.isEmpty ||
        label.length > 120 ||
        label.contains(RegExp(r'[\x00-\x1f]'))) {
      throw ArgumentError('字体名称需要 1–120 个字符');
    }
    validateLocalFont(bytes);
    final id = 'local:${sha256.convert(bytes)}';
    return transaction(() async {
      final old = await customSelect(
        'SELECT name,length(bytes) n FROM local_fonts WHERE id=?',
        variables: [Variable(id)],
      ).getSingleOrNull();
      if (old != null) {
        return LocalFontEntry(id, old.read<String>('name'), old.read<int>('n'));
      }
      final totals = await customSelect(
        'SELECT count(*) n,COALESCE(sum(length(bytes)),0) size FROM local_fonts',
      ).getSingle();
      if (totals.read<int>('n') >= 128 ||
          totals.read<int>('size') + bytes.length > localFontCollectionBytes) {
        throw StateError('字体库已达上限（128 个／256 MiB），请先移除不再使用的字体');
      }
      await customStatement('INSERT INTO local_fonts VALUES(?,?,?)', [
        id,
        label,
        bytes,
      ]);
      return LocalFontEntry(id, label, bytes.length);
    });
  }

  Future<Uint8List> localFontBytes(String id) async {
    if (!isLocalFont(id)) throw ArgumentError('字体标识无效');
    final row = await customSelect(
      'SELECT bytes FROM local_fonts WHERE id=? AND length(bytes)<=?',
      variables: [Variable(id), Variable(localFontMaxBytes)],
    ).getSingleOrNull();
    if (row == null) throw StateError('本地字体已缺失，请重新导入或选择系统字体');
    final bytes = row.read<Uint8List>('bytes');
    if ('local:${sha256.convert(bytes)}' != id) {
      throw const FormatException('字体校验失败');
    }
    validateLocalFont(bytes);
    return bytes;
  }

  Future<void> removeLocalFont(String id) => transaction(() async {
    if (!isLocalFont(id)) throw ArgumentError('字体标识无效');
    final used = await customSelect(
      '''SELECT 1 FROM reading_options WHERE instr(config,?)>0
      UNION ALL SELECT 1 FROM companion_templates WHERE instr(config,?)>0 LIMIT 1''',
      variables: [Variable(id), Variable(id)],
    ).get();
    if (used.isNotEmpty) throw StateError('仍有书籍或模板使用此字体，请先改用其他字体');
    await customStatement('DELETE FROM local_fonts WHERE id=?', [id]);
  });
}
