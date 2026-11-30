import 'package:flutter/material.dart';

/// Keep the hand's variation selector and both emoji in the same emoji font.
class IdeaLabel extends StatelessWidget {
  const IdeaLabel({super.key});

  static const text = '欸☝️🤓';
  static const action = '欸☝️🤓 · 记录灵感';

  static TextSpan _span(BuildContext context) {
    final windows = Theme.of(context).platform == TargetPlatform.windows;
    final style = DefaultTextStyle.of(context).style;
    return TextSpan(
      style: style.copyWith(
        fontFamily: windows ? 'Microsoft YaHei' : style.fontFamily,
        fontFamilyFallback: const [
          'Microsoft YaHei',
          'Noto Sans CJK SC',
          'SimSun',
        ],
        fontWeight: MediaQuery.boldTextOf(context)
            ? FontWeight.bold
            : style.fontWeight,
      ),
      children: [
        const TextSpan(text: '欸'),
        TextSpan(
          text: '☝️🤓',
          style: TextStyle(
            fontFamily: windows ? 'Segoe UI Emoji' : 'Noto Color Emoji',
            fontFamilyFallback: const ['Apple Color Emoji', 'Segoe UI Emoji'],
            fontWeight: FontWeight.normal,
            letterSpacing: 0,
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) => Text.rich(
    _span(context),
    maxLines: 1,
    softWrap: false,
    semanticsLabel: text,
  );
}

/// The collapsed reading bar can share its last few pixels with other actions.
/// Measure the shaped label inside the button, after padding and text scaling.
class IdeaActionButton extends StatelessWidget {
  const IdeaActionButton({super.key, required this.onPressed});

  final VoidCallback onPressed;

  @override
  Widget build(BuildContext context) => Tooltip(
    message: IdeaLabel.action,
    excludeFromSemantics: true,
    child: TextButton(
      onPressed: onPressed,
      style: TextButton.styleFrom(
        minimumSize: const Size(32, 40),
        padding: const EdgeInsets.symmetric(horizontal: 2),
        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
      ),
      child: Semantics(
        label: IdeaLabel.action,
        excludeSemantics: true,
        child: LayoutBuilder(
          builder: (context, bounds) {
            final label = TextPainter(
              text: IdeaLabel._span(context),
              textScaler: MediaQuery.textScalerOf(context),
              textDirection: Directionality.of(context),
              locale: Localizations.maybeLocaleOf(context),
              maxLines: 1,
            )..layout();
            final fits =
                label.width.ceil() <= bounds.maxWidth &&
                label.height.ceil() <= bounds.maxHeight;
            label.dispose();
            return fits
                ? const IdeaLabel()
                : const Icon(Icons.lightbulb_outline, size: 20);
          },
        ),
      ),
    ),
  );
}
