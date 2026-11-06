import 'package:flutter/material.dart';

import 'stable_slider.dart';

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
        delaySeconds: int.tryParse(_seconds.text.trim()) ?? 0,
      );
      value.validate();
      Navigator.pop(context, value);
    } catch (_) {
      setState(() => _error = '停留时间须为 5–300 秒，请检查输入。');
    }
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(title: const Text('本书面板与自动伴读')),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            const Text('这些设置只用于本书，随完整备份保留。'),
            SwitchListTile(
              key: const ValueKey('reading-chrome-hidden'),
              contentPadding: EdgeInsets.zero,
              title: const Text('收起阅读栏'),
              subtitle: const Text('隐藏阅读栏、进度与系统栏；保留贴边快捷入口，点击正文中央也可展开。'),
              value: _value.chromeHidden,
              onChanged: (v) => setState(() {
                _value = _value.copyWith(chromeHidden: v);
              }),
            ),
            const SizedBox(height: 20),
            const Text('AI 面板', style: TextStyle(fontWeight: FontWeight.w600)),
            SwitchListTile(
              key: const ValueKey('reading-panel-expanded'),
              contentPadding: EdgeInsets.zero,
              title: const Text('展开伴读面板'),
              subtitle: const Text('收起后保留当前回答与生成状态，可从边缘重新展开。'),
              value: _value.panelExpanded,
              onChanged: widget.supportsAi
                  ? (value) => setState(
                      () => _value = _value.copyWith(panelExpanded: value),
                    )
                  : null,
            ),
            SwitchListTile(
              key: const ValueKey('reading-toolbar-collapsed'),
              contentPadding: EdgeInsets.zero,
              title: const Text('工具条贴边收起'),
              subtitle: const Text('贴边入口仍可解释当前内容和记录灵感。'),
              value: _value.toolbarCollapsed,
              onChanged: (value) => setState(
                () => _value = _value.copyWith(
                  toolbarCollapsed: value,
                  toolbarX: _value.toolbarX < .5 ? 0 : 1,
                ),
              ),
            ),
            DropdownButtonFormField<String>(
              initialValue: _value.panelSide,
              isExpanded: true,
              decoration: const InputDecoration(labelText: '面板位置'),
              items: [
                for (final e in const {
                  'auto': '平台默认',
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
            const Text('面板按所选方向显示，可拖动分隔条调整大小。'),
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
            const Divider(height: 32),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('启用自动伴读'),
              subtitle: const Text('停留后自动请求 AI，会消耗接口额度。初次开启并保存后，本次阅读开始计时。'),
              value: _value.autoEnabled,
              onChanged: widget.supportsAi
                  ? (v) =>
                        setState(() => _value = _value.copyWith(autoEnabled: v))
                  : null,
            ),
            if (!widget.supportsAi) const Text('本书不启用自动伴读。'),
            TextField(
              controller: _seconds,
              key: const ValueKey('auto-delay'),
              keyboardType: TextInputType.number,
              decoration: const InputDecoration(labelText: '稳定停留秒数（5–300）'),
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
            const Text(
              '解释实际可见的连续文字；普通模式可补齐末尾一句，严格防剧透不补齐。滚动、拖动、设置页面和其他 AI 任务会暂停计时。切后台、返回书架或重新打开后，需要手动继续；停止生成也会暂停自动伴读。',
            ),
            const Divider(height: 32),
            const Text('悬浮工具条可通过左侧手柄拖动，位置按本书保存。屏幕变化时自动留在可用区域。'),
            TextButton(
              onPressed: () => setState(
                () => _value = _value.copyWith(toolbarX: 1, toolbarY: 1),
              ),
              child: const Text('将工具条移回右下角'),
            ),
            if (widget.supportsTextPaging) ...[
              const Divider(height: 32),
              const Text('小说翻页', style: TextStyle(fontWeight: FontWeight.w600)),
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
                  onChanged: (v) => setState(
                    () => _value = _value.copyWith(pageAnimation: v),
                  ),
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
                const Text(
                  '键盘可使用 Page Up / Page Down、左右方向键和空格。编辑输入或选文时不抢占对应操作。',
                ),
              ],
              if (Theme.of(context).platform == TargetPlatform.android)
                SwitchListTile(
                  key: const ValueKey('volume-page-turn'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('音量键翻页'),
                  subtitle: const Text('默认关闭；开启后仅在本书前台阅读时接管，设置页和编辑输入时保留音量调节。'),
                  value: _value.volumePageTurns,
                  onChanged: (v) => setState(
                    () => _value = _value.copyWith(volumePageTurns: v),
                  ),
                ),
            ],
            if (_error != null)
              Text(
                _error!,
                style: TextStyle(color: Theme.of(context).colorScheme.error),
              ),
            const SizedBox(height: 16),
            FilledButton(onPressed: _save, child: const Text('保存本书交互设置')),
          ],
        ),
      ),
    ),
  );
}
