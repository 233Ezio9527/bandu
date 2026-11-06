import 'dart:convert';

import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:crypto/crypto.dart';

Future<({int book, AiRepository repository, SourceSelection source})>
seedReportAccessFixture(
  ReaderStore store, {
  int parts = 1,
  List<String>? chapterTitles,
}) async {
  const part = '银狐在桥边等待旅人。';
  final text = List.filled(parts, part).join();
  final book = await store.addBook('界面原创样本', '/mock.txt');
  await store.addBlocks(book, [TextBlock(0, 0, text)]);
  await store.setState(book, 'ready');
  if (chapterTitles != null) {
    if (chapterTitles.length != parts) {
      throw ArgumentError('Chapter fixture titles must match parts');
    }
    await store.addChapters(book, [
      for (var i = 0; i < parts; i++)
        ChapterEntry(
          chapterTitles[i],
          '',
          i * part.length,
          (i + 1) * part.length,
        ),
    ]);
  }
  final repository = AiRepository(store);
  await repository.saveProfile(
    const ApiProfile(
      id: 'p',
      name: '离线',
      baseUrl: 'https://example.invalid',
      model: 'm',
      isDefault: true,
      retries: 0,
    ),
  );
  await repository.saveSettings(book, const CompanionSettings(profileId: 'p'));
  final source = await store.selection(book, 0, text.length);
  final job = await store.createAnalysisJob(
    bookId: book,
    mode: 'full',
    units: text.length,
    revision: (await store.analysisOptions(book)).revision,
    tokenLimit: 0,
    totalSegments: parts,
    focus: '',
    source: {},
    estimate: {},
  );
  for (var batch = 0; batch < parts; batch += 64) {
    await store.appendAnalysisSegments(job, [
      for (var i = batch; i < (batch + 64).clamp(0, parts); i++)
        AnalysisSegmentDraft(
          i,
          i * part.length,
          (i + 1) * part.length,
          sha256.convert(utf8.encode(part)).toString(),
        ),
    ]);
  }
  await store.finishAnalysisPreparation(job);
  for (var i = 0; i < parts; i++) {
    final segment = (await store.nextAnalysisSegment(job, full: true))!;
    final output = await store.createAnalysisOutput(
      segment.id,
      sha256.convert(utf8.encode('input-$i')).toString(),
      {
        'bookId': book,
        'start': segment.start,
        'end': segment.end,
        'text': part,
        'hidden': [],
      },
      {},
      {},
    );
    await store.finishAnalysisOutput(
      output,
      '{"summary":"银狐等候旅人","facts":[]}',
      '银狐等候旅人',
      [],
    );
  }
  return (book: book, repository: repository, source: source);
}
