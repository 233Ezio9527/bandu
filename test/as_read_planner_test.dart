import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/ai/work_coordinator.dart';
import 'package:bandu_reader/analysis/controller.dart';
import 'package:bandu_reader/analysis/as_read_planner.dart';
import 'package:bandu_reader/core/epub_source.dart';
import 'package:bandu_reader/core/read_scope.dart';
import 'package:bandu_reader/core/text_blocks.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

import 'ai_repository_test.dart' show MemoryVault;

void main() {
  late ReaderStore store;
  late AnalysisController controller;
  late AsReadPlanner planner;
  setUp(() {
    store = ReaderStore.forTest(NativeDatabase.memory());
    planner = AsReadPlanner(store);
    controller = AnalysisController(
      AiRepository(store),
      MemoryVault(),
      coordinator: AiWorkCoordinator(),
    );
  });
  tearDown(() async {
    controller.dispose();
    await store.close();
  });

  Future<StoredAnalysisJob> fixture(
    List<String> parts, {
    bool chapters = true,
  }) async {
    final text = parts.join(),
        book = await store.addBook('本地候选样本', '/synthetic.txt');
    final assembler = BlockAssembler();
    await store.addBlocks(book, [
      ...assembler.add(text),
      ...assembler.finish(),
    ]);
    if (chapters) {
      var offset = 0;
      await store.addChapters(book, [
        for (var i = 0; i < parts.length; i++)
          ChapterEntry('第 $i 节', '', offset, offset += parts[i].length),
      ]);
    }
    await store.setState(book, 'ready');
    final id = await controller.prepare(
      await controller.estimate(book),
      mode: 'asRead',
    );
    return (await store.analysisJob(id))!;
  }

  AnalysisReadingView view(
    StoredAnalysisJob job, {
    int? position,
    List<SourceRange> visible = const [],
  }) => AnalysisReadingView(
    bookId: job.bookId,
    position: position ?? job.units,
    visible: visible,
    active: true,
    idle: true,
  );

  test(
    '2999 pending read units wait; 3000 admits only fully read packets',
    () async {
      final job = await fixture(['文' * 8000]);
      await store.markRead(job.bookId, [const SourceRange(0, 2999)]);
      expect(
        await planner.plan(
          job,
          view(job),
          const CompanionSettings(),
          cancelled: () => false,
        ),
        isEmpty,
      );
      await store.markRead(job.bookId, [const SourceRange(2999, 3000)]);
      final plan = await planner.plan(
        job,
        view(job),
        const CompanionSettings(),
        cancelled: () => false,
      );
      expect(plan, hasLength(1));
      expect((await store.analysisProgress(job.id)).complete, 0);
      expect((await store.usageTotals()).attempts, 0);
    },
  );

  test(
    'complete short chapter can qualify after a jump without reading gaps',
    () async {
      final job = await fixture(['未读前章。', '未读中章。', '读完末章。']);
      final start = job.units - '读完末章。'.length;
      await store.markRead(job.bookId, [SourceRange(start, job.units)]);
      final plan = await planner.plan(
        job,
        view(job),
        const CompanionSettings(),
        cancelled: () => false,
      );
      expect(plan, hasLength(1));
      expect(await store.readRanges(job.bookId, 0, job.units), [
        SourceRange(start, job.units),
      ]);
      expect(
        await planner.plan(
          job,
          view(job, position: 0),
          const CompanionSettings(),
          cancelled: () => false,
        ),
        isEmpty,
      );
      expect(
        await planner.plan(
          job,
          view(job, position: 0),
          const CompanionSettings(historicalRead: true),
          cancelled: () => false,
        ),
        hasLength(1),
      );
    },
  );

  test(
    'current strict range never fills an occluded or unread interval',
    () async {
      final job = await fixture(['字' * 8000]);
      await store.markRead(job.bookId, [const SourceRange(0, 3000)]);
      final blocked = view(
        job,
        position: 0,
        visible: const [SourceRange(0, 1000), SourceRange(2000, 3000)],
      );
      expect(
        await planner.plan(
          job,
          blocked,
          const CompanionSettings(),
          cancelled: () => false,
        ),
        isEmpty,
      );
      final shown = view(
        job,
        position: 0,
        visible: const [SourceRange(0, 3000)],
      );
      expect(
        await planner.plan(
          job,
          shown,
          const CompanionSettings(),
          cancelled: () => false,
        ),
        hasLength(1),
      );
    },
  );

  test(
    'a short document without chapter metadata qualifies when actually read',
    () async {
      final job = await fixture(['没有章节的短文。'], chapters: false);
      await store.markRead(job.bookId, [SourceRange(0, job.units)]);
      expect(
        await planner.plan(
          job,
          view(job),
          const CompanionSettings(),
          cancelled: () => false,
        ),
        hasLength(1),
      );
    },
  );

  test(
    'large backlog admission stays bounded and cancellation sends nothing',
    () async {
      final job = await fixture(['长' * 200000]);
      await store.markRead(job.bookId, [SourceRange(0, job.units)]);
      final plan = await planner.plan(
        job,
        view(job),
        const CompanionSettings(),
        cancelled: () => false,
      );
      expect(plan, hasLength(64));
      expect(
        await planner.plan(
          job,
          view(job),
          const CompanionSettings(),
          cancelled: () => true,
        ),
        isEmpty,
      );
      expect((await store.usageTotals()).attempts, 0);
    },
  );
}
