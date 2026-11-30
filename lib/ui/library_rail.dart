import 'package:flutter/material.dart';

/// Persistent navigation in the library. Reading mode gives this space back
/// to the text and companion panel.
class LibraryRail extends StatelessWidget {
  const LibraryRail({
    super.key,
    required this.onIdeas,
    required this.onHistory,
    required this.onSettings,
  });
  final VoidCallback onIdeas, onHistory, onSettings;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    Widget entry(
      IconData icon,
      String label,
      VoidCallback? action, {
      bool current = false,
      Key? key,
    }) {
      final content = Row(
        children: [
          Icon(
            icon,
            size: 19,
            color: current ? colors.primary : colors.onSurfaceVariant,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Text(
              label,
              style: theme.textTheme.bodyMedium?.copyWith(
                fontWeight: current ? FontWeight.w600 : FontWeight.w400,
                color: current ? colors.onSecondaryContainer : colors.onSurface,
              ),
            ),
          ),
        ],
      );
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 2),
        child: Material(
          color: current ? colors.secondaryContainer : Colors.transparent,
          borderRadius: BorderRadius.circular(6),
          child: Semantics(
            selected: current,
            child: InkWell(
              key: key,
              onTap: action,
              borderRadius: BorderRadius.circular(6),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 13,
                  vertical: 12,
                ),
                child: content,
              ),
            ),
          ),
        ),
      );
    }

    return Container(
      width: 180,
      decoration: BoxDecoration(
        color: colors.surfaceContainer,
        border: Border(right: BorderSide(color: colors.outlineVariant)),
      ),
      child: SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(12, 22, 12, 14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Padding(
                padding: const EdgeInsets.fromLTRB(11, 0, 0, 22),
                child: Row(
                  children: [
                    const Bookplate(),
                    const SizedBox(width: 12),
                    Flexible(
                      child: Text('伴读', style: theme.textTheme.headlineSmall),
                    ),
                  ],
                ),
              ),
              const Divider(),
              Expanded(
                child: ListView(
                  padding: const EdgeInsets.only(top: 16),
                  children: [
                    entry(Icons.shelves, '我的书架', null, current: true),
                    entry(
                      Icons.lightbulb_outline,
                      '总灵感库',
                      onIdeas,
                      key: const ValueKey('global-idea-library'),
                    ),
                    entry(Icons.history, '阅读历史', onHistory),
                  ],
                ),
              ),
              const Divider(),
              entry(Icons.tune_outlined, '设置', onSettings),
            ],
          ),
        ),
      ),
    );
  }
}

class Bookplate extends StatelessWidget {
  const Bookplate({super.key});

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return ExcludeSemantics(
      child: Container(
        width: 32,
        height: 36,
        alignment: Alignment.center,
        decoration: BoxDecoration(
          color: colors.primary,
          borderRadius: const BorderRadius.only(
            topLeft: Radius.circular(4),
            bottomLeft: Radius.circular(4),
            topRight: Radius.circular(10),
            bottomRight: Radius.circular(2),
          ),
        ),
        child: Icon(
          Icons.menu_book_outlined,
          size: 21,
          color: colors.onPrimary,
        ),
      ),
    );
  }
}
