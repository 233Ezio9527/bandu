import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/core/ingest_worker.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/import_review.dart';
import 'package:bandu_reader/data/pdf_import_validation.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pdfrx/pdfrx.dart';

class MetadataPage extends PdfPage {
  @override
  bool get isLoaded => true;
  @override
  double get width => 600;
  @override
  double get height => 800;
  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError(
    'Metadata validation must not call ${invocation.memberName}',
  );
}

class MetadataDocument extends PdfDocument {
  MetadataDocument({this.count = 1, this.onDispose})
    : super(sourceName: 'synthetic');
  final int count;
  final Future<void> Function()? onDispose;
  bool disposed = false;
  @override
  List<PdfPage> get pages => List.generate(count, (_) => MetadataPage());
  @override
  Future<void> dispose() async {
    await onDispose?.call();
    disposed = true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => throw StateError(
    'Metadata validation must not call ${invocation.memberName}',
  );
}

void main() {
  late Directory root, originals;
  late ReaderStore store;
  setUp(() async {
    root = await Directory.systemTemp.createTemp('bandu-pdf-validation-');
    originals = Directory('${root.path}/originals');
    store = ReaderStore(File('${root.path}/reader.sqlite'));
  });
  tearDown(() async {
    await store.close();
    if (!root.path
        .split(Platform.pathSeparator)
        .last
        .startsWith('bandu-pdf-validation-')) {
      throw StateError('Unexpected synthetic fixture root');
    }
    await root.delete(recursive: true);
  });
  PdfImportValidator validator(Future<PdfDocument> Function(String) open) =>
      PdfImportValidator(initialize: () async {}, openDocument: open);

  for (final error in [
    const PdfPasswordException('password'),
    const PdfException('broken', 3),
  ]) {
    test(
      'direct batch PDF failure $error leaves no canonical row or staged original',
      () async {
        var opens = 0;
        final job = BookImportJob(
          store,
          originals,
          pdfValidator: validator((_) async {
            opens++;
            throw error;
          }),
        );
        final result = await job.run(
          'sample.pdf',
          Stream.value([1, 2, 3]),
          settings: const ImportReviewSettings(reviewEachFile: false),
        );
        expect(result.status, BookImportStatus.failed);
        expect(result.bookId, isNull);
        expect(
          result.error,
          contains(error is PdfPasswordException ? '需要密码' : '已损坏'),
        );
        expect(opens, 1);
        expect(await store.books(), isEmpty);
        expect(await originals.list().toList(), isEmpty);
      },
    );
  }

  test('metadata-only scanned PDF succeeds after native disposal without text/render calls', () async {
    final document = MetadataDocument(count: 10);
    final result =
        await BookImportJob(
          store,
          originals,
          pdfValidator: validator((_) async => document),
        ).run(
          'scan.pdf',
          Stream.value([1, 2, 3]),
          settings: const ImportReviewSettings(reviewEachFile: false),
        );
    expect(result.status, BookImportStatus.imported, reason: result.error);
    expect(document.disposed, true);
    expect((await store.books()).single.kind, 'pdf');
    expect((await store.books()).single.state, 'ready');
    expect((await store.books()).single.units, 0);
    expect(await store.pdfIndexState(result.bookId!), isNull);
    expect((await store.usageTotals()).attempts, 0);
  });

  test('zero-page PDF is rejected after disposal before publication', () async {
    final document = MetadataDocument(count: 0);
    final result = await BookImportJob(
      store,
      originals,
      pdfValidator: validator((_) async => document),
    ).run('empty.pdf', Stream.value([1]));
    expect(result.status, BookImportStatus.failed);
    expect(result.bookId, isNull);
    expect(result.error, contains('没有可阅读'));
    expect(document.disposed, true);
    expect(await originals.list().toList(), isEmpty);
  });

  test('cancel during native opening joins disposal before cleaning staged original', () async {
    final opened = Completer<PdfDocument>(),
        closing = Completer<void>(),
        closeStarted = Completer<void>();
    final document = MetadataDocument(
      onDispose: () async {
        closeStarted.complete();
        await closing.future;
      },
    );
    final started = Completer<void>();
    final job = BookImportJob(
      store,
      originals,
      pdfValidator: validator((_) {
        started.complete();
        return opened.future;
      }),
    );
    var finished = false;
    final resultFuture = job.run('cancel.pdf', Stream.value([1])).then((
      result,
    ) {
      finished = true;
      return result;
    });
    await started.future;
    job.cancel();
    opened.complete(document);
    await closeStarted.future;
    expect(finished, false);
    expect(await originals.list().length, 1);
    expect(await store.books(), isEmpty);
    closing.complete();
    final result = await resultFuture;
    expect(result.status, BookImportStatus.paused);
    expect(document.disposed, true);
    expect(await originals.list().toList(), isEmpty);
  });

  test('invalid update validates before source-work pause and retains old current source', () async {
    final valid = validator((_) async => MetadataDocument());
    final first = await BookImportJob(
      store,
      originals,
      pdfValidator: valid,
    ).run('same.pdf', Stream.value([1]));
    expect(first.status, BookImportStatus.imported);
    final before = (await originals.list().toList()).map((f) => f.path).toSet();
    var pauses = 0;
    final result =
        await BookImportJob(
          store,
          originals,
          pdfValidator: validator(
            (_) async => throw const PdfException('broken', 3),
          ),
        ).run(
          'same.pdf',
          Stream.value([2]),
          updateBookId: first.bookId,
          settings: const ImportReviewSettings(reviewEachFile: false),
          beforeSourceUpdate: (_) async => pauses++,
        );
    expect(result.status, BookImportStatus.failed);
    expect(result.bookId, isNull);
    expect(pauses, 0);
    expect((await store.books()).single.id, first.bookId);
    expect((await store.bookVersion(first.bookId!)).isCurrent, true);
    expect(
      (await originals.list().toList()).map((f) => f.path).toSet(),
      before,
    );
  });

  test(
    'already-cancelled validation does not initialize or open native PDF',
    () async {
      var initialized = false, opened = false;
      final validation = PdfImportValidator(
        initialize: () async => initialized = true,
        openDocument: (_) async {
          opened = true;
          return MetadataDocument();
        },
      );
      await expectLater(
        validation.validate(
          File('${root.path}/absent.pdf'),
          cancelled: () => true,
        ),
        throwsA(isA<ImportCancelled>()),
      );
      expect(initialized, false);
      expect(opened, false);
    },
  );
}
