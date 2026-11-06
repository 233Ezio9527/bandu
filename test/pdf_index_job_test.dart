import 'dart:async';

import 'package:bandu_reader/core/pdf_text.dart';
import 'package:bandu_reader/data/pdf_index_job.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:drift/native.dart';
import 'package:flutter_test/flutter_test.dart';

class Input implements PdfIndexInput {
  Input(this.texts, {this.before});
  final List<String> texts;
  final Future<void> Function(int)? before;
  final loaded = <int>[];
  @override
  int get pageCount => texts.length;
  @override
  Future<PdfPageContent> load(int ordinal) async {
    loaded.add(ordinal);
    await before?.call(ordinal);
    return PdfPageContent(texts[ordinal], 600, 800, 0);
  }
}

void main() {
  late ReaderStore store;
  late int book;
  setUp(() async {
    store = ReaderStore.forTest(NativeDatabase.memory());
    book = await store.addBook('本地 PDF', '/original.pdf', kind: 'pdf');
  });
  tearDown(() => store.close());
  test('local page extraction is sequential, scans have no fabricated text and progress grants no reads', () async {
    final input = Input(['第一段', '', '最后一段💡']);
    final progress = <PdfIndexState>[];
    final result = await PdfIndexJob(store)
        .run(book, '/original.pdf', input, onProgress: progress.add);
    expect(input.loaded, [0, 1, 2]);
    expect(result.complete, true);
    expect(progress.last.complete, true);
    expect(
      (await store.selection(book, 0, result.units)).text,
      '第一段\n最后一段💡\n',
    );
    expect((await store.readStatistics(book)).units, 0);
  });
  test('cancel during native page load discards that page; next task resumes at the same ordinal', () async {
    final entered = Completer<void>(), release = Completer<void>();
    final input = Input(
      ['已提交', '待提交', '结尾'],
      before: (ordinal) async {
        if (ordinal == 1) {
          entered.complete();
          await release.future;
        }
      },
    );
    final job = PdfIndexJob(store);
    final running = job.run(book, '/original.pdf', input);
    await entered.future;
    job.cancel();
    release.complete();
    final paused = await running;
    expect(paused.status, 'paused');
    expect(paused.indexed, 1);
    expect(await store.pdfPage(book, 1), null);
    final next = Input(input.texts);
    final done = await PdfIndexJob(store).run(book, '/original.pdf', next);
    expect(next.loaded, [1, 2]);
    expect(done.complete, true);
    expect((await store.pdfPage(book, 1))!.start, '已提交\n'.length);
  });
  test('close cancels and waits for the in-flight page instead of closing SQLite beneath it', () async {
    final entered = Completer<void>(), release = Completer<void>();
    final input = Input(
      ['第一段', '尚未提交'],
      before: (ordinal) async {
        if (ordinal == 1) {
          entered.complete();
          await release.future;
        }
      },
    );
    final result = PdfIndexJob(store).run(book, '/original.pdf', input);
    await entered.future;
    var closed = false;
    final closing = store.close().then((_) => closed = true);
    await Future<void>.delayed(const Duration(milliseconds: 20));
    expect(closed, false);
    release.complete();
    expect((await result).status, 'paused');
    await closing;
    expect(closed, true);
  });
  test('one PDF task per book, and an extraction failure retains the committed prefix', () async {
    final entered = Completer<void>(), release = Completer<void>();
    final input = Input(
      ['已保存', '错误'],
      before: (ordinal) async {
        if (ordinal == 1) {
          entered.complete();
          await release.future;
          throw StateError('synthetic extraction error');
        }
      },
    );
    final running = PdfIndexJob(store).run(book, '/original.pdf', input);
    await entered.future;
    await expectLater(
      PdfIndexJob(store).run(book, '/original.pdf', Input(input.texts)),
      throwsStateError,
    );
    release.complete();
    await expectLater(running, throwsStateError);
    final state = (await store.pdfIndexState(book))!;
    expect(state.indexed, 1);
    expect(state.status, 'failed');
    expect(state.error, contains('synthetic'));
    expect((await store.selection(book, 0, state.units)).text, '已保存\n');
    expect(
      (await store.books()).single.state,
      'ready',
      reason: 'PDF pixels remain readable after text extraction fails',
    );
  });
}
