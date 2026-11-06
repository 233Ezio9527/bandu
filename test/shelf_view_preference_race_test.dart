import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/data/shelf_view_preferences.dart';
import 'package:bandu_reader/ui/shelf_view.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';

final class _Io extends IOOverrides {
  _Io(this.target);
  final String target;
  bool holdRead = false, holdWrite = false, failNextRename = false;
  final readEntered = Completer<void>(), writeEntered = Completer<void>();
  final writeCompleted = Completer<void>();
  final readRelease = Completer<void>(), writeRelease = Completer<void>();
  @override
  File createFile(String path) {
    final file = super.createFile(path);
    return path == target || path.startsWith('$target.')
        ? _File(file, this)
        : file;
  }
}

class _File implements File {
  _File(this.file, this.owner);
  final File file;
  final _Io owner;
  @override
  String get path => file.path;
  @override
  String resolveSymbolicLinksSync() => file.resolveSymbolicLinksSync();
  @override
  Future<bool> exists() => file.exists();
  @override
  Future<int> length() => file.length();
  @override
  Future<String> readAsString({Encoding encoding = utf8}) async {
    final captured = await file.readAsString(encoding: encoding);
    if (path == owner.target && owner.holdRead) {
      owner.holdRead = false;
      owner.readEntered.complete();
      await owner.readRelease.future;
    }
    return captured;
  }

  @override
  Future<File> writeAsString(
    String contents, {
    FileMode mode = FileMode.write,
    Encoding encoding = utf8,
    bool flush = false,
  }) => file.writeAsString(
    contents,
    mode: mode,
    encoding: encoding,
    flush: flush,
  );
  @override
  Future<File> rename(String newPath) async {
    if (newPath == owner.target && owner.failNextRename) {
      owner.failNextRename = false;
      throw const FileSystemException(
        'Synthetic device preference rename failure',
      );
    }
    final held = newPath == owner.target && owner.holdWrite;
    if (held) {
      owner.holdWrite = false;
      owner.writeEntered.complete();
      await owner.writeRelease.future;
    }
    final result = await file.rename(newPath);
    if (held) {
      owner.writeCompleted.complete();
    }
    return result;
  }

  @override
  Future<FileSystemEntity> delete({bool recursive = false}) =>
      file.delete(recursive: recursive);
  @override
  dynamic noSuchMethod(Invocation invocation) =>
      throw StateError('Unexpected File API: ${invocation.memberName}');
}

class _Fixture {
  _Fixture(this.root);
  final Directory root;
  final store = ReaderStore.forTest(NativeDatabase.memory());
  late final shelf = ShelfRepository(store, root);
  Widget app(int generation) => MaterialApp(
    home: Scaffold(
      body: ShelfView(
        key: ValueKey(generation),
        repository: shelf,
        onOpen: (_) async {},
        canMutate: () => true,
      ),
    ),
  );
  Future<void> seed() async {
    await ShelfViewPreferences(root).save(const ShelfViewSettings());
    await store.addBook('Synthetic book', '/synthetic.txt');
  }

  bool ready() =>
      find.text('共 1 本').evaluate().isNotEmpty &&
      find.byType(LinearProgressIndicator).evaluate().isEmpty;
}

Future<T> _finish<T>(WidgetTester tester, Future<T> future) async {
  var done = false;
  T? value;
  Object? failure;
  StackTrace? stack;
  unawaited(
    future.then<void>(
      (result) {
        value = result;
        done = true;
      },
      onError: (Object error, StackTrace trace) {
        failure = error;
        stack = trace;
        done = true;
      },
    ),
  );
  await waitForRealUi(
    tester,
    () => done,
    reason: 'Preference operation did not settle',
  );
  if (failure != null) {
    Error.throwWithStackTrace(failure!, stack!);
  }
  return value as T;
}

void main() {
  testWidgets(
    'device preference controls wait for initialization before accepting a choice',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-shelf-preference-race-'),
      ))!;
      final fixture = _Fixture(root);
      final prior = IOOverrides.current;
      final io = _Io(
        '${root.path}${Platform.pathSeparator}device-shelf-view.json',
      )..holdRead = true;
      try {
        await tester.runAsync(fixture.seed);
        IOOverrides.global = io;
        await tester.pumpWidget(fixture.app(0));
        await waitForRealUi(tester, () => io.readEntered.isCompleted);
        final toggle = find.byKey(const ValueKey('shelf-view-toggle'));
        expect(tester.widget<IconButton>(toggle).onPressed, isNull);
        expect(
          tester
              .widget<DropdownButton<ShelfOrder>>(
                find.byKey(const ValueKey('shelf-order')),
              )
              .onChanged,
          isNull,
        );
        expect(
          tester
              .widget<DropdownButton<String>>(
                find.byKey(const ValueKey('shelf-type')),
              )
              .onChanged,
          isNull,
        );
        io.readRelease.complete();
        await waitForRealUi(tester, fixture.ready);
        await tester.tap(toggle);
        await tester.pump();
        expect(
          find.byTooltip('切换为封面视图'),
          findsOneWidget,
          reason:
              'The choice accepted after initialization must remain selected',
        );
      } finally {
        if (!io.readRelease.isCompleted) {
          io.readRelease.complete();
        }
        await tester.pumpWidget(const SizedBox.shrink());
        IOOverrides.global = prior;
        await tester.runAsync(fixture.store.close);
        await tester.runAsync(() => root.delete(recursive: true));
        await tester.binding.setSurfaceSize(null);
      }
    },
  );

  testWidgets(
    'a disposed shelf preference write cannot replace a newer reopened shelf choice',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1200, 900));
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-shelf-preference-race-'),
      ))!;
      final fixture = _Fixture(root);
      final prior = IOOverrides.current;
      final io = _Io(
        '${root.path}${Platform.pathSeparator}device-shelf-view.json',
      );
      Timer? fallback;
      try {
        await tester.runAsync(fixture.seed);
        IOOverrides.global = io;
        await tester.pumpWidget(fixture.app(0));
        await waitForRealUi(tester, fixture.ready);
        io.holdWrite = true;
        await tester.tap(find.byKey(const ValueKey('shelf-view-toggle')));
        await waitForRealUi(tester, () => io.writeEntered.isCompleted);
        await tester.pumpWidget(const SizedBox.shrink());
        await tester.pumpWidget(fixture.app(1));
        // A shared preference queue may legitimately defer the new initial read.
        // Release that queue independently; assertions use the actual final file.
        fallback = Timer(const Duration(seconds: 2), () {
          if (!io.writeRelease.isCompleted) {
            io.writeRelease.complete();
          }
        });
        await waitForRealUi(tester, fixture.ready);
        fallback.cancel();
        await tester.tap(find.byKey(const ValueKey('shelf-order')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('最近阅读').last);
        final target = File(io.target);
        await waitForRealUi(
          tester,
          () => find.text('最近阅读').evaluate().isNotEmpty,
        );
        var recentSaved = false;
        final watch = Stopwatch()..start();
        while (!recentSaved && watch.elapsed < const Duration(seconds: 15)) {
          final raw = await tester.runAsync(target.readAsString);
          recentSaved = jsonDecode(raw!)['order'] == 'recent';
          await tester.pump(const Duration(milliseconds: 50));
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
        }
        expect(recentSaved, true);
        if (!io.writeRelease.isCompleted) {
          io.writeRelease.complete();
        }
        await waitForRealUi(tester, () => io.writeCompleted.isCompleted);
        final saved = await tester.runAsync(
          () => ShelfViewPreferences(root).load(),
        );
        expect(
          saved!.order,
          ShelfOrder.recent,
          reason: 'Older route write must not win after the newer choice',
        );
      } finally {
        fallback?.cancel();
        if (!io.writeRelease.isCompleted) {
          io.writeRelease.complete();
        }
        await tester.pumpWidget(const SizedBox.shrink());
        IOOverrides.global = prior;
        await tester.runAsync(fixture.store.close);
        await tester.runAsync(() => root.delete(recursive: true));
        await tester.binding.setSurfaceSize(null);
      }
    },
  );

  testWidgets('failed preference save does not poison a newer queued save', (
    tester,
  ) async {
    final root = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('bandu-shelf-preference-race-'),
    ))!;
    final prior = IOOverrides.current;
    final io = _Io(
      '${root.path}${Platform.pathSeparator}device-shelf-view.json',
    );
    try {
      await tester.runAsync(
        () => ShelfViewPreferences(root).save(const ShelfViewSettings()),
      );
      IOOverrides.global = io;
      io.failNextRename = true;
      await tester.runAsync(() async {
        final failed = ShelfViewPreferences(root)
            .save(const ShelfViewSettings(list: true));
        final recovered = ShelfViewPreferences(root)
            .save(const ShelfViewSettings(order: ShelfOrder.recent));
        await expectLater(failed, throwsA(isA<FileSystemException>()));
        await recovered;
        final saved = await ShelfViewPreferences(root).load();
        expect(saved.order, ShelfOrder.recent);
        expect(saved.list, false);
        expect(
          await root
              .list()
              .where((file) => file.path.endsWith('.pending'))
              .toList(),
          isEmpty,
        );
      });
    } finally {
      IOOverrides.global = prior;
      await tester.runAsync(() => root.delete(recursive: true));
    }
  });

  testWidgets('a blocked device file does not block a different library root', (
    tester,
  ) async {
    final first = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('bandu-shelf-preference-race-'),
    ))!;
    final second = (await tester.runAsync(
      () => Directory.systemTemp.createTemp('bandu-shelf-preference-other-'),
    ))!;
    final prior = IOOverrides.current;
    final io = _Io(
      '${first.path}${Platform.pathSeparator}device-shelf-view.json',
    )..holdWrite = true;
    Future<void>? pending, independent;
    try {
      IOOverrides.global = io;
      pending = ShelfViewPreferences(first)
          .save(const ShelfViewSettings(list: true));
      await waitForRealUi(tester, () => io.writeEntered.isCompleted);
      var finished = false;
      independent = ShelfViewPreferences(second)
          .save(const ShelfViewSettings(order: ShelfOrder.recent))
          .then((_) => finished = true);
      await waitForRealUi(
        tester,
        () => finished,
        reason: 'Independent device preference file was blocked',
      );
      final saved = await tester.runAsync(
        () => ShelfViewPreferences(second).load(),
      );
      expect(saved!.order, ShelfOrder.recent);
      expect(io.writeCompleted.isCompleted, false);
    } finally {
      if (!io.writeRelease.isCompleted) {
        io.writeRelease.complete();
      }
      if (pending != null) {
        await _finish(tester, pending);
      }
      if (independent != null) {
        await _finish(tester, independent);
      }
      IOOverrides.global = prior;
      await tester.runAsync(() async {
        await first.delete(recursive: true);
        await second.delete(recursive: true);
      });
    }
  });

  testWidgets(
    'restored-library device aliases wait for the same pending preference file',
    (tester) async {
      final root = (await tester.runAsync(
        () => Directory.systemTemp.createTemp('bandu-shelf-preference-race-'),
      ))!;
      final prior = IOOverrides.current;
      final io = _Io(
        '${root.path}${Platform.pathSeparator}device-shelf-view.json',
      )..holdWrite = true;
      Future<void>? pending;
      Future<ShelfViewSettings>? reading;
      try {
        IOOverrides.global = io;
        pending = ShelfViewPreferences(
          root,
        ).save(const ShelfViewSettings(list: true, order: ShelfOrder.recent));
        await waitForRealUi(tester, () => io.writeEntered.isCompleted);
        var finished = false;
        reading =
            ShelfViewPreferences(
              Directory('${root.path}/restored-libraries/restore-synthetic'),
            ).load().then((value) {
              finished = true;
              return value;
            });
        await tester.pump(const Duration(milliseconds: 250));
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 100)),
        );
        expect(
          finished,
          false,
          reason: 'Alias load cannot return the previous device preference',
        );
        io.writeRelease.complete();
        final result = await _finish(tester, reading);
        expect(result.list, true);
        expect(result.order, ShelfOrder.recent);
      } finally {
        if (!io.writeRelease.isCompleted) {
          io.writeRelease.complete();
        }
        if (pending != null) {
          await _finish(tester, pending);
        }
        if (reading != null) {
          await _finish(tester, reading);
        }
        IOOverrides.global = prior;
        await tester.runAsync(() => root.delete(recursive: true));
      }
    },
  );
}
