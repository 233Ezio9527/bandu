import 'dart:math' as math;

import 'package:flutter/material.dart';

import '../core/markdown_presentation.dart';

/// A table never expands an entire source window into cell widgets. Only the
/// explicitly displayed row/column slice is mounted and selectable. The source
/// owner continues to compute actual visible glyph ranges for spoiler scope.
class MarkdownSourceTable extends StatefulWidget {
  const MarkdownSourceTable({
    super.key,
    required this.rows,
    required this.columns,
    required this.cellBuilder,
    required this.onPageChanged,
    required this.onBeforePageChange,
    this.focusOffset,
  });
  final List<MarkdownBlock> rows;
  final int columns;
  final int? focusOffset;
  final Widget Function(BuildContext, MarkdownBlock, int) cellBuilder;
  final VoidCallback onPageChanged;
  final VoidCallback onBeforePageChange;
  static const maxRows = 12, maxColumns = 8;
  @override
  State<MarkdownSourceTable> createState() => _MarkdownSourceTableState();
}

class _MarkdownSourceTableState extends State<MarkdownSourceTable> {
  int _row = 0, _column = 0;
  @override
  void initState() {
    super.initState();
    _focus();
  }

  @override
  void didUpdateWidget(MarkdownSourceTable oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.focusOffset != widget.focusOffset) _focus();
    _row = _row.clamp(0, math.max(0, widget.rows.length - 1));
    _column = _column.clamp(0, math.max(0, widget.columns - 1));
  }

  void _focus() {
    final offset = widget.focusOffset;
    if (offset == null) return;
    final row = widget.rows.indexWhere(
      (r) => r.start <= offset && r.end >= offset,
    );
    if (row < 0) return;
    _row = row ~/ MarkdownSourceTable.maxRows * MarkdownSourceTable.maxRows;
    final cells = widget.rows[row].cells;
    var column = cells.indexWhere((c) => c.start <= offset && c.end >= offset);
    if (column < 0) column = cells.indexWhere((c) => c.start >= offset);
    _column = column < 0 ? math.max(0, cells.length - 1) : column;
  }

  void _change(VoidCallback operation) {
    widget.onBeforePageChange();
    setState(operation);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) widget.onPageChanged();
    });
  }

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, box) {
      final columns = (box.maxWidth / 120).floor().clamp(
        1,
        MarkdownSourceTable.maxColumns,
      );
      final firstColumn = _column ~/ columns * columns;
      final endColumn = math.min(widget.columns, firstColumn + columns);
      final endRow = math.min(
        widget.rows.length,
        _row + MarkdownSourceTable.maxRows,
      );
      final tableId = widget.rows.first.tableId;
      final scheme = Theme.of(context).colorScheme;
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            SelectionContainer.disabled(
              child: Wrap(
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '表格 · 行 ${_row + 1}–$endRow / ${widget.rows.length} · 列 ${firstColumn + 1}–$endColumn / ${widget.columns}',
                    key: ValueKey('markdown-table-range-$tableId'),
                  ),
                  if (widget.rows.length > MarkdownSourceTable.maxRows) ...[
                    IconButton(
                      key: ValueKey('markdown-table-prev-row-$tableId'),
                      tooltip: '上一组表格行',
                      onPressed: _row == 0
                          ? null
                          : () => _change(
                              () => _row = math.max(
                                0,
                                _row - MarkdownSourceTable.maxRows,
                              ),
                            ),
                      icon: const Icon(Icons.keyboard_arrow_up),
                    ),
                    IconButton(
                      key: ValueKey('markdown-table-next-row-$tableId'),
                      tooltip: '下一组表格行',
                      onPressed: endRow >= widget.rows.length
                          ? null
                          : () => _change(() => _row = endRow),
                      icon: const Icon(Icons.keyboard_arrow_down),
                    ),
                  ],
                  if (widget.columns > columns) ...[
                    IconButton(
                      key: ValueKey('markdown-table-prev-column-$tableId'),
                      tooltip: '上一组表格列',
                      onPressed: firstColumn == 0
                          ? null
                          : () => _change(
                              () =>
                                  _column = math.max(0, firstColumn - columns),
                            ),
                      icon: const Icon(Icons.chevron_left),
                    ),
                    IconButton(
                      key: ValueKey('markdown-table-next-column-$tableId'),
                      tooltip: '下一组表格列',
                      onPressed: endColumn >= widget.columns
                          ? null
                          : () => _change(() => _column = endColumn),
                      icon: const Icon(Icons.chevron_right),
                    ),
                  ],
                ],
              ),
            ),
            Table(
              key: ValueKey('markdown-source-table-$tableId'),
              border: TableBorder.all(color: scheme.outlineVariant),
              defaultVerticalAlignment: TableCellVerticalAlignment.top,
              children: [
                for (final row in widget.rows.sublist(_row, endRow))
                  TableRow(
                    decoration: row.header
                        ? BoxDecoration(color: scheme.surfaceContainerHighest)
                        : null,
                    children: [
                      for (
                        var column = firstColumn;
                        column < endColumn;
                        column++
                      )
                        Padding(
                          padding: const EdgeInsets.all(8),
                          child: widget.cellBuilder(context, row, column),
                        ),
                    ],
                  ),
              ],
            ),
          ],
        ),
      );
    },
  );
}
