import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../ai/models.dart';
import '../ai/repository.dart';
import 'companion_templates.dart';
import 'task_routes_page.dart';
import '../ai/task_routes.dart';
import 'task_prompts_page.dart';

class CompanionSettingsPage extends StatefulWidget {
  const CompanionSettingsPage({
    super.key,
    required this.repository,
    required this.bookId,
  });
  final AiRepository repository;
  final int bookId;
  @override
  State<CompanionSettingsPage> createState() => _CompanionSettingsPageState();
}

class _CompanionSettingsPageState extends State<CompanionSettingsPage> {
  List<ApiProfile> _pool = [];
  CompanionSettings? _settings;
  final _prompt = TextEditingController();
  final _customTone = TextEditingController();
  static const _presetTones = ['客观讲解', '轻松朋友'];
  static const _customToneLimit = 500;
  bool _customToneSelected = false;
  String? _toneError;
  String? _error;
  bool _saving = false;
  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    try {
      final pool = await widget.repository.profiles();
      final settings = await widget.repository.settings(widget.bookId);
      if (mounted) {
        setState(() {
          _pool = pool;
          _settings = settings;
          _prompt.text = settings.prompt;
          _loadTone(settings.tone);
        });
      }
    } catch (_) {
      if (mounted) setState(() => _error = '本书设置读取失败');
    }
  }

  @override
  void dispose() {
    _prompt.dispose();
    _customTone.dispose();
    super.dispose();
  }

  void _update({
    String? profileId,
    String? fallbackProfileId,
    bool clearFallback = false,
    bool? strict,
    List<String>? intents,
    String? length,
    String? tone,
    bool? customToneSelected,
    String? extension,
    bool? historicalRead,
    bool? recall,
    String? ideaMode,
  }) {
    final s = _settings!;
    setState(() {
      if (customToneSelected != null) {
        _customToneSelected = customToneSelected;
        _toneError = null;
      }
      _settings = CompanionSettings(
        profileId: profileId ?? s.profileId,
        fallbackProfileId: clearFallback
            ? null
            : fallbackProfileId ?? s.fallbackProfileId,
        taskRoutes: s.taskRoutes,
        quota: s.quota,
        strict: strict ?? s.strict,
        intents: intents ?? s.intents,
        prompt: s.prompt,
        length: length ?? s.length,
        tone: tone ?? s.tone,
        extension: extension ?? s.extension,
        historicalRead: historicalRead ?? s.historicalRead,
        recall: recall ?? s.recall,
        ideaMode: ideaMode ?? s.ideaMode,
        taskPrompts: s.taskPrompts,
      );
    });
  }

  void _loadTone(String tone) {
    _customToneSelected = !_presetTones.contains(tone);
    _customTone.text = _customToneSelected ? tone : '';
    _toneError = null;
  }

  String get _tone => _customToneSelected ? _customTone.text : _settings!.tone;

  String? _validateTone() {
    if (!_customToneSelected) return null;
    if (_customTone.text.trim().isEmpty) return '请填写自定义语气';
    if (_customTone.text.length > _customToneLimit) {
      return '自定义语气最多 $_customToneLimit 个字符';
    }
    return null;
  }

  bool _acceptTone() {
    final error = _validateTone();
    setState(() => _toneError = error);
    if (error == null) return true;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
    return false;
  }

  Future<void> _save() async {
    if (!_acceptTone()) return;
    setState(() => _saving = true);
    final s = _settings!;
    try {
      await widget.repository.saveSettings(
        widget.bookId,
        CompanionSettings(
          profileId: s.profileId,
          fallbackProfileId: s.fallbackProfileId,
          taskRoutes: s.taskRoutes,
          quota: s.quota,
          strict: s.strict,
          intents: s.intents,
          prompt: _prompt.text,
          length: s.length,
          tone: _tone,
          extension: s.extension,
          historicalRead: s.historicalRead,
          recall: s.recall,
          ideaMode: s.ideaMode,
          taskPrompts: s.taskPrompts,
        ),
      );
      if (mounted) Navigator.pop(context);
    } catch (_) {
      if (mounted) {
        setState(() {
          _saving = false;
          _error = '保存失败，请重试';
        });
      }
    }
  }

  Future<void> _template() async {
    if (!_acceptTone()) return;
    final s = _settings!;
    final current = CompanionSettings(
      profileId: s.profileId,
      fallbackProfileId: s.fallbackProfileId,
      taskRoutes: s.taskRoutes,
      quota: s.quota,
      strict: s.strict,
      intents: s.intents,
      prompt: _prompt.text,
      length: s.length,
      tone: _tone,
      extension: s.extension,
      historicalRead: s.historicalRead,
      recall: s.recall,
      ideaMode: s.ideaMode,
      taskPrompts: s.taskPrompts,
    );
    final result = await Navigator.push<CompanionSettings>(
      context,
      MaterialPageRoute(
        builder: (_) => CompanionTemplatesPage(
          repository: widget.repository,
          bookId: widget.bookId,
          value: current,
        ),
      ),
    );
    if (mounted && result != null) {
      setState(() {
        _settings = result;
        _prompt.text = result.prompt;
        _loadTone(result.tone);
      });
    }
  }

  Widget _choice(
    String label,
    List<String> choices,
    String selected,
    ValueChanged<String> changed,
  ) => Padding(
    padding: const EdgeInsets.symmetric(vertical: 8),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label),
        Wrap(
          spacing: 8,
          children: choices
              .map(
                (v) => ChoiceChip(
                  label: Text(v),
                  labelStyle: const TextStyle(fontWeight: FontWeight.w400),
                  selected: v == selected,
                  onSelected: (_) => changed(v),
                ),
              )
              .toList(),
        ),
      ],
    ),
  );
  Future<void> _taskRoutes() async {
    final current = _settings!;
    final result = await Navigator.push<Map<AiTask, AiTaskRoute>>(
      context,
      MaterialPageRoute(
        builder: (_) => TaskRoutesPage(
          profiles: _pool,
          mainProfileId: current.profileId,
          routes: current.taskRoutes,
        ),
      ),
    );
    if (mounted && result != null) {
      setState(() => _settings = _settings!.copyWith(taskRoutes: result));
    }
  }

  Future<void> _taskPrompts() async {
    final result = await Navigator.push<Map<AiTask, String>>(
      context,
      MaterialPageRoute(
        builder: (_) => TaskPromptsPage(
          value: _settings!.taskPrompts,
          commonPrompt: _prompt.text,
        ),
      ),
    );
    if (mounted && result != null) {
      setState(() => _settings = _settings!.copyWith(taskPrompts: result));
    }
  }

  @override
  Widget build(BuildContext context) {
    final s = _settings;
    return Scaffold(
      appBar: AppBar(title: const Text('本书伴读设置')),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: s == null
              ? Text(_error ?? '正在读取…')
              : ListView(
                  padding: const EdgeInsets.all(20),
                  children: [
                    if (_error != null) Text(_error!),
                    DropdownButtonFormField<String>(
                      initialValue: _pool.any((p) => p.id == s.profileId)
                          ? s.profileId
                          : null,
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: '本书 API'),
                      items: _pool
                          .map(
                            (p) => DropdownMenuItem(
                              value: p.id,
                              child: Text(
                                '${p.name} · ${p.model}',
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                          )
                          .toList(),
                      onChanged: (v) => _update(profileId: v),
                    ),
                    if (_pool.isEmpty) const Text('请先从顶部 API 池添加接口。'),
                    const SizedBox(height: 12),
                    DropdownButtonFormField<String>(
                      key: ValueKey(('fallback-api', s.fallbackProfileId)),
                      initialValue: s.fallbackProfileId == null
                          ? ''
                          : _pool.any((p) => p.id == s.fallbackProfileId)
                          ? s.fallbackProfileId
                          : null,
                      isExpanded: true,
                      decoration: const InputDecoration(
                        labelText: '备用 API（默认关闭）',
                      ),
                      items: [
                        const DropdownMenuItem(
                          value: '',
                          child: Text('关闭，仅按原接口重试'),
                        ),
                        for (final profile in _pool)
                          DropdownMenuItem(
                            value: profile.id,
                            child: Text(
                              '${profile.name} · ${profile.model}',
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                      ],
                      onChanged: _saving
                          ? null
                          : (value) => _update(
                              fallbackProfileId: value,
                              clearFallback: value == '',
                            ),
                    ),
                    if (s.fallbackProfileId != null &&
                        !_pool.any((p) => p.id == s.fallbackProfileId))
                      const Text('原备用接口已移除，请重选或关闭。'),
                    const Text(
                      '开启后，只在原接口重试后仍发生临时错误、且尚未输出文字时切换一次。备用使用其配置的模型，并遵守本次任务输出上限；当前任务已使用该接口时仅重试。',
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('task-routes'),
                      onPressed: _saving ? null : _taskRoutes,
                      icon: const Icon(Icons.tune),
                      label: const Text('按任务选择接口和模型'),
                    ),
                    OutlinedButton.icon(
                      key: const ValueKey('task-prompts'),
                      onPressed: _saving ? null : _taskPrompts,
                      icon: const Icon(Icons.edit_note),
                      label: const Text('任务补充提示词'),
                    ),
                    const SizedBox(height: 16),
                    SwitchListTile(
                      key: const ValueKey('strict-spoilers'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('严格防剧透'),
                      subtitle: const Text(
                        '开启时只发送允许范围内的原文与分支，不补齐屏幕外句子。关闭后可有界补齐屏幕末尾一句；依据不足仍会说明。',
                      ),
                      value: s.strict,
                      onChanged: (v) => _update(strict: v),
                    ),
                    if (s.strict)
                      SwitchListTile(
                        key: const ValueKey('historical-read'),
                        contentPadding: EdgeInsets.zero,
                        title: const Text('允许使用历史实际已读范围'),
                        subtitle: const Text(
                          '默认关闭：当前可见内容 + 当前位置之前实际读过的内容。开启后也允许已读的后方内容；跳章不补齐间隔。',
                        ),
                        value: s.historicalRead,
                        onChanged: (v) => _update(historicalRead: v),
                      ),
                    const SizedBox(height: 12),
                    SwitchListTile(
                      key: const ValueKey('recall-read-text'),
                      contentPadding: EdgeInsets.zero,
                      title: const Text('附带相关已读前文'),
                      subtitle: const Text(
                        '本地检索后最多附带 4 段原文，可能增加本次 token 用量。仅使用允许范围；未找到时会说明依据不足。',
                      ),
                      value: s.recall,
                      onChanged: (v) => _update(recall: v),
                    ),
                    const Text('伴读倾向 · 可多选'),
                    Wrap(
                      spacing: 8,
                      children: companionIntents
                          .map(
                            (v) => FilterChip(
                              label: Text(v),
                              labelStyle: const TextStyle(
                                fontWeight: FontWeight.w400,
                              ),
                              selected: s.intents.contains(v),
                              onSelected: (checked) {
                                final values = [...s.intents];
                                checked ? values.add(v) : values.remove(v);
                                if (values.isNotEmpty) _update(intents: values);
                              },
                            ),
                          )
                          .toList(),
                    ),
                    _choice(
                      '解释长度',
                      ['简短', '适中', '深入'],
                      s.length,
                      (v) => _update(length: v),
                    ),
                    _choice(
                      '语气',
                      [..._presetTones, '自定义'],
                      _customToneSelected ? '自定义' : s.tone,
                      (v) => _update(
                        tone: v == '自定义' ? null : v,
                        customToneSelected: v == '自定义',
                      ),
                    ),
                    if (_customToneSelected)
                      TextField(
                        key: const ValueKey('custom-companion-tone'),
                        controller: _customTone,
                        enabled: !_saving,
                        minLines: 2,
                        maxLines: 4,
                        maxLength: _customToneLimit,
                        maxLengthEnforcement: MaxLengthEnforcement.none,
                        decoration: InputDecoration(
                          labelText: '自定义语气',
                          hintText: '例如：温和简洁，像一起读书的朋友，少用感叹句。',
                          helperText: '只影响表达方式；与本书偏好分开保存，不能放宽防剧透范围。',
                          helperMaxLines: 2,
                          errorText: _toneError,
                          border: const OutlineInputBorder(),
                        ),
                        onChanged: (_) {
                          if (_toneError != null) {
                            setState(() => _toneError = _validateTone());
                          }
                        },
                      ),
                    _choice(
                      '延伸程度',
                      ['只回答当前问题', '适当补充', '深入讨论'],
                      s.extension,
                      (v) => _update(extension: v),
                    ),
                    const SizedBox(height: 16),
                    TextField(
                      // Shared preferences remain separate from task intent.
                      key: const ValueKey('common-companion-prompt'),
                      controller: _prompt,
                      maxLines: 4,
                      maxLength: 4000,
                      decoration: const InputDecoration(
                        labelText: '本书偏好 / 自定义提示词',
                        hintText: '例如：重点解释动物种族、生态与习性。',
                        border: OutlineInputBorder(),
                      ),
                    ),
                    const SizedBox(height: 16),
                    DropdownButtonFormField<String>(
                      key: const ValueKey('idea-discussion-mode'),
                      initialValue: s.ideaMode,
                      isExpanded: true,
                      decoration: const InputDecoration(labelText: '灵感讨论倾向'),
                      items: CompanionSettings.ideaModes
                          .map(
                            (v) => DropdownMenuItem(value: v, child: Text(v)),
                          )
                          .toList(),
                      onChanged: (v) => _update(ideaMode: v),
                    ),
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 8),
                      child: Text('默认讨论完善，语气跟随本书设置；仅改变下次讨论，不自动请求或改写旧点子。'),
                    ),
                    FilledButton(
                      onPressed: _saving ? null : _save,
                      child: const Text('保存本书设置'),
                    ),
                    TextButton.icon(
                      onPressed: _saving ? null : _template,
                      icon: const Icon(Icons.copy_all_outlined),
                      label: const Text('模板 / 复制到其他书'),
                    ),
                  ],
                ),
        ),
      ),
    );
  }
}
