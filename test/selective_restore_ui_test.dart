import 'dart:async';
import 'dart:io';

import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:bandu_reader/ui/selective_restore_dialog.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/reveal_control.dart';

final _backup = BackupPreview('incoming', const {'books': 25, 'ideas': 0}, 100);

class _Service extends SelectiveRestore {
  _Service(ReaderStore store)
    : super(store, Directory('local'), Directory('container'));
  List<RestoreDecision> choices = [];
  var prepares = 0;
  var rejectPrepare = false;
  List<String> blockers = [];
  Completer<void>? reviewing;
  bool Function()? reviewCancelled;

  final catalogValue = RestoreCatalog(
    incoming: [
      for (var id = 1; id <= 25; id++)
        RestoreFamily(
          id: id,
          currentBookId: id,
          sourceVersions: id == 1 ? 3 : 1,
          title: '备份书$id',
          removed: id == 1,
        ),
    ],
    local: [
      for (var id = 101; id <= 125; id++)
        RestoreFamily(
          id: id,
          currentBookId: id,
          sourceVersions: 1,
          title: '本机书$id',
          removed: false,
        ),
    ],
    backupDigest: 'synthetic-digest',
  );

  @override
  Future<RestoreCatalog> catalog(
    BackupPreview backup, {
    bool Function()? cancelled,
  }) async => catalogValue;

  @override
  Future<RestoreReview> review(
    BackupPreview backup,
    List<RestoreDecision> decisions, {
    bool Function()? cancelled,
  }) async {
    choices = decisions;
    reviewCancelled = cancelled;
    if (reviewing != null) await reviewing!.future;
    if (cancelled?.call() ?? false) {
      throw const FormatException('已取消');
    }
    return RestoreReview(
      catalog: catalogValue,
      decisions: decisions,
      blockers: blockers,
      warnings: const ['跨书引用只会使用明确选中的书籍。'],
      selectedBooks: decisions.length,
      selectedFamilies: decisions.length,
      replacedBooks: decisions
          .where((item) => item.action == RestoreAction.replace)
          .length,
      localRevision: 'synthetic-revision',
      backupDigest: 'synthetic-digest',
    );
  }

  @override
  Future<BackupPreview> prepare(
    BackupPreview backup,
    RestoreReview review, {
    bool Function()? cancelled,
  }) async {
    prepares++;
    if (rejectPrepare) throw const FormatException('当前书库已变化');
    return BackupPreview('prepared', const {'books': 26, 'ideas': 0}, 200);
  }
}

Future<void> _action(WidgetTester tester, int id, String label) async {
  final field = find.byKey(ValueKey('restore-action-$id'));
  await revealControl(tester, field);
  await tester.tap(field);
  await tester.pumpAndSettle();
  await tester.tap(find.text(label).last);
  await tester.pumpAndSettle();
}

Future<void> _tap(WidgetTester tester, Finder finder) async {
  await revealControl(tester, finder);
  await tester.tap(finder);
  await tester.pumpAndSettle();
}

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  late ReaderStore store;
  late _Service service;

  setUp(() {
    store = ReaderStore.forTest(NativeDatabase.memory());
    service = _Service(store);
  });
  tearDown(() => store.close());

  Future<void> open(
    WidgetTester tester, {
    void Function(SelectiveRestorePrepared?)? result,
  }) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: TextButton(
              onPressed: () async {
                final prepared = await showSelectiveRestoreDialog(
                  context,
                  service: service,
                  backup: _backup,
                );
                result?.call(prepared);
              },
              child: const Text('打开选择恢复'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开选择恢复'));
    await tester.pumpAndSettle();
  }

  testWidgets(
    'skip defaults, paged choices and explicit replacement target survive review',
    (tester) async {
      service.blockers = ['备份书1的引用需要先选择备份书25。'];
      await open(tester);
      expect(find.byKey(const ValueKey('restore-family-1')), findsOneWidget);
      expect(find.byKey(const ValueKey('restore-family-13')), findsNothing);
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey('selective-restore-review')),
            )
            .onPressed,
        isNull,
      );
      await _action(tester, 1, '另存副本');
      await _tap(tester, find.text('下一页'));
      expect(find.byKey(const ValueKey('restore-family-1')), findsNothing);
      await _action(tester, 13, '替换指定本机书籍');
      await _tap(tester, find.byKey(const ValueKey('restore-target-13')));
      expect(find.text('选择要替换的本机书籍'), findsOneWidget);
      await _tap(tester, find.text('下一页').last);
      await _tap(
        tester,
        find.byKey(const ValueKey('restore-local-family-113')),
      );
      await _tap(
        tester,
        find.byKey(const ValueKey('selective-restore-review')),
      );
      expect(service.choices.map((item) => item.familyId), [1, 13]);
      expect(service.choices.last.targetFamilyId, 113);
      expect(find.textContaining('备份书1的引用'), findsOneWidget);
      expect(find.textContaining('替换 本机书113'), findsOneWidget);
      expect(
        tester
            .widget<FilledButton>(
              find.byKey(const ValueKey('selective-restore-prepare')),
            )
            .onPressed,
        isNull,
      );
      await _tap(tester, find.text('修改选择'));
      await _tap(tester, find.text('上一页'));
      final field = tester.widget<DropdownButtonFormField<RestoreAction>>(
        find.byKey(const ValueKey('restore-action-1')),
      );
      expect(field.initialValue, RestoreAction.copy);
      await _tap(tester, find.text('取消合并'));
      expect(service.prepares, 0);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('stale preparation requires another dependency review', (
    tester,
  ) async {
    service.rejectPrepare = true;
    await open(tester);
    await _action(tester, 1, '另存副本');
    await _tap(tester, find.byKey(const ValueKey('selective-restore-review')));
    await _tap(tester, find.byKey(const ValueKey('selective-restore-prepare')));
    expect(service.prepares, 1);
    expect(find.textContaining('当前书库已变化'), findsOneWidget);
    expect(find.textContaining('请重新预览依赖'), findsOneWidget);
    expect(
      find.byKey(const ValueKey('selective-restore-prepare')),
      findsNothing,
    );
    await _tap(tester, find.text('取消合并'));
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'cancel during dependency review waits for the worker and never prepares',
    (tester) async {
      final reviewing = service.reviewing = Completer<void>();
      SelectiveRestorePrepared? prepared;
      var returned = false;
      await open(
        tester,
        result: (value) {
          prepared = value;
          returned = true;
        },
      );
      await _action(tester, 1, '另存副本');
      await revealControl(
        tester,
        find.byKey(const ValueKey('selective-restore-review')),
      );
      await tester.tap(find.byKey(const ValueKey('selective-restore-review')));
      await tester.pump();
      await tester.tap(find.text('取消合并'));
      await tester.pump();
      expect(service.reviewCancelled!(), isTrue);
      expect(returned, isFalse);
      reviewing.complete();
      await tester.pumpAndSettle();
      expect(returned, isTrue);
      expect(prepared, isNull);
      expect(service.prepares, 0);
      expect(tester.takeException(), isNull);
    },
  );

  for (final size in [const Size(393, 852), const Size(852, 393)]) {
    testWidgets(
      'replacement warning must be acknowledged at $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        SelectiveRestorePrepared? prepared;
        await open(tester, result: (value) => prepared = value);
        await _action(tester, 1, '替换指定本机书籍');
        await _tap(tester, find.byKey(const ValueKey('restore-target-1')));
        await _tap(
          tester,
          find.byKey(const ValueKey('restore-local-family-101')),
        );
        await _tap(
          tester,
          find.byKey(const ValueKey('selective-restore-review')),
        );
        final confirm = find.byKey(const ValueKey('selective-restore-prepare'));
        expect(tester.widget<FilledButton>(confirm).onPressed, isNull);
        final acknowledge = find.byKey(
          const ValueKey('restore-replace-acknowledged'),
        );
        await revealControl(tester, acknowledge);
        expect(acknowledge.hitTestable(), findsOneWidget);
        expect(find.textContaining('本机点子、草稿和历史将被备份内容取代'), findsOneWidget);
        await tester.tap(acknowledge);
        await tester.pumpAndSettle();
        await _tap(tester, confirm);
        expect(prepared?.review.decisions.single.targetFamilyId, 101);
        expect(service.prepares, 1);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );

    testWidgets(
      'copy confirmation fits $size and returns a reviewed snapshot',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        SelectiveRestorePrepared? prepared;
        await open(tester, result: (value) => prepared = value);
        await _action(tester, 1, '另存副本');
        await _tap(
          tester,
          find.byKey(const ValueKey('selective-restore-review')),
        );
        expect(find.textContaining('备份内的 API 密钥不导入'), findsOneWidget);
        await _tap(
          tester,
          find.byKey(const ValueKey('selective-restore-prepare')),
        );
        expect(prepared?.preview.directory, 'prepared');
        expect(prepared?.review.decisions.single.familyId, 1);
        expect(service.prepares, 1);
        expect(tester.takeException(), isNull);
      },
      variant: TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }
}
