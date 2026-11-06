import 'dart:io';

import 'package:bandu_reader/data/reader_store.dart';
import 'package:bandu_reader/data/shelf_repository.dart';
import 'package:bandu_reader/ui/shelf_view.dart';
import 'package:drift/native.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

import 'helpers/real_ui_wait.dart';

void main() {
  for (final size in [const Size(393, 852), const Size(1280, 720)]) {
    testWidgets(
      'shelf bounds mounted covers and reaches both ends of its page at $size',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        final store = ReaderStore.forTest(NativeDatabase.memory());
        addTearDown(store.close);
        final repository = ShelfRepository(store, Directory.systemTemp);
        final page = await tester.runAsync(() async {
          for (var i = 0; i < 24; i++) {
            final id = await store.addBook('窗口样本 $i', '/synthetic-$i.txt');
            await store.setState(id, 'ready');
          }
          return repository.page();
        });
        final first = page!.books.first.book.id,
            last = page.books.last.book.id,
            opened = <int>[];
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              appBar: AppBar(title: const Text('伴读')),
              body: ShelfView(
                repository: repository,
                onOpen: (book) async {
                  opened.add(book.id);
                },
                canMutate: () => true,
              ),
            ),
          ),
        );
        await waitForRealUi(
          tester,
          () => find.byKey(ValueKey('shelf-open-$first')).evaluate().isNotEmpty,
        );
        int mountedCovers() => find
            .byWidgetPredicate(
              (w) =>
                  w is InkWell &&
                  w.key is ValueKey<String> &&
                  (w.key as ValueKey<String>).value.startsWith('shelf-open-'),
            )
            .evaluate()
            .length;
        void expectMountedCardsVisible() {
          final viewport = tester.getRect(
            find.byKey(const ValueKey('shelf-scroll')),
          );
          final covers = find.byWidgetPredicate(
            (w) =>
                w is InkWell &&
                w.key is ValueKey<String> &&
                (w.key as ValueKey<String>).value.startsWith('shelf-open-'),
          );
          for (var i = 0; i < covers.evaluate().length; i++) {
            final card = find
                .ancestor(
                  of: covers.at(i),
                  matching: find.byType(LongPressDraggable<int>),
                )
                .first;
            expect(tester.getRect(card).overlaps(viewport), isTrue);
          }
        }

        expect(mountedCovers(), inInclusiveRange(1, 23));
        expect(find.byKey(ValueKey('shelf-open-$last')), findsNothing);
        final scroll = find
            .descendant(
              of: find.byKey(const ValueKey('shelf-scroll')),
              matching: find.byType(Scrollable),
            )
            .first;
        final end = find.byKey(ValueKey('shelf-open-$last'));
        await tester.scrollUntilVisible(
          end,
          300,
          scrollable: scroll,
          maxScrolls: 40,
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(end);
        await tester.pumpAndSettle();
        expect(end.hitTestable(), findsOneWidget);
        await tester.tap(end);
        await tester.pumpAndSettle();
        expect(opened, [last]);
        expectMountedCardsVisible();
        final start = find.byKey(ValueKey('shelf-open-$first'));
        await tester.scrollUntilVisible(
          start,
          -300,
          scrollable: scroll,
          maxScrolls: 40,
        );
        await tester.pumpAndSettle();
        await tester.ensureVisible(start);
        await tester.pumpAndSettle();
        expect(start.hitTestable(), findsOneWidget);
        expectMountedCardsVisible();
        expect(tester.takeException(), isNull);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }
}
