import 'package:flutter/material.dart';

import 'stable_slider.dart';
import 'paper_page.dart';
import 'settings_tab_body.dart';

import '../data/reader_experience.dart';

class ReaderInteractionSettings extends StatefulWidget {
  const ReaderInteractionSettings({
    super.key,
    required this.initial,
    this.supportsAi = true,
    this.supportsTextPaging = true,
  });
  final ReaderExperience initial;
  final bool supportsAi;
  final bool supportsTextPaging;
  @override
  State<ReaderInteractionSettings> createState() =>
      _ReaderInteractionSettingsState();
}

class _ReaderInteractionSettingsState extends State<ReaderInteractionSettings> {
  late ReaderExperience _value = widget.initial;
  final _seconds = TextEditingController();
  String? _error;
  @override
  void initState() {
    super.initState();
    _seconds.text = '${_value.delaySeconds}';
  }

  @override
  void dispose() {
    _seconds.dispose();
    super.dispose();
  }

  void _save() {
    try {
      final value = _value.copyWith(
        delaySeconds: widget.supportsAi && _value.autoEnabled
            ? int.tryParse(_seconds.text.trim()) ?? 0
            : _value.delaySeconds,
      );
      value.validate();
      Navigator.pop(context, value);
    } catch (_) {
      setState(() => _error = '停留时间须为 5–300 秒，请检查输入。');
    }
  }

  @override
  Widget build(BuildContext context) {
    final pages = <List<Widget>>[
      [
        const PaperSectionTitle('阅读栏与工具条'),
        SwitchListTile(
          key: const ValueKey('reading-chrome-hidden'),
          contentPadding: EdgeInsets.zero,
          title: const Text('收起阅读栏'),
          subtitle: const Text('使用工具条上的展开按钮可恢复阅读栏。'),
          value: _value.chromeHidden,
          onChanged: (v) => setState(() {
            _value = _value.copyWith(chromeHidden: v);
          }),
        ),
        DropdownButtonFormField<bool>(
          key: const ValueKey('reading-toolbar-placement'),
          initialValue: _value.toolbarFloating,
          decoration: const InputDecoration(labelText: '工具条位置'),
          isExpanded: true,
          items: const [
            DropdownMenuItem(value: false, child: Text('停靠在底部')),
            DropdownMenuItem(value: true, child: Text('浮动，可拖动')),
          ],
          onChanged: (value) =>
              setState(() => _value = _value.copyWith(toolbarFloating: value)),
        ),
        SwitchListTile(
          key: const ValueKey('reading-toolbar-collapsed'),
          contentPadding: EdgeInsets.zero,
          title: const Text('收起工具条'),
          subtitle: const Text('收起后保留常用操作。'),
          value: _value.toolbarCollapsed,
          onChanged: (value) => setState(
            () => _value = _value.copyWith(
              toolbarCollapsed: value,
              toolbarX: _value.toolbarFloating && value
                  ? (_value.toolbarX < .5 ? 0 : 1)
                  : _value.toolbarX,
            ),
          ),
        ),
        if (_value.toolbarFloating)
          TextButton(
            onPressed: () => setState(
              () => _value = _value.copyWith(toolbarX: 1, toolbarY: 1),
            ),
            child: const Text('将工具条移回右下角'),
          ),
        if (widget.supportsTextPaging) ...[
          const PaperSectionTitle('翻页'),
          DropdownButtonFormField<String>(
            key: const ValueKey('reading-mode'),
            initialValue: _value.readingMode,
            isExpanded: true,
            decoration: const InputDecoration(labelText: '阅读方式'),
            items: const [
              DropdownMenuItem(value: 'scroll', child: Text('连续滚动')),
              DropdownMenuItem(value: 'paged', child: Text('固定分页')),
            ],
            onChanged: (v) =>
                setState(() => _value = _value.copyWith(readingMode: v)),
          ),
          if (_value.readingMode == 'paged') ...[
            const SizedBox(height: 16),
            DropdownButtonFormField<String>(
              key: const ValueKey('page-animation'),
              initialValue: _value.pageAnimation,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '翻页过渡'),
              items: const [
                DropdownMenuItem(value: 'none', child: Text('无动画')),
                DropdownMenuItem(value: 'slide', child: Text('平滑滑动')),
              ],
              onChanged: (v) =>
                  setState(() => _value = _value.copyWith(pageAnimation: v)),
            ),
            SwitchListTile(
              key: const ValueKey('tap-page-turn'),
              contentPadding: EdgeInsets.zero,
              title: const Text('点击两侧翻页'),
              subtitle: const Text('左侧返回，右侧前进；长按和拖动仍可选文。'),
              value: _value.tapToTurn,
              onChanged: (v) =>
                  setState(() => _value = _value.copyWith(tapToTurn: v)),
            ),
            SwitchListTile(
              key: const ValueKey('swipe-page-turn'),
              contentPadding: EdgeInsets.zero,
              title: const Text('左右轻扫翻页'),
              value: _value.swipeToTurn,
              onChanged: (v) =>
                  setState(() => _value = _value.copyWith(swipeToTurn: v)),
            ),
            const Text('键盘可使用 Page Up / Page Down、左右方向键和空格。编辑输入或选文时不抢占对应操作。'),
          ],
          if (Theme.of(context).platform == TargetPlatform.android)
            SwitchListTile(
              key: const ValueKey('volume-page-turn'),
              contentPadding: EdgeInsets.zero,
              title: const Text('音量键翻页'),
              subtitle: const Text('默认关闭；开启后仅在本书前台阅读时接管，设置页和编辑输入时保留音量调节。'),
              value: _value.volumePageTurns,
              onChanged: (v) =>
                  setState(() => _value = _value.copyWith(volumePageTurns: v)),
            ),
        ],
      ],
      if (widget.supportsAi)
        [
          const PaperSectionTitle('伴读面板'),
          SwitchListTile(
            key: const ValueKey('reading-panel-expanded'),
            contentPadding: EdgeInsets.zero,
            title: const Text('展开伴读面板'),
            subtitle: const Text('收起后保留当前回答与生成状态，可从边缘重新展开。'),
            value: _value.panelExpanded,
            onChanged: (value) =>
                setState(() => _value = _value.copyWith(panelExpanded: value)),
          ),
          DropdownButtonFormField<String>(
            initialValue: _value.panelSide,
            isExpanded: true,
            decoration: const InputDecoration(labelText: '面板位置'),
            items: [
              for (final e in const {
                'auto': '随窗口调整',
                'left': '左侧',
                'right': '右侧',
                'top': '上方',
                'bottom': '下方',
              }.entries)
                DropdownMenuItem(value: e.key, child: Text(e.value)),
            ],
            onChanged: (v) =>
                setState(() => _value = _value.copyWith(panelSide: v)),
          ),
          const Text('也可以在阅读时拖动分隔线调整大小。'),
          const SizedBox(height: 16),
          Text('面板占比：${(_value.panelFraction * 100).round()}%'),
          StableSlider(
            child: Slider(
              value: _value.panelFraction,
              min: .2,
              max: .55,
              divisions: 35,
              onChanged: (v) =>
                  setState(() => _value = _value.copyWith(panelFraction: v)),
            ),
          ),
          const PaperSectionTitle('自动解释'),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('启用自动伴读'),
            subtitle: const Text('保存后开始计时。停留足够长时会请求解释，消耗接口额度。'),
            value: _value.autoEnabled,
            onChanged: (value) => setState(() {
              _value = _value.copyWith(autoEnabled: value);
              _error = null;
            }),
          ),
          if (_value.autoEnabled) ...[
            TextField(
              controller: _seconds,
              key: const ValueKey('auto-delay'),
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: '停留时间（5–300 秒）'),
            ),
            const SizedBox(height: 16),
            DropdownButtonFormField<int>(
              initialValue: _value.newContent,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '滚动后的新内容要求'),
              items: const [
                DropdownMenuItem(value: 100, child: Text('全屏新内容（默认）')),
                DropdownMenuItem(value: 50, child: Text('至少半屏新内容')),
                DropdownMenuItem(value: 1, child: Text('有少量新内容（至少 1%）')),
              ],
              onChanged: (v) =>
                  setState(() => _value = _value.copyWith(newContent: v)),
            ),
            const SizedBox(height: 12),
            const Text('滚动、拖动、打开设置或执行其他 AI 任务时会暂停计时。切到后台、返回书架或停止生成后，需要手动继续。'),
          ],
        ],
    ];
    return DefaultTabController(
      length: pages.length,
      child: PaperPage(
        appBar: AppBar(
          title: Text(
            widget.supportsTextPaging
                ? '翻页与工具栏'
                : widget.supportsAi
                ? '工具栏与伴读面板'
                : '阅读栏与工具栏',
          ),
          bottom: !widget.supportsAi
              ? null
              : const TabBar(
                  isScrollable: true,
                  tabAlignment: TabAlignment.center,
                  tabs: [
                    Tab(text: '阅读操作'),
                    Tab(text: '伴读面板'),
                  ],
                ),
        ),
        body: SettingsTabBody(
          pages: pages,
          error: _error,
          actions: [
            FilledButton(onPressed: _save, child: const Text('保存本书交互设置')),
          ],
        ),
      ),
    );
  }
}
