import 'package:flutter/material.dart';

/// Keep form actions in view on a desktop. At the minimum window height they
/// scroll with each tab so the fields and buttons can still be reached.
class SettingsTabBody extends StatelessWidget {
  const SettingsTabBody({
    super.key,
    required this.pages,
    required this.actions,
    this.error,
  });

  final List<List<Widget>> pages;
  final List<Widget> actions;
  final String? error;

  @override
  Widget build(BuildContext context) => Center(
    child: ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 720),
      child: LayoutBuilder(
        builder: (context, size) {
          final inline =
              size.maxHeight < 220 * MediaQuery.textScalerOf(context).scale(1);
          final footer = Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              const Divider(height: 1),
              if (error != null)
                Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 0),
                  child: Text(
                    error!,
                    style: TextStyle(
                      color: Theme.of(context).colorScheme.error,
                    ),
                  ),
                ),
              SafeArea(
                top: false,
                child: Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 8,
                  ),
                  child: Wrap(
                    alignment: WrapAlignment.end,
                    spacing: 12,
                    runSpacing: 6,
                    children: actions,
                  ),
                ),
              ),
            ],
          );
          return Column(
            children: [
              Expanded(
                child: TabBarView(
                  children: [
                    for (var i = 0; i < pages.length; i++)
                      ListView(
                        key: PageStorageKey(i),
                        padding: const EdgeInsets.fromLTRB(20, 12, 20, 24),
                        children: [...pages[i], if (inline) footer],
                      ),
                  ],
                ),
              ),
              if (!inline) footer,
            ],
          );
        },
      ),
    ),
  );
}
