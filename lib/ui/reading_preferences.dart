import 'dart:typed_data';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../data/reading_options.dart';
import '../data/reader_store.dart';
import '../core/local_font.dart';
import 'local_font_loader.dart';
import 'stable_slider.dart';
import 'reader_stationery.dart';
import 'window_appearance.dart';

class ReadingPreferencesPage extends StatefulWidget {
  const ReadingPreferencesPage({
    super.key,
    required this.initial,
    required this.fontSize,
    this.store,
    this.fontSession,
  });
  final ReadingOptions initial;
  final double fontSize;
  final ReaderStore? store;
  final LocalFontSession? fontSession;
  @override
  State<ReadingPreferencesPage> createState() => _ReadingPreferencesPageState();
}

class _ReadingPreferencesPageState extends State<ReadingPreferencesPage> {
  static const _palettes = <String, (String, int?, int?)>{
    'original': ('原书配色', null, null),
    'white': ('柔白', 0xff252c2a, 0xfffffdf9),
    'night': ('夜间', 0xffdfe4e0, 0xff181c20),
    'sepia': ('暖纸', 0xff4e3b28, 0xfff1e5cd),
    'green': ('浅绿', 0xff24352d, 0xffdde9df),
  };
  late String _font = widget.initial.font;
  List<LocalFontEntry> _fonts = [];
  bool _fontBusy = false;
  String? _fontError;
  LocalFontSession get _fontSession =>
      widget.fontSession ?? LocalFontSession.shared;

  @override
  void initState() {
    super.initState();
    _refreshFonts();
  }

  Future<void> _refreshFonts() async {
    try {
      final fonts = await widget.store?.localFonts() ?? <LocalFontEntry>[];
      if (mounted) {
        setState(() {
          _fonts = fonts;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _fontError = '字体库读取失败：$error';
        });
      }
    }
  }

  Future<void> _chooseFont(String id) async {
    setState(() {
      _fontBusy = true;
      _fontError = null;
    });
    try {
      if (widget.store != null) await _fontSession.ensure(widget.store!, id);
      if (mounted) {
        setState(() {
          _font = id;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _fontError = '$error';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _fontBusy = false;
        });
      }
    }
  }

  Future<void> _importFont() async {
    setState(() {
      _fontBusy = true;
      _fontError = null;
    });
    try {
      final result = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['ttf', 'otf'],
        withData: false,
        withReadStream: true,
      );
      if (!mounted || result == null || result.files.isEmpty) return;
      final file = result.files.single;
      if (file.size < 1 ||
          file.size > localFontMaxBytes ||
          file.readStream == null) {
        throw const FormatException('请选择不超过 32 MiB 的 TTF／OTF 字体');
      }
      final builder = BytesBuilder(copy: false);
      await for (final chunk in file.readStream!) {
        if (!mounted) return;
        if (chunk.length > localFontMaxBytes - builder.length) {
          throw const FormatException('字体超过 32 MiB');
        }
        builder.add(chunk);
      }
      if (builder.length != file.size) throw const FormatException('字体文件未完整读取');
      final entry = await widget.store!.importLocalFont(
        file.name,
        builder.takeBytes(),
      );
      await _refreshFonts();
      if (!mounted) return;
      await _fontSession.ensure(widget.store!, entry.id);
      if (mounted) {
        setState(() {
          _font = entry.id;
        });
      }
    } catch (error) {
      if (mounted) {
        setState(() {
          _fontError = '字体未启用：$error';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _fontBusy = false;
        });
      }
    }
  }

  Future<void> _removeFont(String id) async {
    setState(() {
      _fontBusy = true;
      _fontError = null;
    });
    try {
      await widget.store!.removeLocalFont(id);
      if (mounted && _font == id) {
        setState(() {
          _font = 'sans';
        });
      }
      await _refreshFonts();
    } catch (error) {
      if (mounted) {
        setState(() {
          _fontError = '$error';
        });
      }
    } finally {
      if (mounted) {
        setState(() {
          _fontBusy = false;
        });
      }
    }
  }

  late int _indent = widget.initial.firstLineIndent;
  late int? _foreground = widget.initial.foreground,
      _background = widget.initial.background;
  late String _palette =
      _palettes.entries
          .where((e) => e.value.$2 == _foreground && e.value.$3 == _background)
          .map((e) => e.key)
          .firstOrNull ??
      'custom';
  late final _foregroundHex = TextEditingController(
    text: _hex(_foreground, 0xff343c39),
  );
  late final _backgroundHex = TextEditingController(
    text: _hex(_background, 0xfff4f3ed),
  );
  String _hex(int? value, int fallback) => ((value ?? fallback) & 0xffffff)
      .toRadixString(16)
      .padLeft(6, '0')
      .toUpperCase();
  int? _color(String value) => RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(value)
      ? int.parse(value, radix: 16) | 0xff000000
      : null;
  bool get _customValid =>
      _palette != 'custom' ||
      (_color(_foregroundHex.text) != null &&
          _color(_backgroundHex.text) != null);
  void _choosePalette(String palette) => setState(() {
    _palette = palette;
    if (palette == 'custom') {
      _foreground ??= 0xff343c39;
      _background ??= 0xfff4f3ed;
    } else {
      _foreground = _palettes[palette]!.$2;
      _background = _palettes[palette]!.$3;
    }
    _foregroundHex.text = _hex(_foreground, 0xff343c39);
    _backgroundHex.text = _hex(_background, 0xfff4f3ed);
  });
  @override
  void dispose() {
    _foregroundHex.dispose();
    _backgroundHex.dispose();
    super.dispose();
  }

  late bool _hideTitles = widget.initial.hideUnreadTitles;
  late double _height = widget.initial.lineHeight,
      _gap = widget.initial.paragraphGap,
      _margin = widget.initial.margin;
  ReadingOptions get value => ReadingOptions(
    font: _font,
    lineHeight: _height,
    paragraphGap: _gap,
    margin: _margin,
    hideUnreadTitles: _hideTitles,
    firstLineIndent: _indent,
    foreground: _foreground,
    background: _background,
  );
  TextStyle get previewStyle => TextStyle(
    fontFamily: value.family,
    fontFamilyFallback: value.fallbacks,
    fontSize: widget.fontSize,
    height: _height,
    fontWeight: FontWeight.w400,
    color: WindowAppearance.of(context)
        .foreground(Color(_foreground ?? 0xff343c39)),
  );
  Widget slider(
    String title,
    double current,
    double min,
    double max,
    int divisions,
    ValueChanged<double> changed,
  ) => Column(
    crossAxisAlignment: CrossAxisAlignment.start,
    children: [
      Text('$title：${current.toStringAsFixed(1)}'),
      StableSlider(
        child: Slider(
          key: ValueKey('reading-slider-$title'),
          value: current,
          min: min,
          max: max,
          divisions: divisions,
          onChanged: changed,
        ),
      ),
    ],
  );
  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('本书阅读排版')),
    body: Align(
      alignment: Alignment.topCenter,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView(
          padding: const EdgeInsets.fromLTRB(24, 6, 24, 32),
          children: [
            const ReadingSectionTitle('排版预览'),
            Card(
              color: WindowAppearance.of(context)
                  .background(Color(_background ?? 0xfff4f3ed)),
              child: Padding(
                padding: EdgeInsets.symmetric(
                  horizontal: _margin,
                  vertical: 16,
                ),
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '${'\u2003' * (_indent < 0 ? 0 : _indent)}清晨，银狐停在石桥旁。',
                      style: previewStyle,
                    ),
                    SizedBox(height: widget.fontSize * _gap),
                    Text(
                      '${'\u2003' * (_indent < 0 ? 0 : _indent)}林舟翻开书页，记下尚未解开的疑问。',
                      style: previewStyle,
                    ),
                  ],
                ),
              ),
            ),
            const ReadingSectionTitle('字体'),
            KeyedSubtree(
              key: ValueKey(('font-choice', _font, _fontBusy)),
              child: DropdownButtonFormField<String>(
                key: const ValueKey('reading-font'),
                // Recreate the form field after an import or rejected selection.
                // Its internal value must follow the actual loaded preview font.
                initialValue: _font,
                isExpanded: true,
                decoration: const InputDecoration(labelText: '正文字体'),
                items: [
                  const DropdownMenuItem(
                    value: 'sans',
                    child: Text('清晰黑体 / 系统无衬线'),
                  ),
                  const DropdownMenuItem(
                    value: 'serif',
                    child: Text('宋体 / 系统衬线'),
                  ),
                  const DropdownMenuItem(
                    value: 'system',
                    child: Text('引擎默认字体'),
                  ),
                  for (final entry in _fonts)
                    DropdownMenuItem(
                      value: entry.id,
                      child: Text(entry.name, overflow: TextOverflow.ellipsis),
                    ),
                  if (isLocalFont(_font) && !_fonts.any((f) => f.id == _font))
                    DropdownMenuItem(
                      value: _font,
                      child: const Text('本地字体暂不可用'),
                    ),
                ],
                onChanged: _fontBusy ? null : (v) => _chooseFont(v!),
              ),
            ),
            if (widget.store != null) ...[
              Wrap(
                spacing: 12,
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('import-local-font'),
                    onPressed: _fontBusy ? null : _importFont,
                    icon: const Icon(Icons.upload_file),
                    label: const Text('导入 TTF／OTF 字体'),
                  ),
                  if (isLocalFont(_font))
                    TextButton(
                      key: const ValueKey('remove-local-font'),
                      onPressed: _fontBusy ? null : () => _removeFont(_font),
                      child: const Text('移除此字体'),
                    ),
                ],
              ),
              const ExpansionTile(
                tilePadding: EdgeInsets.zero,
                title: Text('字体文件与备份'),
                children: [
                  Padding(
                    padding: EdgeInsets.only(bottom: 12),
                    child: Text(
                      '字体文件上限 32 MiB，字体库上限 256 MiB。每次运行最多加载 64 MiB，退出应用后释放。完整备份包含字体，移除前请先更换正在使用它的书籍字体。',
                    ),
                  ),
                ],
              ),
            ],
            if (_fontBusy) const LinearProgressIndicator(),
            if (_fontError != null)
              Text(
                _fontError!,
                key: const ValueKey('local-font-error'),
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            const SizedBox(height: 20),
            const ReadingSectionTitle('书页配色'),
            DropdownButtonFormField<String>(
              key: const ValueKey('reading-palette'),
              initialValue: _palette,
              decoration: const InputDecoration(labelText: '正文配色'),
              items: [
                for (final entry in _palettes.entries)
                  DropdownMenuItem(
                    value: entry.key,
                    child: Row(
                      children: [
                        if (entry.value.$3 != null) ...[
                          Container(
                            width: 22,
                            height: 18,
                            alignment: Alignment.center,
                            decoration: BoxDecoration(
                              color: Color(entry.value.$3!),
                              border: Border.all(
                                color: Theme.of(context).dividerColor,
                              ),
                              borderRadius: BorderRadius.circular(3),
                            ),
                            child: Text(
                              '文',
                              style: TextStyle(
                                fontSize: 11,
                                color: Color(entry.value.$2!),
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                        ],
                        Text(entry.value.$1),
                      ],
                    ),
                  ),
                const DropdownMenuItem(value: 'custom', child: Text('自定义颜色')),
              ],
              onChanged: (value) => _choosePalette(value!),
            ),
            const SizedBox(height: 8),
            if (_palette == 'custom')
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  for (final foreground in [true, false])
                    SizedBox(
                      width: 180,
                      child: TextField(
                        key: ValueKey(
                          foreground
                              ? 'reading-foreground'
                              : 'reading-background',
                        ),
                        controller: foreground
                            ? _foregroundHex
                            : _backgroundHex,
                        inputFormatters: [
                          FilteringTextInputFormatter.allow(
                            RegExp('[0-9a-fA-F]'),
                          ),
                          LengthLimitingTextInputFormatter(6),
                        ],
                        decoration: InputDecoration(
                          labelText: foreground ? '文字颜色（六位色值）' : '背景颜色（六位色值）',
                          prefixText: '#',
                          errorText:
                              _color(
                                    (foreground
                                            ? _foregroundHex
                                            : _backgroundHex)
                                        .text,
                                  ) ==
                                  null
                              ? '请输入六位颜色值'
                              : null,
                        ),
                        onChanged: (text) => setState(() {
                          final color = _color(text);
                          if (color != null) {
                            if (foreground) {
                              _foreground = color;
                            } else {
                              _background = color;
                            }
                          }
                        }),
                      ),
                    ),
                ],
              ),
            const SizedBox(height: 20),
            const ReadingSectionTitle('段落与留白'),
            DropdownButtonFormField<int>(
              key: const ValueKey('reading-indent'),
              initialValue: _indent,
              decoration: const InputDecoration(labelText: '首行缩进'),
              items: [
                const DropdownMenuItem(value: -1, child: Text('跟随原书')),
                for (var n = 0; n <= 4; n++)
                  DropdownMenuItem(
                    value: n,
                    child: Text(n == 0 ? '不缩进' : '$n 字宽'),
                  ),
              ],
              onChanged: (value) => setState(() => _indent = value!),
            ),
            const SizedBox(height: 20),
            slider(
              '行距倍数',
              _height,
              1.2,
              2.6,
              14,
              (v) => setState(() => _height = v),
            ),
            slider('段间距（倍字号）', _gap, 0, 2, 20, (v) => setState(() => _gap = v)),
            slider(
              '左右边距',
              _margin,
              8,
              64,
              14,
              (v) => setState(() => _margin = v),
            ),
            const ReadingSectionTitle('目录'),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('隐藏未读章节标题'),
              subtitle: const Text('保留章节编号，只显示当前可见或允许回顾的已读标题。'),
              value: _hideTitles,
              onChanged: (value) => setState(() => _hideTitles = value),
            ),
            const Divider(height: 24),
            Wrap(
              spacing: 12,
              children: [
                FilledButton(
                  key: const ValueKey('save-reading-options'),
                  onPressed: _customValid && !_fontBusy
                      ? () => Navigator.pop(context, value)
                      : null,
                  child: const Text('保存本书排版'),
                ),
                TextButton(
                  onPressed: () => setState(() {
                    _font = 'sans';
                    _height = 1.8;
                    _gap = .8;
                    _margin = 24;
                    _hideTitles = false;
                    _indent = -1;
                    _foreground = null;
                    _background = null;
                    _palette = 'original';
                    _foregroundHex.text = '343C39';
                    _backgroundHex.text = 'F4F3ED';
                  }),
                  child: const Text('恢复默认'),
                ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
