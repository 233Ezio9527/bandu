import 'package:sqlite3/sqlite3.dart';

void validateShelfMetadata(Database db) {
  final controls = [
    for (var code = 0; code < 32; code++) 'instr(author,char($code))>0',
  ].join(' OR ');
  final fields = db
      .select('PRAGMA table_info(book_library)')
      .map((r) => r['name'])
      .toSet();
  final groups = db
      .select('PRAGMA table_info(shelf_groups)')
      .map((r) => r['name'])
      .toSet();
  if (!fields.containsAll({'author', 'content_type', 'last_read'}) ||
      !groups.contains('sort_key')) {
    throw const FormatException('备份缺少完整书架资料结构');
  }
  if (db.select(
        '''SELECT 1 FROM book_library WHERE typeof(author)<>'text' OR length(author)>120
    OR ($controls)
    OR content_type NOT IN ('novel','comic','report') OR typeof(content_type)<>'text'
    OR typeof(last_read)<>'integer' OR last_read<0 OR last_read>8640000000000000 LIMIT 1''',
      ).isNotEmpty ||
      db
          .select(
            "SELECT 1 FROM shelf_groups WHERE typeof(sort_key) NOT IN ('real','integer') OR abs(sort_key)>9007199254740991 LIMIT 1",
          )
          .isNotEmpty) {
    throw const FormatException('备份中的作者、分类、阅读时间或分组排序无效');
  }
}
