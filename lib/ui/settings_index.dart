import 'package:flutter/material.dart';

import 'paper_page.dart';

class SettingsGroup {
  const SettingsGroup(this.title, this.icon, this.items);
  final String title;
  final IconData icon;
  final List<SettingsItem> items;
}

class SettingsItem {
  const SettingsItem(this.title, this.detail, this.open);
  final String title;
  final String detail;
  final VoidCallback? open;
}

class SettingsIndexPage extends StatefulWidget {
  const SettingsIndexPage({super.key, required this.groups, this.bookTitle});

  final List<SettingsGroup> groups;
  final String? bookTitle;

  @override
  State<SettingsIndexPage> createState() => _SettingsIndexPageState();
}

class _SettingsIndexPageState extends State<SettingsIndexPage> {
  String? _selectedTitle;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final groups = widget.groups;
    final group =
        groups.where((g) => g.title == _selectedTitle).firstOrNull ??
        groups.first;
    return PaperPage(
      appBar: AppBar(title: const Text('设置')),
      body: SafeArea(
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 1020),
            child: LayoutBuilder(
              builder: (context, bounds) {
                final wide = bounds.maxWidth >= 680;
                final pad = wide ? 32.0 : 16.0;
                final entries = ListView(
                  key: PageStorageKey(group.title),
                  padding: EdgeInsets.fromLTRB(pad, wide ? 32 : 14, pad, 24),
                  children: [
                    Semantics(
                      header: true,
                      child: Text(
                        group.title,
                        style: theme.textTheme.headlineSmall,
                      ),
                    ),
                    if (group == groups.first && widget.bookTitle != null)
                      Padding(
                        padding: const EdgeInsets.only(top: 6),
                        child: Text(
                          widget.bookTitle!,
                          style: theme.textTheme.bodySmall,
                        ),
                      ),
                    const SizedBox(height: 16),
                    const Divider(height: 1),
                    for (final item in group.items) ...[
                      ListTile(
                        contentPadding: const EdgeInsets.symmetric(
                          horizontal: 4,
                          vertical: 9,
                        ),
                        title: Text(item.title),
                        subtitle: Text(item.detail),
                        trailing: const Icon(Icons.chevron_right, size: 20),
                        enabled: item.open != null,
                        onTap: item.open,
                      ),
                      const Divider(height: 1),
                    ],
                  ],
                );
                if (!wide) {
                  return Column(
                    children: [
                      Padding(
                        padding: const EdgeInsets.fromLTRB(16, 16, 16, 0),
                        child: DropdownButtonFormField<String>(
                          key: ValueKey(group.title),
                          initialValue: group.title,
                          isExpanded: true,
                          decoration: const InputDecoration(labelText: '设置类别'),
                          items: [
                            for (var i = 0; i < groups.length; i++)
                              DropdownMenuItem(
                                value: groups[i].title,
                                child: Text(groups[i].title),
                              ),
                          ],
                          onChanged: (value) {
                            if (value != null) {
                              setState(() => _selectedTitle = value);
                            }
                          },
                        ),
                      ),
                      Expanded(child: entries),
                    ],
                  );
                }
                return Row(
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    SizedBox(
                      width: 212,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(horizontal: 12),
                        child: ListView(
                          padding: const EdgeInsets.only(top: 32, bottom: 24),
                          children: [
                            for (var i = 0; i < groups.length; i++)
                              Padding(
                                padding: const EdgeInsets.only(bottom: 4),
                                child: ListTile(
                                  selected: groups[i] == group,
                                  leading: Icon(groups[i].icon, size: 19),
                                  horizontalTitleGap: 12,
                                  selectedTileColor:
                                      theme.colorScheme.secondaryContainer,
                                  selectedColor:
                                      theme.colorScheme.onSecondaryContainer,
                                  shape: RoundedRectangleBorder(
                                    borderRadius: BorderRadius.circular(6),
                                  ),
                                  title: Text(groups[i].title),
                                  onTap: () => setState(
                                    () => _selectedTitle = groups[i].title,
                                  ),
                                ),
                              ),
                          ],
                        ),
                      ),
                    ),
                    const VerticalDivider(width: 1),
                    Expanded(child: entries),
                  ],
                );
              },
            ),
          ),
        ),
      ),
    );
  }
}
