import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/ai/key_vault.dart';
import 'package:bandu_reader/ai/models.dart';
import 'package:bandu_reader/ai/repository.dart';
import 'package:bandu_reader/data/book_import.dart';
import 'package:bandu_reader/data/library_backup.dart';
import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/schema_version.dart';
import 'package:bandu_reader/data/selective_restore.dart';
import 'package:bandu_reader/data/source_cleanup.dart';
import 'package:bandu_reader/ideas/attachment.dart';
import 'package:bandu_reader/ideas/cross_book_scope.dart';
import 'package:bandu_reader/ideas/repository.dart';
import 'package:bandu_reader/main.dart';
import 'package:bandu_reader/ui/epub_surface.dart';
import 'package:bandu_reader/ui/library_maintenance.dart';
import 'package:bandu_reader/ui/selective_restore_dialog.dart';
import 'package:crypto/crypto.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:sqlite3/sqlite3.dart' as sqlite;

import '../test/conversation_test.dart' show ImmediateRequest;
import '../test/helpers/picker_stub.dart';
import 'analysis_reader_test.dart' show screenshot, until;
import 'native_warm_up_binding.dart';

// Maintenance deliberately retains its progress animation underneath a modal
// dialog. Wait for normal route durations, rather than waiting for all tickers.
Future<void> _frames(WidgetTester tester) async {
  for (var i = 0; i < 8; i++) {
    await tester.pump(const Duration(milliseconds: 50));
  }
}

Future<void> _visible(WidgetTester tester, Finder control) async {
  await _frames(tester);
  expect(control, findsOneWidget);
  await Scrollable.ensureVisible(tester.element(control), alignment: .5);
  await _frames(tester);
  expect(control.hitTestable(), findsOneWidget);
}

Future<void> _tap(WidgetTester tester, Finder control) async {
  await _visible(tester, control);
  await tester.tap(control);
  await _frames(tester);
}

Future<void> _choice(WidgetTester tester, int family, String label) async {
  await _tap(tester, find.byKey(ValueKey('restore-action-$family')));
  await tester.tap(find.text(label).last);
  await _frames(tester);
}

Future<String> _digest(File file) async =>
    (await sha256.bind(file.openRead()).first).toString();

void main() {
  ensureNativeWarmUpBinding();
  WidgetController.hitTestWarningShouldBeFatal = true;
  testWidgets(
    'native selective restore previews dependencies, refuses stale reviews and activates a copied library',
    (tester) async {
      const output = String.fromEnvironment('BANDU_TEST_OUTPUT');
      if (output.isEmpty ||
          !RegExp(
            r'^[DR]:',
            caseSensitive: false,
          ).hasMatch(Directory(output).absolute.path)) {
        throw StateError('Owned D/R diagnostic output required');
      }
      final root = await Directory(output)
          .createTemp('selective-restore-v058-');
      final localRoot = await Directory(p.join(root.path, 'local')).create();
      final incomingRoot = await Directory(p.join(root.path, 'incoming'))
          .create();
      final local = ReaderStore(File(p.join(localRoot.path, 'reader.sqlite')));
      final incoming = ReaderStore(
        File(p.join(incomingRoot.path, 'reader.sqlite')),
      );
      ReaderStore? reopened;
      var localClosed = false, incomingClosed = false;
      final capture = GlobalKey();
      final shots = <String, Map<String, Object>>{};
      final stages = <Map<String, Object>>[];
      final clock = Stopwatch()..start();
      final previousPicker = FilePicker.platform;
      var offlineRequests = 0;

      Future<T> step<T>(String name, Future<T> Function() action) async {
        Future<void> mark(String state) async {
          stages.add({
            'name': name,
            'state': state,
            'ms': clock.elapsedMilliseconds,
          });
          await File(p.join(root.path, 'native-stages.json'))
              .writeAsString(jsonEncode(stages));
        }

        await mark('begin');
        try {
          final result = await action().timeout(const Duration(seconds: 90));
          await mark('complete');
          return result;
        } catch (_) {
          await mark('failed');
          rethrow;
        }
      }

      Future<void> shot(String name) => step('screenshot-$name', () async {
        await _frames(tester);
        final file = File(p.join(root.path, '$name.png'));
        await screenshot(capture, file.path);
        shots[name] = {
          'path': file.path,
          'sha256': await _digest(file),
          'bytes': await file.length(),
        };
      });

      Future<int> import(
        ReaderStore store,
        Directory owner,
        String name,
        String text, {
        int? update,
      }) async {
        final result = await BookImportJob(
          store,
          Directory(p.join(owner.path, 'originals')),
        ).run(name, Stream.value(utf8.encode(text)), updateBookId: update);
        expect(result.status, BookImportStatus.imported, reason: result.error);
        return result.bookId!;
      }

      const profile = ApiProfile(
        id: 'synthetic-native057',
        name: '离线同名配置',
        baseUrl: 'https://example.invalid',
        model: 'offline',
        isDefault: true,
      );
      Future<int> usage(ReaderStore store, int book, int total) async {
        final id = await store.beginUsageAttempt(
          bookId: book,
          callId: 'synthetic-native057-history-$total',
          attempt: 1,
          task: 'explain',
          profileId: profile.id,
          profileName: profile.name,
          model: profile.model,
          inputBytes: 12,
          messageCount: 2,
          outputLimit: 100,
        );
        await store.updateUsageAttempt(
          id,
          outputBytes: 24,
          reportedTotal: total,
          state: 'complete',
        );
        return id;
      }

      Future<void> openSelective() => step('open-selective', () async {
        final maintenance = find.byKey(const ValueKey('maintenance-content'));
        final scrollable = find
            .descendant(of: maintenance, matching: find.byType(Scrollable))
            .last;
        final restore = find.text('从备份恢复');
        await tester.scrollUntilVisible(restore, 160, scrollable: scrollable);
        await _tap(tester, restore);
        await until(
          tester,
          () async => find.text('切换到恢复的书库？').evaluate().isNotEmpty,
        );
        await _tap(tester, find.byKey(const ValueKey('selective-restore')));
        await until(
          tester,
          () async =>
              find.byType(SelectiveRestoreDialog).evaluate().isNotEmpty &&
              find
                  .byKey(const ValueKey('restore-action-1'))
                  .evaluate()
                  .isNotEmpty &&
              find.text('正在读取备份和本机书籍…').evaluate().isEmpty,
        );
      });

      Future<void> review() => step('dependency-review', () async {
        await _tap(
          tester,
          find.byKey(const ValueKey('selective-restore-review')),
        );
        await until(
          tester,
          () async =>
              find
                  .byKey(const ValueKey('selective-restore-prepare'))
                  .evaluate()
                  .isNotEmpty &&
              find.text('正在核对依赖和替换影响…').evaluate().isEmpty,
        );
      });

      tester.testTextInput.register();
      try {
        const localText = '第一章 本机\n\n这段本机正文与备份同名，但内容和身份不同。\n';
        const keptText = '第一章 保留\n\n未选择替换的本机书籍与自己的点子必须保留。\n';
        const oldText = '第一章 备份旧版\n\n这是稍后明确移除的合成旧原文。\n';
        const newText = '第一章 备份新版\n\n银狐在新的桥边等待朋友，旧版本关系必须保留。\n';
        const dependencyText = '第一章 跨书材料\n\n这是点子保存的另一本书的原文，不得默默导入。\n';
        final localOne = await step(
          'fixture-local-one',
          () => import(local, localRoot, '同名书.txt', localText),
        );
        final localTwo = await step(
          'fixture-local-two',
          () => import(local, localRoot, '本机保留书.txt', keptText),
        );
        final old = await step(
          'fixture-incoming-old',
          () => import(incoming, incomingRoot, '同名书.txt', oldText),
        );
        final current = await step(
          'fixture-incoming-current',
          () => import(incoming, incomingRoot, '同名书.txt', newText, update: old),
        );
        final dependency = await step(
          'fixture-incoming-dependency',
          () => import(incoming, incomingRoot, '跨书依赖.txt', dependencyText),
        );
        final incomingFamily = (await incoming.bookVersion(current)).familyId;
        final dependencyFamily = (await incoming.bookVersion(dependency))
            .familyId;
        final localFamily = (await local.bookVersion(localOne)).familyId;
        // The fixture deliberately contains colliding source IDs across libraries.
        expect(localOne, old);
        expect(localTwo, current);
        expect(incomingFamily, 1);
        final localNotes = IdeaRepository(local),
            incomingNotes = IdeaRepository(incoming);
        final keptNote = await localNotes.add(localOne, '本机原始点子必须保留', ['本机']);
        await localNotes.add(localTwo, '另一书本机点子必须保留', []);
        await localNotes.saveDraft('new:$localOne:0', '本机未完成草稿必须保留');
        final attached = IdeaAttachment.original(
          await incoming.selection(current, 0, 8),
          filterVersion: (await incoming.filterPolicy(current)).version,
        );
        final incomingNote = await incomingNotes.add(
          current,
          '备份跨书点子必须保留',
          ['备份'],
          attachments: [attached],
        );
        expect(incomingNote.id, keptNote.id);
        final dependencyNote = await incomingNotes.add(
          dependency,
          '备份第二本点子必须保留',
          [],
          attachments: [
            IdeaAttachment.original(
              await incoming.selection(dependency, 0, 8),
              filterVersion: (await incoming.filterPolicy(dependency)).version,
            ),
          ],
        );
        await incomingNotes.saveDraft(
          'new:$current:0',
          jsonEncode({
            'title': '合成草稿',
            'body': '备份未完成草稿必须保留',
            'tags': '',
            'context': {
              'explanation': null,
              'excerpt': '',
              'attachments': [attached.toJson()],
            },
          }),
        );
        final run = await incomingNotes.createRun(
          bookId: current,
          kind: 'summary',
          question: '合成未完成总结',
          snapshot: jsonEncode({
            'ids': [incomingNote.id, dependencyNote.id],
            'notes': [incomingNote.snapshot(), dependencyNote.snapshot()],
            'crossBook': true,
            'sourceBooks': [
              for (final id in [current, dependency])
                IdeaSourceBook(
                  id,
                  const CompanionSettings(profileId: 'synthetic-native057'),
                  (await incoming.filterPolicy(id)).version,
                ).toJson(),
            ],
            'filterVersion': (await incoming.filterPolicy(current)).version,
          }),
          settings: jsonEncode(
            const CompanionSettings(profileId: 'synthetic-native057').toJson(),
          ),
          model: 'offline',
        );
        await incomingNotes.output(run.id, '保留的部分总结输出', 'complete', '', null);
        await incoming.saveSummaryEdit(run.id, '备份人工整理版本必须保留');
        await incoming.saveSummaryDraft(run.id, '备份人工整理草稿必须保留');
        await AiRepository(local).saveProfile(profile);
        await AiRepository(incoming).saveProfile(profile);
        await AiRepository(local).saveSettings(
          localOne,
          const CompanionSettings(profileId: 'synthetic-native057'),
        );
        await AiRepository(incoming).saveSettings(
          current,
          const CompanionSettings(profileId: 'synthetic-native057'),
        );
        await AiRepository(incoming).saveSettings(
          dependency,
          const CompanionSettings(profileId: 'synthetic-native057'),
        );
        final localUsage = await usage(local, localOne, 37);
        final incomingUsage = await usage(incoming, current, 41);
        final localUsageRecord = Map<String, Object?>.from(
          (await local.customSelect('SELECT * FROM ai_usage_attempts').get())
              .single
              .data,
        );
        final localVault = SystemKeyVault(
          Directory(p.join(localRoot.path, 'secrets')),
        );
        await localVault.write(profile.id, 'synthetic-local-only-057');
        final cipher = File(
          p.join(localRoot.path, 'secrets', '${profile.id}.secret'),
        );
        final cipherHash = await _digest(cipher);
        final removed = SourceCleanup(incoming, incomingRoot);
        await step('fixture-remove-old-source', () async {
          await removed.commit(await removed.inspect(old));
        });
        // Cleanup correctly rejects a library with running work. Create the
        // interrupted checkpoint only after cleanup, so the backup still tests
        // retaining the manual version/draft and pausing the restored task.
        await incomingNotes.output(run.id, '保留的部分总结输出', 'running', '', null);
        final incomingCurrent = (await incoming.books()).singleWhere(
          (book) => book.id == current,
        );
        final incomingDependency = (await incoming.books()).singleWhere(
          (book) => book.id == dependency,
        );
        final currentHash = await _digest(File(incomingCurrent.path));
        final dependencyHash = await _digest(File(incomingDependency.path));
        final archive = await step(
          'fixture-backup',
          () => LibraryBackup(
            incoming,
            incomingRoot,
            incomingRoot,
          ).create(Directory(p.join(incomingRoot.path, 'export'))),
        );
        final seedPreview = await step(
          'fixture-inspect',
          () => LibraryBackup(local, localRoot, localRoot).inspect(archive),
        );
        expect(seedPreview.includesCredentials, false);
        final catalog = await SelectiveRestore(
          local,
          localRoot,
          localRoot,
        ).catalog(seedPreview);
        expect(catalog.incoming.length, 2);
        final inputEvidence = {
          'syntheticOnly': true,
          'archive': archive.path,
          'archiveSha256': await _digest(archive),
          'archiveBytes': await archive.length(),
          'localRoot': localRoot.path,
          'incomingRoot': incomingRoot.path,
          'incomingFamily': incomingFamily,
          'dependencyFamily': dependencyFamily,
          'localFamily': localFamily,
          'localOne': localOne,
          'localTwo': localTwo,
          'old': old,
          'current': current,
          'dependency': dependency,
          'incomingNote': incomingNote.id,
          'run': run.id,
          'currentHash': currentHash,
          'dependencyHash': dependencyHash,
          'oldHash': sha256.convert(utf8.encode(oldText)).toString(),
          'localUsage': localUsage,
          'incomingUsage': incomingUsage,
          'localUsageRecord': localUsageRecord,
          'localCipherSha256': cipherHash,
          'inspectedDirectory': seedPreview.directory,
        };
        await File(p.join(root.path, 'fixture.json'))
            .writeAsString(jsonEncode(inputEvidence));
        FilePicker.platform = FixturePicker([
          PlatformFile(
            name: 'synthetic.bandu',
            path: archive.path,
            size: await archive.length(),
          ),
        ]);
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: local,
              library: Directory(p.join(localRoot.path, 'originals')),
              container: localRoot,
              vault: localVault,
              requestFactory: () => ImmediateRequest((_) => offlineRequests++),
            ),
          ),
        );
        await until(
          tester,
          () async => find
              .byKey(ValueKey('shelf-open-$localOne'))
              .evaluate()
              .isNotEmpty,
        );
        await _tap(tester, find.byKey(ValueKey('shelf-open-$localOne')));
        await until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        await _tap(tester, find.byTooltip('更多'));
        await _tap(tester, find.text('存储与备份'));
        await until(
          tester,
          () async => find.byType(LibraryMaintenancePage).evaluate().isNotEmpty,
        );

        await openSelective();
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const ValueKey('selective-restore-review')),
              )
              .onPressed,
          isNull,
        );
        await _choice(tester, incomingFamily, '另存副本');
        await review();
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const ValueKey('selective-restore-prepare')),
              )
              .onPressed,
          isNull,
        );
        expect(find.textContaining('未选择'), findsWidgets);
        await shot('dependency-blocked');
        await _tap(tester, find.text('取消合并'));
        await until(
          tester,
          () async => find.textContaining('已取消合并').evaluate().isNotEmpty,
        );
        expect((await activeLibrary(localRoot)).path, localRoot.path);

        await openSelective();
        await _choice(tester, incomingFamily, '替换指定本机书籍');
        await _tap(
          tester,
          find.byKey(ValueKey('restore-target-$incomingFamily')),
        );
        await _tap(
          tester,
          find.byKey(ValueKey('restore-local-family-$localFamily')),
        );
        await _choice(tester, dependencyFamily, '另存副本');
        await review();
        final acknowledgment = find.byKey(
          const ValueKey('restore-replace-acknowledged'),
        );
        await _visible(tester, acknowledgment);
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const ValueKey('selective-restore-prepare')),
              )
              .onPressed,
          isNull,
        );
        await shot('replace-confirm-cancelled');
        await _tap(tester, find.text('取消合并'));
        await until(
          tester,
          () async => find.textContaining('已取消合并').evaluate().isNotEmpty,
        );
        expect((await activeLibrary(localRoot)).path, localRoot.path);
        expect((await localNotes.byId(keptNote.id))!.body, keptNote.body);

        await openSelective();
        await _choice(tester, incomingFamily, '另存副本');
        await _choice(tester, dependencyFamily, '另存副本');
        await review();
        expect(
          tester
              .widget<FilledButton>(
                find.byKey(const ValueKey('selective-restore-prepare')),
              )
              .onPressed,
          isNotNull,
        );
        await shot('copy-review');
        final lateNote = await localNotes.add(localTwo, '预览后保存的本机点子必须保留', []);
        await _tap(
          tester,
          find.byKey(const ValueKey('selective-restore-prepare')),
        );
        await until(
          tester,
          () async => find
              .byKey(const ValueKey('selective-restore-error'))
              .evaluate()
              .isNotEmpty,
        );
        expect(find.textContaining('重新预览'), findsWidgets);
        expect((await activeLibrary(localRoot)).path, localRoot.path);
        await _visible(
          tester,
          find.byKey(const ValueKey('selective-restore-error')),
        );
        await shot('stale-review-refused');
        final beforeSnapshot = File(
          p.join(root.path, 'local-before-final-review.sqlite'),
        );
        await local.customStatement('VACUUM INTO ?', [beforeSnapshot.path]);
        await review();
        await _tap(
          tester,
          find.byKey(const ValueKey('selective-restore-prepare')),
        );
        await until(
          tester,
          () async => find.textContaining('合并书库已验证并准备完成').evaluate().isNotEmpty,
        );
        await shot('merge-prepared');
        final active = await activeLibrary(localRoot);
        expect(active.path, isNot(localRoot.path));
        expect((await localNotes.byId(lateNote.id))!.body, lateNote.body);
        final mergedSnapshot = await File(p.join(active.path, 'reader.sqlite'))
            .copy(p.join(root.path, 'prepared-merged.sqlite'));
        final db = sqlite.sqlite3.open(
          mergedSnapshot.path,
          mode: sqlite.OpenMode.readOnly,
        );
        late int newCurrent, newDependency, newOld, newNote, newRun;
        late String importedProfile;
        late Map<String, Object?> mergedEvidence;
        try {
          final books = db.select(
            'SELECT id,path,title FROM books ORDER BY id',
          );
          expect(books.length, 5);
          expect(
            db.select('SELECT count(*) n FROM book_families').single['n'],
            4,
          );
          expect(db.select('PRAGMA foreign_key_check'), isEmpty);
          expect(
            db.select('PRAGMA integrity_check').single.values.single,
            'ok',
          );
          newCurrent =
              db.select(
                    'SELECT book_id FROM original_fingerprints WHERE sha256=?',
                    [currentHash],
                  ).single['book_id']
                  as int;
          newDependency =
              db.select(
                    'SELECT book_id FROM original_fingerprints WHERE sha256=?',
                    [dependencyHash],
                  ).single['book_id']
                  as int;
          final removedRow = db
              .select('SELECT book_id FROM removed_sources')
              .single;
          newOld = removedRow['book_id'] as int;
          expect(newCurrent, isNot(current));
          expect(newDependency, isNot(dependency));
          expect(newOld, isNot(old));
          expect(
            db.select(
              'SELECT parent_book_id FROM book_versions WHERE book_id=?',
              [newCurrent],
            ).single['parent_book_id'],
            newOld,
          );
          expect(
            db.select('SELECT count(*) n FROM blocks WHERE book_id=?', [
              newOld,
            ]).single['n'],
            0,
          );
          final oldPath =
              db.select('SELECT path FROM books WHERE id=?', [
                    newOld,
                  ]).single['path']
                  as String;
          expect(await File(oldPath).exists(), false);
          final noteRow = db.select(
            'SELECT id,book_id,attachments FROM ideas WHERE body=?',
            ['备份跨书点子必须保留'],
          ).single;
          newNote = noteRow['id'] as int;
          expect(newNote, isNot(incomingNote.id));
          expect(noteRow['book_id'], newCurrent);
          expect(
            jsonDecode(noteRow['attachments'] as String).single['book'],
            newCurrent,
          );
          final draft = jsonDecode(
            db.select('SELECT body FROM idea_drafts WHERE name=?', [
                  'new:$newCurrent:0',
                ]).single['body']
                as String,
          ) as Map;
          expect(draft['body'], '备份未完成草稿必须保留');
          expect(draft['context']['attachments'].single['book'], newCurrent);
          expect(
            db.select('SELECT body FROM idea_drafts WHERE name=?', [
              'new:$localOne:0',
            ]).single['body'],
            '本机未完成草稿必须保留',
          );
          final runRow = db.select(
            'SELECT id,status FROM idea_runs WHERE book_id=?',
            [newCurrent],
          ).single;
          newRun = runRow['id'] as int;
          expect(runRow['status'], 'paused');
          expect(
            db.select('SELECT body FROM idea_summary_edits WHERE run_id=?', [
              newRun,
            ]).single['body'],
            '备份人工整理版本必须保留',
          );
          expect(
            db.select('SELECT body FROM idea_drafts WHERE name=?', [
              'summary-edit:$newRun',
            ]).single['body'],
            '备份人工整理草稿必须保留',
          );
          expect(
            jsonDecode(
              db.select('SELECT snapshot FROM idea_runs WHERE id=?', [
                    newRun,
                  ]).single['snapshot']
                  as String,
            )['notes'].first['id'],
            newNote,
          );
          final mappedSummary = jsonDecode(
            db.select('SELECT snapshot FROM idea_runs WHERE id=?', [
                  newRun,
                ]).single['snapshot']
                as String,
          ) as Map;
          expect(
            (mappedSummary['sourceBooks'] as List)
                .map((book) => book['book'])
                .toSet(),
            {newCurrent, newDependency},
          );
          expect(
            (mappedSummary['notes'] as List).last['attachments'].single['book'],
            newDependency,
          );
          expect(db.select('SELECT count(*) n FROM ideas').single['n'], 5);
          expect(
            db.select('SELECT count(*) n FROM ai_usage_attempts').single['n'],
            2,
          );
          expect(
            db
                .select(
                  'SELECT reported_total FROM ai_usage_attempts ORDER BY id',
                )
                .map((r) => r['reported_total']),
            [37, 41],
          );
          expect(
            Map<String, Object?>.from(
              db.select('SELECT * FROM ai_usage_attempts WHERE id=?', [
                localUsage,
              ]).single,
            ),
            localUsageRecord,
          );
          importedProfile =
              jsonDecode(
                    db.select(
                          'SELECT config FROM companion_settings WHERE book_id=?',
                          [newCurrent],
                        ).single['config']
                        as String,
                  )['profileId']
                  as String;
          expect(importedProfile, isNot(profile.id));
          for (final row in books) {
            if (row['id'] == newOld) continue;
            expect(p.isWithin(active.path, row['path'] as String), true);
            expect(
              await _digest(File(row['path'] as String)),
              db.select(
                'SELECT sha256 FROM original_fingerprints WHERE book_id=?',
                [row['id']],
              ).single['sha256'],
            );
          }
          mergedEvidence = {
            'books': books.map((r) => Map<String, Object?>.from(r)).toList(),
            'families': db
                .select('SELECT * FROM book_families ORDER BY id')
                .map((r) => Map<String, Object?>.from(r))
                .toList(),
            'sourceVersions': db
                .select('SELECT * FROM book_versions ORDER BY book_id')
                .map((r) => Map<String, Object?>.from(r))
                .toList(),
            'notes': db
                .select('SELECT id,book_id,body FROM ideas ORDER BY id')
                .map((r) => Map<String, Object?>.from(r))
                .toList(),
            'usage': db
                .select(
                  'SELECT id,book_id,call_id,reported_total,state FROM ai_usage_attempts ORDER BY id',
                )
                .map((r) => Map<String, Object?>.from(r))
                .toList(),
            'newCurrent': newCurrent,
            'newDependency': newDependency,
            'newOld': newOld,
            'newNote': newNote,
            'newRun': newRun,
            'importedProfile': importedProfile,
            'removedOriginalPath': oldPath,
          };
        } finally {
          db.close();
        }
        final mergedVault = SystemKeyVault(
          Directory(p.join(active.path, 'secrets')),
        );
        expect(await mergedVault.read(profile.id), 'synthetic-local-only-057');
        expect(await mergedVault.read(importedProfile), isNull);
        expect(
          await _digest(
            File(p.join(active.path, 'secrets', '${profile.id}.secret')),
          ),
          cipherHash,
        );
        expect(offlineRequests, 0);

        // Resolve the activation exactly as main() does, then reopen the normal
        // app/store. This verifies restart behavior in-process, not a second OS
        // process launch, and the evidence reports that boundary explicitly.
        await tester.pumpWidget(const SizedBox.shrink());
        await local.close();
        localClosed = true;
        await incoming.close();
        incomingClosed = true;
        final restartRoot = await activeLibrary(localRoot);
        expect(restartRoot.path, active.path);
        reopened = ReaderStore(File(p.join(restartRoot.path, 'reader.sqlite')));
        await tester.pumpWidget(
          RepaintBoundary(
            key: capture,
            child: BanduApp(
              store: reopened,
              library: Directory(p.join(restartRoot.path, 'originals')),
              container: localRoot,
              vault: mergedVault,
              requestFactory: () => ImmediateRequest((_) => offlineRequests++),
            ),
          ),
        );
        await until(
          tester,
          () async => find
              .byKey(ValueKey('shelf-open-$newCurrent'))
              .evaluate()
              .isNotEmpty,
        );
        await shot('reopened-merged-shelf');
        await _tap(tester, find.byKey(ValueKey('shelf-open-$newCurrent')));
        await until(
          tester,
          () async => find.byType(EpubSurface).evaluate().isNotEmpty,
        );
        expect(
          tester.widget<EpubSurface>(find.byType(EpubSurface)).window.bookId,
          newCurrent,
        );
        expect(
          (await reopened.selection(newCurrent, 0, newText.length)).text,
          newText,
        );
        await shot('reopened-imported-reader');
        expect(offlineRequests, 0);
        expect(tester.takeException(), isNull);
        await File(p.join(root.path, 'result.json')).writeAsString(
          jsonEncode({
            'verified': true,
            'syntheticOnly': true,
            'version': '0.58.0',
            'schema': readerSchemaVersion,
            'processId': pid,
            'input': inputEvidence,
            'activeLibrary': active.path,
            'preparedMergedSnapshot': mergedSnapshot.path,
            'preparedMergedSha256': await _digest(mergedSnapshot),
            'localSnapshotBeforeFinalReview': beforeSnapshot.path,
            'localSnapshotSha256': await _digest(beforeSnapshot),
            'merged': mergedEvidence,
            'dependencyBlockedWithoutImplicitImport': true,
            'replaceCancelledWithoutActivation': true,
            'staleReviewRejected': true,
            'lateLocalNotePreserved': lateNote.id,
            'copyCollisionRemapped': true,
            'oldSourceMarkerPreserved': true,
            'sameBookAttachmentsAndCrossBookSummaryMapped': true,
            'localCiphertextPreserved': true,
            'importedProfileHasNoCredential': true,
            'importedRunningSummaryPaused': true,
            'historicalUsageAttempts': 2,
            'historicalReportedTotal': 78,
            'newRequestsDuringRestore': 0,
            'inProcessAppAndStoreReopenedThroughActiveLibrary': true,
            'secondOperatingSystemProcessLaunchTested': false,
            'screenshots': shots,
            'offlineRequests': offlineRequests,
            'realApiRequests': 0,
            'nativeFilePickerReplacedWithOwnedFixture': true,
            'testWarmUpFramesWhilePumpWaits': true,
          }),
        );
      } catch (error, stack) {
        await File(p.join(root.path, 'error.txt'))
            .writeAsString('$error\n$stack');
        rethrow;
      } finally {
        FilePicker.platform = previousPicker;
        await tester.pumpWidget(const SizedBox.shrink());
        if (!localClosed) await local.close();
        if (!incomingClosed) await incoming.close();
        await reopened?.close();
      }
    },
    timeout: const Timeout(Duration(minutes: 15)),
  );
}
