import 'dart:io';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/material.dart';
import 'package:path/path.dart' as p;

import '../data/reader_store.dart';
import '../data/shelf_layout.dart';
import '../data/shelf_repository.dart';
import 'cover_image.dart';
import 'window_appearance.dart';

/// A book is only opened when the reader explicitly chooses the reading action.
Future<bool> showBookDetailDialog(
  BuildContext context, {
  required ShelfRepository repository,
  required ShelfBook book,
  String? shelfName,
  String? seriesName,
  BookPose? pose,
}) async {
  final dark = Theme.of(context).brightness == Brightness.dark;
  return await showDialog<bool>(
        context: context,
        barrierLabel: '放回书架',
        barrierColor: WindowAppearance.of(context)
            .background(Colors.black.withValues(alpha: dark ? .44 : .22)),
        builder: (_) => BackdropFilter(
          filter: ui.ImageFilter.blur(sigmaX: 5, sigmaY: 5),
          child: _BookDetailDialog(
            repository: repository,
            book: book,
            shelfName: shelfName,
            seriesName: seriesName,
            pose: pose,
          ),
        ),
      ) ??
      false;
}

class _BookDetailDialog extends StatefulWidget {
  const _BookDetailDialog({
    required this.repository,
    required this.book,
    this.shelfName,
    this.seriesName,
    this.pose,
  });

  final ShelfRepository repository;
  final ShelfBook book;
  final String? shelfName, seriesName;
  final BookPose? pose;

  @override
  State<_BookDetailDialog> createState() => _BookDetailDialogState();
}

class _BookDetailDialogState extends State<_BookDetailDialog> {
  late final Future<_ReadingLocation> _location;
  ui.Image? _cover;

  @override
  void initState() {
    super.initState();
    _location = _loadLocation();
    _loadCover();
  }

  Future<void> _loadCover() async {
    final name = widget.book.cover;
    if (name.isEmpty ||
        name == '.' ||
        name == '..' ||
        name.length > 255 ||
        name.contains('/') ||
        name.contains('\\') ||
        p.basename(name) != name) {
      return;
    }
    ui.Image? decoded;
    try {
      // Bound both encoded input and decoded pixels, including restored covers.
      final file = File(p.join(widget.repository.root.path, 'covers', name));
      const maxBytes = 12 * 1024 * 1024;
      if (await file.length() > maxBytes || !mounted) return;
      final bytes = BytesBuilder(copy: false);
      await for (final chunk in file.openRead()) {
        if (!mounted || bytes.length + chunk.length > maxBytes) return;
        bytes.add(chunk);
      }
      if (!mounted) return;
      decoded = await decodeCoverPreview(bytes.takeBytes());
      if (!mounted) return;
      final image = decoded;
      setState(() => _cover = image);
      decoded = null; // The State now owns the image.
    } catch (_) {
      // Missing or damaged artwork leaves the typographic cover available.
    } finally {
      decoded?.dispose();
    }
  }

  Future<_ReadingLocation> _loadLocation() async {
    final entry = widget.book.book;
    final repository = widget.repository;
    if (entry.kind == 'pdf') {
      final page = await repository.pdfPosition(entry.id);
      final index = await repository.store.pdfIndexState(entry.id);
      final count = index?.pages ?? 0;
      return _ReadingLocation(
        hasStarted: widget.book.lastRead > 0 || page > 0,
        fraction: count > 0 ? _fraction(page, count) : null,
        description: count > 0
            ? '第 ${page.clamp(0, count - 1) + 1} / $count 页'
            : '第 ${page + 1} 页',
      );
    }
    final state = await repository.store.readingState(entry.id);
    if (entry.kind == 'comic') {
      final count = entry.units;
      return _ReadingLocation(
        hasStarted: widget.book.lastRead > 0 || state.offset > 0,
        fraction: count > 0 ? _fraction(state.offset, count) : null,
        description: count > 0
            ? '第 ${state.offset.clamp(0, count - 1) + 1} / $count 页'
            : null,
      );
    }
    String? chapter;
    if (state.chapterOrdinal != null) {
      final savedChapter = await repository.store.chapterByOrdinal(
        entry.id,
        state.chapterOrdinal!,
      );
      if (savedChapter?.title.trim().isNotEmpty == true) {
        chapter = savedChapter!.title;
      }
    }
    return _ReadingLocation(
      hasStarted: widget.book.lastRead > 0 || state.offset > 0,
      fraction: entry.units > 0 ? _fraction(state.offset, entry.units) : null,
      description: chapter,
    );
  }

  static double _fraction(int position, int units) =>
      units <= 1 ? 0 : (position / (units - 1)).clamp(0.0, 1.0);

  @override
  void dispose() {
    _cover?.dispose();
    super.dispose();
  }

  String get _type => switch (widget.book.contentType) {
    'comic' => '漫画',
    'report' => '报告',
    _ => '小说',
  };

  String get _format {
    final extension = p.extension(widget.book.book.path).replaceFirst('.', '');
    if (extension.isNotEmpty && extension.length <= 10) {
      return extension.toUpperCase();
    }
    return switch (widget.book.book.kind) {
      'pdf' => 'PDF',
      'comic' => '漫画',
      _ => '文本',
    };
  }

  List<String> get _placement => [
    if (widget.pose != null)
      switch (widget.pose!) {
        BookPose.upright => '竖放',
        BookPose.flat => '平放',
        BookPose.leanLeft => '向左倾斜',
        BookPose.leanRight => '向右倾斜',
      },
    if (widget.shelfName?.trim().isNotEmpty == true) widget.shelfName!,
    if (widget.seriesName?.trim().isNotEmpty == true) widget.seriesName!,
    if (widget.shelfName?.trim().isNotEmpty != true &&
        widget.book.group.trim().isNotEmpty)
      widget.book.group,
  ];

  @override
  Widget build(BuildContext context) {
    final dark = Theme.of(context).brightness == Brightness.dark;
    final appearance = WindowAppearance.of(context);
    final paper = appearance.background(
      dark ? const Color(0xff292b25) : const Color(0xfffaf7ee),
    );
    final ink = appearance.foreground(
      dark ? const Color(0xffeee9dc) : const Color(0xff36392e),
    );
    final muted = appearance.foreground(
      dark ? const Color(0xffb8b9a9) : const Color(0xff777b68),
    );
    final line = appearance.background(
      dark ? const Color(0xff484c3e) : const Color(0xffe2dfd0),
    );
    final accent = appearance.background(
      dark ? const Color(0xffb2c69d) : const Color(0xff526744),
    );
    final compact = MediaQuery.sizeOf(context).width < 560;
    return Dialog(
      insetPadding: EdgeInsets.symmetric(
        horizontal: compact ? 16 : 28,
        vertical: 24,
      ),
      backgroundColor: paper,
      surfaceTintColor: Colors.transparent,
      elevation: 24,
      shadowColor: appearance.background(Colors.black.withValues(alpha: .3)),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(16),
        side: BorderSide(color: line),
      ),
      clipBehavior: Clip.antiAlias,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 700),
        child: Stack(
          children: [
            Padding(
              padding: EdgeInsets.fromLTRB(
                compact ? 24 : 38,
                50,
                compact ? 24 : 38,
                compact ? 24 : 28,
              ),
              child: SingleChildScrollView(
                child: LayoutBuilder(
                  builder: (context, constraints) {
                    final narrow = constraints.maxWidth < 490;
                    final cover = _frontCover(narrow ? 144 : 180);
                    final details = _details(ink, muted, line, accent);
                    return Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        if (narrow) ...[
                          Center(child: cover),
                          const SizedBox(height: 30),
                          details,
                        ] else
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.center,
                            children: [
                              cover,
                              const SizedBox(width: 36),
                              Expanded(child: details),
                            ],
                          ),
                        if (_placement.isNotEmpty) ...[
                          const SizedBox(height: 28),
                          Divider(height: 1, color: line),
                          const SizedBox(height: 16),
                          Row(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Icon(
                                Icons.bookmark_border_rounded,
                                size: 16,
                                color: muted,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  _placement.join(' · '),
                                  style: TextStyle(
                                    fontSize: 12,
                                    color: muted,
                                    height: 1.5,
                                  ),
                                ),
                              ),
                            ],
                          ),
                        ],
                      ],
                    );
                  },
                ),
              ),
            ),
            Positioned(
              right: 6,
              top: 6,
              child: IconButton(
                tooltip: '关闭详情',
                onPressed: () => Navigator.pop(context, false),
                color: muted,
                icon: const Icon(Icons.close_rounded, size: 21),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _details(Color ink, Color muted, Color line, Color accent) {
    return DefaultTextStyle(
      style: TextStyle(color: ink, fontSize: 14, height: 1.5),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            '$_type · $_format',
            style: TextStyle(color: muted, fontSize: 11, letterSpacing: 1.2),
          ),
          const SizedBox(height: 10),
          Semantics(
            header: true,
            child: Text(
              widget.book.book.title,
              style: TextStyle(
                color: ink,
                fontFamily: 'serif',
                fontFamilyFallback: const [
                  'Songti SC',
                  'SimSun',
                  'Noto Serif CJK SC',
                ],
                fontSize: 28,
                height: 1.4,
                letterSpacing: 1.5,
              ),
            ),
          ),
          if (widget.book.author.trim().isNotEmpty) ...[
            const SizedBox(height: 10),
            Text(
              widget.book.author,
              style: TextStyle(color: muted, fontSize: 13),
            ),
          ],
          if (widget.book.tags.isNotEmpty) ...[
            const SizedBox(height: 18),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                for (final tag in widget.book.tags.take(12))
                  Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 9,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      border: Border.all(color: line),
                      borderRadius: BorderRadius.circular(5),
                    ),
                    child: Text(
                      tag,
                      style: TextStyle(color: muted, fontSize: 11),
                    ),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 24),
          FutureBuilder<_ReadingLocation>(
            future: _location,
            builder: (context, snapshot) {
              final location = snapshot.data;
              final started = location?.hasStarted ?? widget.book.lastRead > 0;
              final fraction = location?.fraction;
              final status = snapshot.hasError
                  ? '阅读位置暂不可用'
                  : location == null
                  ? '正在读取阅读位置…'
                  : started
                  ? '阅读位置'
                  : '尚未开始';
              return Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          status,
                          style: TextStyle(fontSize: 11, color: muted),
                        ),
                      ),
                      if (fraction != null)
                        Text(
                          '${(fraction * 100).toStringAsFixed(1)}%',
                          style: TextStyle(fontSize: 11, color: muted),
                        ),
                    ],
                  ),
                  if (fraction != null) ...[
                    const SizedBox(height: 8),
                    LinearProgressIndicator(
                      value: fraction,
                      minHeight: 3,
                      borderRadius: BorderRadius.circular(3),
                      color: accent,
                      backgroundColor: line,
                      semanticsLabel: '阅读位置',
                      semanticsValue: '${(fraction * 100).toStringAsFixed(1)}%',
                    ),
                  ],
                  if (started && location?.description != null) ...[
                    const SizedBox(height: 8),
                    Text(
                      location!.description!,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: TextStyle(fontSize: 11, color: muted),
                    ),
                  ],
                  const SizedBox(height: 24),
                  Wrap(
                    spacing: 10,
                    runSpacing: 10,
                    children: [
                      FilledButton.icon(
                        onPressed:
                            widget.book.trashed ||
                                widget.book.book.state != 'ready'
                            ? null
                            : () => Navigator.pop(context, true),
                        style: FilledButton.styleFrom(
                          backgroundColor: WindowAppearance.of(context)
                              .background(const Color(0xff536847)),
                          foregroundColor: WindowAppearance.of(context)
                              .foreground(const Color(0xfffffbed)),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 14,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(7),
                          ),
                        ),
                        icon: const Icon(Icons.menu_book_outlined, size: 17),
                        label: Text(started ? '继续阅读' : '开始阅读'),
                      ),
                      OutlinedButton(
                        onPressed: () => Navigator.pop(context, false),
                        style: OutlinedButton.styleFrom(
                          foregroundColor: ink,
                          side: BorderSide(color: line),
                          padding: const EdgeInsets.symmetric(
                            horizontal: 17,
                            vertical: 14,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(7),
                          ),
                        ),
                        child: const Text('放回书架'),
                      ),
                    ],
                  ),
                ],
              );
            },
          ),
        ],
      ),
    );
  }

  Widget _frontCover(double width) {
    const covers = [
      Color(0xff526149),
      Color(0xff6b4e3d),
      Color(0xff4e6471),
      Color(0xff784d47),
      Color(0xff756744),
    ];
    final base = covers[widget.book.book.id.abs() % covers.length];
    final height = width * 1.43;
    return ExcludeSemantics(
      child: SizedBox(
        width: width + 10,
        height: height + 10,
        child: Transform(
          alignment: Alignment.center,
          transform: Matrix4.identity()
            ..setEntry(3, 2, .0013)
            ..rotateY(-.16)
            ..rotateZ(-.04),
          child: Stack(
            children: [
              Positioned(
                top: 5,
                left: 8,
                width: width,
                height: height - 2,
                child: Container(
                  decoration: BoxDecoration(
                    color: const Color(0xffe7e0cc),
                    borderRadius: BorderRadius.circular(5),
                    border: Border.all(color: const Color(0xffc8baa0)),
                    boxShadow: [
                      BoxShadow(
                        color: Colors.black.withValues(alpha: .23),
                        offset: const Offset(9, 12),
                        blurRadius: 24,
                      ),
                    ],
                  ),
                ),
              ),
              Container(
                width: width,
                height: height,
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: base,
                  borderRadius: const BorderRadius.horizontal(
                    right: Radius.circular(7),
                    left: Radius.circular(2),
                  ),
                ),
                child: Stack(
                  fit: StackFit.expand,
                  children: [
                    if (_cover != null)
                      RawImage(
                        image: _cover,
                        fit: BoxFit.cover,
                        filterQuality: FilterQuality.medium,
                      )
                    else
                      Padding(
                        padding: EdgeInsets.fromLTRB(
                          width * .17,
                          width * .16,
                          width * .13,
                          width * .13,
                        ),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Container(
                              width: 28,
                              height: 1,
                              color: const Color(0xffdacfae),
                            ),
                            const SizedBox(height: 18),
                            Expanded(
                              child: Text(
                                widget.book.book.title,
                                maxLines: 5,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontFamily: 'serif',
                                  fontFamilyFallback: const [
                                    'Songti SC',
                                    'SimSun',
                                    'Noto Serif CJK SC',
                                  ],
                                  fontSize: width * .14,
                                  height: 1.5,
                                  letterSpacing: 3,
                                  color: WindowAppearance.of(context)
                                      .foreground(const Color(0xfff3e9ce)),
                                ),
                              ),
                            ),
                            if (widget.book.author.trim().isNotEmpty)
                              Text(
                                widget.book.author,
                                maxLines: 2,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  color: WindowAppearance.of(context)
                                      .foreground(const Color(0xffe4dbc3)),
                                  fontSize: 10,
                                  letterSpacing: 1.5,
                                ),
                              ),
                          ],
                        ),
                      ),
                    DecoratedBox(
                      decoration: BoxDecoration(
                        gradient: LinearGradient(
                          stops: const [0, .025, .06, .08, .11, .95, 1],
                          colors: [
                            Colors.white.withValues(alpha: .12),
                            Colors.white.withValues(alpha: .2),
                            Colors.black.withValues(alpha: .12),
                            Colors.white.withValues(alpha: .05),
                            Colors.transparent,
                            Colors.transparent,
                            Colors.black.withValues(alpha: .12),
                          ],
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _ReadingLocation {
  const _ReadingLocation({
    required this.hasStarted,
    this.fraction,
    this.description,
  });
  final bool hasStarted;
  final double? fraction;
  final String? description;
}
