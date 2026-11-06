import 'package:flutter/material.dart';

import '../data/reading_options.dart';
import 'window_appearance.dart';

/// Marks a parent that already paints this book's background across the workspace.
class ReadingCanvasBackground extends InheritedWidget {
  const ReadingCanvasBackground({super.key, required super.child});
  static bool provided(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<ReadingCanvasBackground>() !=
      null;
  @override
  bool updateShouldNotify(ReadingCanvasBackground oldWidget) => false;
}

/// A per-book text canvas with independent device background and text alpha.
class ReadingCanvas extends StatelessWidget {
  const ReadingCanvas({super.key, required this.options, required this.child});
  final ReadingOptions options;
  final Widget child;
  @override
  Widget build(BuildContext context) => ColoredBox(
    color: ReadingCanvasBackground.provided(context)
        ? Colors.transparent
        : options.background == null
        ? Theme.of(context).scaffoldBackgroundColor
        : WindowAppearance.of(context).background(Color(options.background!)),
    child: DefaultTextStyle.merge(
      style: TextStyle(
        color: WindowAppearance.of(context)
            .foreground(Color(options.foreground ?? 0xff343c39)),
      ),
      child: child,
    ),
  );
}
