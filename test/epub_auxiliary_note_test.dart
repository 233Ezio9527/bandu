import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/epub_navigation.dart';
import 'package:flutter_test/flutter_test.dart';

import 'epub_ingest_test.dart' show fixture;

void main() {
  late Directory root;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-aux-note-');
  });
  tearDown(() => root.delete(recursive: true));
  Future<File> book(String note) => fixture(
    root,
    documents: ['<h1>正文</h1><p>银狐经过石桥。</p>'],
    assets: {
      'OEBPS/Notes/notes.xhtml': utf8.encode(
        '<html><head><title>隐藏标题</title></head><body>$note</body></html>',
      ),
    },
    manifestExtra: '<item id="notes" href="Notes/notes.xhtml" media-type="application/xhtml+xml"/>',
  );
  test('non-spine notes load only the requested subtree and never change canonical source', () async {
    final file = await book(
      '<p>前面的其他注释</p><aside id="n1"><p>银狐：河岸种族。</p><p>第二行<script>不可显示</script>注解。</p></aside><p>后面的秘密</p>',
    );
    final before = await EpubSource(file.path).read().join();
    final note = (await EpubSource.readAuxiliaryNote(
      file.path,
      const EpubTarget('OEBPS/Notes/notes.xhtml', 'n1'),
    ))!;
    expect(note.text, '银狐：河岸种族。\n\n第二行注解。');
    expect(note.truncated, false);
    expect(note.text, isNot(contains('前面的其他')));
    expect(note.text, isNot(contains('秘密')));
    expect(await EpubSource(file.path).read().join(), before);
    expect(
      await EpubSource.readAuxiliaryNote(
        file.path,
        const EpubTarget('OEBPS/Notes/notes.xhtml', 'missing'),
      ),
      isNull,
    );
  });
  test('oversized text truncates at grapheme boundaries and malformed trailing XML is rejected', () async {
    var file = await book(
      '<p id="n1">甲<span>👨‍</span><span>👩‍👧‍👦乙丙</span></p>',
    );
    final note = (await EpubSource.readAuxiliaryNote(
      file.path,
      const EpubTarget('OEBPS/Notes/notes.xhtml', 'n1'),
      maxUnits: 5,
    ))!;
    expect(note.text, '甲');
    expect(note.truncated, true);
    file = await book('<p id="n1">注释</p><aside>');
    await expectLater(
      EpubSource.readAuxiliaryNote(
        file.path,
        const EpubTarget('OEBPS/Notes/notes.xhtml', 'n1'),
      ),
      throwsFormatException,
    );
  });
  test(
    'external, traversing and non-XHTML targets are rejected before loading',
    () async {
      final file = await book('<p id="n1">注释</p>');
      for (final path in [
        '../outside.xhtml',
        'https://example.invalid/n.xhtml',
        'OEBPS/image.png',
        '/notes.xhtml',
      ]) {
        await expectLater(
          EpubSource.readAuxiliaryNote(file.path, EpubTarget(path, 'n1')),
          throwsFormatException,
        );
      }
      await expectLater(
        book('<p id="n1">${'字' * (1024 * 1024)}</p>').then(
          (f) => EpubSource.readAuxiliaryNote(
            f.path,
            const EpubTarget('OEBPS/Notes/notes.xhtml', 'n1'),
          ),
        ),
        throwsFormatException,
      );
    },
  );

  test(
    'manifest MIME controls readable notes independently of filename extension',
    () async {
      final file = await fixture(
        root,
        documents: ['<p>正文</p>'],
        manifestExtra: '<item id="note" href="notes.data" media-type="application/xhtml+xml"/>',
        assets: {
          'OEBPS/notes.data': utf8.encode(
            '<html><body><p id="n">合法注释</p></body></html>',
          ),
        },
      );
      expect(
        (await EpubSource.readAuxiliaryNote(
          file.path,
          const EpubTarget('OEBPS/notes.data', 'n'),
        ))!.text,
        '合法注释',
      );
    },
  );
}
