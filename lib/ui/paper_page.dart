import 'dart:math' as math;

import 'package:flutter/material.dart';

/// A working sheet for notes, forms and reference lists. Keeps the header,
/// footer and floating actions aligned with the scrollable content.
class PaperPage extends StatelessWidget {
  const PaperPage({
    super.key,
    required this.appBar,
    required this.body,
    this.floatingActionButton,
    this.bottomNavigationBar,
    this.resizeToAvoidBottomInset,
  });
  final PreferredSizeWidget appBar;
  final Widget body;
  final Widget? floatingActionButton, bottomNavigationBar;
  final bool? resizeToAvoidBottomInset;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, bounds) {
        final gutter = math.max(0.0, (bounds.maxWidth - 1000) / 2);
        final page = Scaffold(
          appBar: appBar,
          body: body,
          backgroundColor: colors.surface,
          floatingActionButton: floatingActionButton,
          bottomNavigationBar: bottomNavigationBar,
          resizeToAvoidBottomInset: resizeToAvoidBottomInset,
        );
        // Paint the margins separately so window transparency never stacks
        // a second opaque sheet behind the content.
        Widget margin() =>
            Container(width: gutter, color: colors.surfaceContainerLow);
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            margin(),
            Expanded(
              child: MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  size: Size(bounds.maxWidth - 2 * gutter, bounds.maxHeight),
                ),
                child: DecoratedBox(
                  position: DecorationPosition.foreground,
                  decoration: BoxDecoration(
                    border: Border.symmetric(
                      vertical: BorderSide(
                        color: gutter >= 1
                            ? colors.outlineVariant
                            : Colors.transparent,
                      ),
                    ),
                  ),
                  child: page,
                ),
              ),
            ),
            margin(),
          ],
        );
      },
    );
  }
}

class PaperSectionTitle extends StatelessWidget {
  const PaperSectionTitle(this.title, {super.key});
  final String title;

  @override
  Widget build(BuildContext context) => Semantics(
    header: true,
    child: Padding(
      padding: const EdgeInsets.only(top: 12, bottom: 12),
      child: Row(
        children: [
          Flexible(
            child: Text(title, style: Theme.of(context).textTheme.titleLarge),
          ),
          const SizedBox(width: 18),
          const Expanded(child: Divider()),
        ],
      ),
    ),
  );
}
