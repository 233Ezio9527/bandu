import 'package:flutter/material.dart';

/// VS16 requests emoji presentation; isolate the symbols from Chinese font
/// selection so Windows doesn't choose a monochrome CJK pointing-hand glyph.
class IdeaLabel extends StatelessWidget {
  const IdeaLabel({super.key});
  @override
  Widget build(BuildContext context) => Text.rich(
    TextSpan(
      children: [
        const TextSpan(text: '欸'),
        TextSpan(
          text: '\u261d\ufe0f\ud83e\udd13',
          style: TextStyle(
            fontFamily: Theme.of(context).platform == TargetPlatform.windows
                ? 'Segoe UI Emoji'
                : null,
            fontFamilyFallback: const ['Noto Color Emoji', 'Apple Color Emoji'],
          ),
        ),
      ],
    ),
    semanticsLabel: '欸☝️🤓',
  );
}
