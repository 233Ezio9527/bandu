import 'dart:io';
import 'dart:convert';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';

Future<File> fixture(
  Directory directory, {
  List<String> documents = const ['<h1>开篇</h1><p>正文。</p>'],
  String? href,
  bool reverse = false,
  String head = '',
  Map<String, List<int>> assets = const {},
  String manifestExtra = '',
  String spineAttributes = '',
}) async {
  final archive = Archive();
  void add(String path, String data) =>
      archive.add(ArchiveFile.string(path, data));
  add('mimetype', 'application/epub+zip');
  add(
    'META-INF/container.xml',
    '''<?xml version="1.0"?>
    <container xmlns="urn:oasis:names:tc:opendocument:xmlns:container">
    <rootfiles><rootfile full-path="OEBPS/book.opf"/></rootfiles></container>''',
  );
  add(
    'OEBPS/book.opf',
    '''<package xmlns="http://www.idpf.org/2007/opf">
    <manifest>${List.generate(documents.length, (i) => '<item id="c$i" href="${href ?? 'Text/第$i.xhtml'}" media-type="application/xhtml+xml"/>').join()}$manifestExtra</manifest>
    <spine${spineAttributes.isEmpty ? '' : ' $spineAttributes'}>${List.generate(documents.length, (j) => '<itemref idref="c${reverse ? documents.length - 1 - j : j}"/>').join()}</spine></package>''',
  );
  for (var i = 0; i < documents.length; i++) {
    add('OEBPS/Text/第$i.xhtml', '''<?xml version="1.0" encoding="UTF-8"?>
      <!DOCTYPE html><html xmlns="http://www.w3.org/1999/xhtml">
      <head><title>不应出现在正文</title><style>.a {color:red}</style>$head</head>
      <body>${documents[i]}</body></html>''');
  }
  for (final asset in assets.entries) {
    archive.add(ArchiveFile(asset.key, asset.value.length, asset.value));
  }
  final file = File('${directory.path}/fixture.epub');
  await file.writeAsBytes(ZipEncoder().encode(archive));
  return file;
}

void main() {
  late Directory temp;
  late ReaderStore store;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('bandu-epub-');
    store = ReaderStore(File('${temp.path}/reader.sqlite'));
  });
  tearDown(() async {
    await store.close();
    await temp.delete(recursive: true);
  });

  test('EPUB uses spine order, excludes head/script, preserves Unicode and source chapters', () async {
    final file = await fixture(
      temp,
      reverse: true,
      documents: [
        '<h1>第一章</h1><p>狐<b>狸</b> &amp; 地图👩🏽‍🚀。</p><script>网络脚本不得进入正文</script>',
        '<h1>第二章</h1><p> 后来\n  她回来了。<br/>真的。</p>',
      ],
    );
    final id = await store.addBook('EPUB', file.path);
    final result = await IngestJob().run(
      file.path,
      (blocks) => store.addBlocks(id, blocks),
      (_) {},
      onChapters: (chapters) => store.addChapters(id, chapters),
    );
    const expected = '第二章\n\n后来 她回来了。\n\n真的。\n\n第一章\n\n狐狸 & 地图👩🏽‍🚀。\n\n';
    expect((await store.window(id, 0)).text, expected);
    expect(result.units, expected.length);
    final chapters = await store.chapters(id);
    expect(chapters.map((c) => c.title), ['第二章', '第一章']);
    expect(chapters.first.start, 0);
    expect(chapters.first.end, expected.indexOf('第一章'));
    expect(chapters.last.end, result.units);
    expect(chapters.last.path, 'OEBPS/Text/第0.xhtml');
    expect((await store.chapters(id, after: 0)).single.title, '第一章');
  });

  test(
    'one large XHTML without paragraph breaks remains a bounded batch stream',
    () async {
      final body = '长文本😀没有换行' * 150000;
      final expected = '$body\n\n';
      final file = await fixture(temp, documents: ['<p>$body</p>']);
      final id = await store.addBook('大章节', file.path);
      var batches = 0;
      var cursor = 0;
      final result = await IngestJob().run(file.path, (blocks) async {
        expect(blocks.length, lessThanOrEqualTo(32));
        for (final block in blocks) {
          expect(block.start, cursor);
          expect(block.text, expected.substring(block.start, block.end));
          cursor = block.end;
        }
        batches++;
        await store.addBlocks(id, blocks);
      }, (_) {});
      expect(batches, greaterThan(5));
      expect(result.units, body.length + 2);
    },
  );

  test('cancel EPUB during first database batch stops importing', () async {
    final file = await fixture(temp, documents: ['<p>${'正文' * 200000}</p>']);
    final job = IngestJob();
    var calls = 0;
    await expectLater(
      job.run(file.path, (blocks) async {
        calls++;
        job.cancel();
      }, (_) {}),
      throwsA(isA<ImportCancelled>()),
    );
    expect(calls, 1);
  });

  for (final href in [
    '../../outside.xhtml',
    'https://example.com/remote.xhtml',
  ]) {
    test('reject escaped/external spine resource: $href', () async {
      final file = await fixture(temp, href: href);
      await expectLater(
        EpubSource(file.path).read().drain<void>(),
        throwsFormatException,
      );
    });
  }

  test(
    'oversize unfinished XML token fails instead of accumulating the chapter',
    () async {
      final file = await fixture(
        temp,
        documents: ['<p title="${'x' * 80000}">正文</p>'],
      );
      await expectLater(
        EpubSource(file.path).read().drain<void>(),
        throwsFormatException,
      );
    },
  );

  test(
    'mismatched XHTML is rejected instead of silently dropping text',
    () async {
      final file = await fixture(temp, documents: ['<p>前半段</div>后半段']);
      await expectLater(
        IngestJob().run(file.path, (_) async {}, (_) {}),
        throwsFormatException,
      );
    },
  );

  test('CRC mismatch in the spine is rejected', () async {
    final file = await fixture(temp);
    final bytes = await file.readAsBytes();
    final data = ByteData.sublistView(bytes);
    var patched = false;
    for (var i = 0; i + 46 < bytes.length; i++) {
      if (data.getUint32(i, Endian.little) != 0x02014b50) continue;
      final size = data.getUint16(i + 28, Endian.little);
      final name = utf8.decode(bytes.sublist(i + 46, i + 46 + size));
      if (name == 'OEBPS/Text/第0.xhtml') {
        data.setUint32(
          i + 16,
          data.getUint32(i + 16, Endian.little) ^ 1,
          Endian.little,
        );
        patched = true;
        break;
      }
    }
    expect(patched, isTrue);
    await file.writeAsBytes(bytes);
    await expectLater(
      IngestJob().run(file.path, (_) async {}, (_) {}),
      throwsFormatException,
    );
  });

  test(
    'cancelling while saving chapter metadata never reports success',
    () async {
      final file = await fixture(temp);
      final job = IngestJob();
      await expectLater(
        job.run(
          file.path,
          (_) async {},
          (_) {},
          onChapters: (_) async {
            job.cancel();
          },
        ),
        throwsA(isA<ImportCancelled>()),
      );
    },
  );
}
