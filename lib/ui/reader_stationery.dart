import 'package:flutter/material.dart';

/// A running title shared by text, fixed-layout documents and comics.
class BookRunningTitle extends StatelessWidget {
  const BookRunningTitle({
    super.key,
    required this.title,
    required this.location,
  });
  final String title;
  final String location;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          location,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.labelMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 2),
        Text(
          title,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.titleLarge?.copyWith(
            fontFamily: 'SimSun',
            fontWeight: FontWeight.w600,
            height: 1.25,
          ),
        ),
      ],
    );
  }
}

/// The same folio line holds chapter turns and page numbers in every format.
class ReaderFolio extends StatelessWidget {
  const ReaderFolio({super.key, required this.children});
  final List<Widget> children;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return DecoratedBox(
      decoration: BoxDecoration(
        border: Border(top: BorderSide(color: theme.dividerColor)),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 8),
        child: DefaultTextStyle.merge(
          style: theme.textTheme.labelLarge?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: children,
          ),
        ),
      ),
    );
  }
}

/// Source excerpts read as marginal quotations, separate from generated text.
class MarginQuote extends StatelessWidget {
  const MarginQuote({
    super.key,
    required this.sourceLocation,
    required this.text,
  });
  final String sourceLocation;
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(14, 10, 12, 12),
      decoration: BoxDecoration(
        color: theme.colorScheme.surface,
        border: Border(
          left: BorderSide(color: theme.colorScheme.primary, width: 2),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Tooltip(
            message: sourceLocation,
            child: Text(
              '选中原文',
              style: theme.textTheme.labelMedium?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ),
          const SizedBox(height: 5),
          Text(
            text,
            style: theme.textTheme.bodyLarge?.copyWith(
              fontFamily: 'SimSun',
              height: 1.65,
            ),
          ),
        ],
      ),
    );
  }
}

class ReadingSectionTitle extends StatelessWidget {
  const ReadingSectionTitle(this.text, {super.key});
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Padding(
      padding: const EdgeInsets.fromLTRB(0, 18, 0, 12),
      child: Row(
        children: [
          Flexible(
            child: Text(
              text,
              style: theme.textTheme.titleMedium?.copyWith(
                fontFamily: 'SimSun',
                fontSize: 19,
                fontWeight: FontWeight.w600,
              ),
            ),
          ),
          const SizedBox(width: 14),
          Expanded(child: Divider(color: theme.dividerColor, height: 1)),
        ],
      ),
    );
  }
}
