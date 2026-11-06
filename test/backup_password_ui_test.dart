import 'package:bandu_reader/ui/backup_password.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  WidgetController.hitTestWarningShouldBeFatal = true;
  for (final size in [
    const Size(393, 852),
    const Size(852, 393),
    const Size(800, 1280),
    const Size(1280, 800),
  ]) {
    testWidgets(
      'password confirmation, visibility and cancellation fit $size',
      (tester) async {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        tester.view.viewInsets = FakeViewPadding(
          bottom: size.width < 900 ? 150 : 0,
        );
        addTearDown(() {
          tester.view.resetPhysicalSize();
          tester.view.resetDevicePixelRatio();
          tester.view.resetViewInsets();
        });
        String? result;
        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: TextButton(
                  onPressed: () async {
                    result = await askBackupPassword(
                      context,
                      confirm: true,
                      includesCredentials: true,
                    );
                  },
                  child: const Text('设置'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('设置'));
        await tester.pumpAndSettle();
        final create = find.widgetWithText(FilledButton, '创建密码备份');
        await tester.tap(create);
        await tester.pumpAndSettle();
        expect(find.text('备份密码需要 8–1024 个字符'), findsOneWidget);
        final password = find.byKey(const ValueKey('backup-password')),
            confirm = find.byKey(const ValueKey('backup-password-confirm'));
        await tester.ensureVisible(password);
        await tester.enterText(password, '合成备份口令1234');
        await tester.ensureVisible(confirm);
        await tester.enterText(confirm, '另一个合成口令1234');
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        await tester.tap(create);
        await tester.pumpAndSettle();
        expect(find.text('两次输入的密码不一致'), findsOneWidget);
        await tester.ensureVisible(confirm);
        await tester.enterText(confirm, '合成备份口令1234');
        FocusManager.instance.primaryFocus?.unfocus();
        await tester.pumpAndSettle();
        final visibility = find.byWidgetPredicate(
          (w) => w is IconButton && w.tooltip == '显示密码',
        );
        await Scrollable.ensureVisible(
          tester.element(visibility),
          alignment: .5,
        );
        await tester.pumpAndSettle();
        expect(visibility.hitTestable(), findsOneWidget);
        await tester.tap(visibility);
        await tester.pumpAndSettle();
        expect(tester.widget<TextField>(password).obscureText, false);
        await tester.tap(create);
        await tester.pumpAndSettle();
        expect(result, '合成备份口令1234');
        expect(find.byType(AlertDialog), findsNothing);
        expect(tester.takeException(), isNull);
        await tester.tap(find.text('设置'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
        expect(result, isNull);
      },
      variant: TargetPlatformVariant({
        TargetPlatform.windows,
        TargetPlatform.android,
      }),
    );
  }
}
