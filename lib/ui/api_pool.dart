import 'package:flutter/material.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;

import '../ai/chat_client.dart';
import '../ai/dispatch_profile.dart';
import '../ai/profile_commit.dart';
import '../ai/key_vault.dart';
import '../ai/models.dart';
import '../ai/repository.dart';
import '../ai/task_routes.dart';
import '../ai/usage_tracked_request.dart';
import '../ai/work_coordinator.dart';
import '../ai/model_list.dart';
import '../ai/pricing.dart';
import 'model_picker_page.dart';
import 'paper_page.dart';

class ApiPoolPage extends StatefulWidget {
  const ApiPoolPage({
    super.key,
    required this.repository,
    required this.vault,
    this.requestFactory,
    this.coordinator,
    this.modelsRequestFactory,
  });
  final AiRepository repository;
  final KeyVault vault;
  final ChatRequest Function()? requestFactory;
  final AiWorkCoordinator? coordinator;
  final ModelListRequest Function()? modelsRequestFactory;
  @override
  State<ApiPoolPage> createState() => _ApiPoolPageState();
}

class _ApiPoolPageState extends State<ApiPoolPage> {
  List<ApiProfile> _profiles = [];
  bool _loading = true;
  String? _error;
  @override
  void initState() {
    super.initState();
    _refresh();
  }

  Future<void> _refresh() async {
    try {
      final list = await widget.repository.profiles();
      if (!mounted) return;
      setState(() {
        _profiles = list;
        _loading = false;
        _error = null;
      });
    } catch (_) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = 'API 池读取失败';
      });
    }
  }

  Future<void> _edit([ApiProfile? profile]) async {
    final notice = await Navigator.push<String>(
      context,
      MaterialPageRoute(
        builder: (_) => _ProfileEditor(
          repository: widget.repository,
          vault: widget.vault,
          profile: profile,
          first: _profiles.isEmpty,
          requestFactory: widget.requestFactory,
          coordinator: widget.coordinator,
          modelsRequestFactory: widget.modelsRequestFactory,
        ),
      ),
    );
    await _refresh();
    if (notice != null && mounted) setState(() => _error = notice);
  }

  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(title: const Text('API 池')),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            const PaperSectionTitle('模型接口'),
            if (_loading) const LinearProgressIndicator(),
            if (_error != null) Text(_error!),
            if (_profiles.isEmpty && !_loading && _error == null)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 12),
                child: Text('还没有接口。添加后即可在书里使用伴读。'),
              ),
            for (final profile in _profiles) ...[
              ListTile(
                contentPadding: const EdgeInsets.symmetric(
                  horizontal: 4,
                  vertical: 4,
                ),
                title: Text(
                  '${profile.name}${profile.isDefault ? ' · 默认' : ''}',
                ),
                subtitle: Text('${profile.model}\n${profile.baseUrl}'),
                isThreeLine: true,
                onTap: () => _edit(profile),
                trailing: const Icon(Icons.edit_outlined, size: 18),
              ),
              const Divider(height: 1),
            ],
            const SizedBox(height: 16),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.icon(
                onPressed: _loading ? null : () => _edit(),
                icon: const Icon(Icons.add),
                label: const Text('新增接口'),
              ),
            ),
            const SizedBox(height: 16),
            Text(
              '密钥由本机系统加密保存。接口配置的更改从下次请求起生效。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          ],
        ),
      ),
    ),
  );
}

class _ProfileEditor extends StatefulWidget {
  const _ProfileEditor({
    required this.repository,
    required this.vault,
    this.profile,
    required this.first,
    this.requestFactory,
    this.coordinator,
    this.modelsRequestFactory,
  });
  final AiRepository repository;
  final KeyVault vault;
  final ApiProfile? profile;
  final bool first;
  final ChatRequest Function()? requestFactory;
  final AiWorkCoordinator? coordinator;
  final ModelListRequest Function()? modelsRequestFactory;
  @override
  State<_ProfileEditor> createState() => _ProfileEditorState();
}

class _ProfileEditorState extends State<_ProfileEditor>
    with WidgetsBindingObserver {
  late final TextEditingController _name,
      _url,
      _model,
      _timeout,
      _retries,
      _tokens,
      _priceInput,
      _priceOutput,
      _priceCurrency,
      _priceModel;
  final _key = TextEditingController();
  late bool _default;
  bool _busy = false;
  bool _requestUsage = false;
  bool _hasPricing = false;
  String _message = '';
  ChatRequest? _test;
  ModelListRequest? _modelsRequest;
  int _requestEpoch = 0;
  bool _foreground = true;
  late final String _id;
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    final p = widget.profile;
    _id = p?.id ?? 'api_${DateTime.now().microsecondsSinceEpoch}';
    _name = TextEditingController(text: p?.name ?? 'DeepSeek');
    _url = TextEditingController(
      text: p?.baseUrl ?? 'https://api.deepseek.com',
    );
    _model = TextEditingController(text: p?.model ?? 'deepseek-flash');
    _timeout = TextEditingController(text: '${p?.timeoutSeconds ?? 90}');
    _retries = TextEditingController(text: '${p?.retries ?? 2}');
    _tokens = TextEditingController(text: '${p?.maxTokens ?? 2048}');
    _hasPricing = p?.pricing != null;
    _priceInput = TextEditingController(
      text: p?.pricing == null
          ? ''
          : ApiPricing.formatPrice(p!.pricing!.inputMicroPerMillion),
    );
    _priceOutput = TextEditingController(
      text: p?.pricing == null
          ? ''
          : ApiPricing.formatPrice(p!.pricing!.outputMicroPerMillion),
    );
    _priceCurrency = TextEditingController(text: p?.pricing?.currency ?? 'CNY');
    _priceModel = TextEditingController(
      text: p?.pricing?.model ?? p?.model ?? 'deepseek-flash',
    );
    _default = p?.isDefault ?? widget.first;
    _requestUsage = p?.requestUsage ?? false;
  }

  @override
  void dispose() {
    _requestEpoch++;
    WidgetsBinding.instance.removeObserver(this);
    _test?.cancel();
    _modelsRequest?.cancel();
    for (final c in [
      _name,
      _url,
      _model,
      _timeout,
      _retries,
      _tokens,
      _key,
      _priceInput,
      _priceOutput,
      _priceCurrency,
      _priceModel,
    ]) {
      c.dispose();
    }
    super.dispose();
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (defaultTargetPlatform == TargetPlatform.android) {
      _foreground = state == AppLifecycleState.resumed;
      if (!_foreground) {
        _requestEpoch++;
        _test?.cancel();
        _modelsRequest?.cancel();
      }
    }
  }

  ApiProfile _profile({bool allowEmptyModel = false}) {
    final profile = ApiProfile(
      id: _id,
      credentialRef: widget.profile?.credentialRef,
      name: _name.text.trim(),
      baseUrl: _url.text.trim(),
      model: allowEmptyModel && _model.text.trim().isEmpty
          ? 'model-list'
          : _model.text.trim(),
      isDefault: _default,
      timeoutSeconds: int.tryParse(_timeout.text) ?? 0,
      retries: int.tryParse(_retries.text) ?? -1,
      maxTokens: int.tryParse(_tokens.text) ?? 0,
      requestUsage: _requestUsage,
      pricing: allowEmptyModel || !_hasPricing
          ? null
          : ApiPricing(
              model: _priceModel.text.trim(),
              currency: _priceCurrency.text.trim().toUpperCase(),
              inputMicroPerMillion: ApiPricing.parsePrice(_priceInput.text),
              outputMicroPerMillion: ApiPricing.parsePrice(_priceOutput.text),
            ),
    );
    profile.validate();
    return profile;
  }

  Future<void> _requireSavedCredential(CapturedCredential? credential) async {
    if (credential == null) return;
    final revision = widget.repository.dispatchRevision(-1);
    if (widget.profile != null) {
      await requireCurrentPoolProfile(widget.repository, widget.profile!);
    }
    await credential.requireCurrent();
    if (revision != widget.repository.dispatchRevision(-1)) {
      throw StateError('接口已变化，请重新打开后重试；未发送旧配置请求');
    }
  }

  Future<void> _loadModels() async {
    if (_busy) return;
    final epoch = _requestEpoch;
    setState(() {
      _busy = true;
      _message = '正在获取提供方的模型列表…';
    });
    try {
      final profile = _profile(allowEmptyModel: true);
      final typedKey = _key.text.trim();
      final credential = typedKey.isEmpty
          ? await captureCredential(widget.vault, profile.credentialStorageId)
          : null;
      final key = typedKey.isNotEmpty ? typedKey : credential!.key;
      if (!mounted || !_foreground || epoch != _requestEpoch) {
        throw StateError('模型获取已暂停，请手动重试');
      }
      if (key == null || key.isEmpty) throw StateError('请先填写 API 密钥');
      await _requireSavedCredential(credential);
      if (!mounted || !_foreground || epoch != _requestEpoch) {
        throw StateError('模型获取已暂停，请手动重试');
      }
      final request = _modelsRequest =
          widget.modelsRequestFactory?.call() ?? ModelListRequest();
      request.beforeDispatch = () async {
        await _requireSavedCredential(credential);
        if (!mounted || !_foreground || epoch != _requestEpoch) {
          throw StateError('模型获取已暂停，请手动重试');
        }
      };
      final models = await request.fetch(profile, key);
      if (!mounted || request.cancelled) return;
      final selected = await Navigator.push<String>(
        context,
        MaterialPageRoute(builder: (_) => ModelPickerPage(models: models)),
      );
      if (mounted) {
        setState(() {
          if (selected != null) _model.text = selected;
          _message = selected == null ? '模型选择已取消，仍可手填。' : '已选择模型，请保存接口。';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _message =
              e is ModelListFailure || e is FormatException || e is StateError
              ? '$e'
              : '模型列表获取失败，可继续手填模型',
        );
      }
    } finally {
      _modelsRequest?.cancel();
      _modelsRequest = null;
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _save() async {
    setState(() => _busy = true);
    try {
      final p = _profile();
      await commitApiProfile(
        widget.repository,
        widget.vault,
        p,
        expected: widget.profile,
        newKey: _key.text,
        permitted: () => mounted,
      );
      if (mounted) Navigator.pop(context);
    } catch (e) {
      if (mounted) {
        setState(
          () => _message = e is FormatException || e is StateError
              ? e.toString()
              : '保存失败，请检查系统安全存储',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _probe() async {
    final epoch = _requestEpoch;
    setState(() {
      _busy = true;
      _message = '正在测试流式输出…';
    });
    try {
      final p = _profile();
      final typedKey = _key.text.trim();
      final credential = typedKey.isEmpty
          ? await captureCredential(widget.vault, p.credentialStorageId)
          : null;
      final key = typedKey.isNotEmpty ? typedKey : credential!.key;
      if (!mounted || !_foreground || epoch != _requestEpoch) {
        throw StateError('测试已暂停，请手动重试');
      }
      if (key == null || key.isEmpty) throw StateError('请先填写密钥');
      _test = UsageTrackedRequest(
        widget.requestFactory?.call() ?? ChatRequest(),
        store: widget.repository.store,
        bookId: null,
        task: AiTask.apiProbe,
        coordinator: widget.coordinator,
      );
      _test!.beforeDispatch = () async {
        if (!mounted || !_foreground || epoch != _requestEpoch) {
          throw StateError('测试已暂停，请手动重试');
        }
        await _requireSavedCredential(credential);
        if (!mounted || !_foreground || epoch != _requestEpoch) {
          throw StateError('测试已暂停，请手动重试');
        }
      };
      var response = '';
      final small = ApiProfile(
        id: p.id,
        credentialRef: p.credentialRef,
        name: p.name,
        baseUrl: p.baseUrl,
        model: p.model,
        timeoutSeconds: p.timeoutSeconds,
        retries: 0,
        maxTokens: 64,
        requestUsage: p.requestUsage,
        pricing: p.pricing,
      );
      await for (final event in _test!.stream(small, key, [
        {'role': 'user', 'content': '请只回复：伴读连接成功。'},
      ])) {
        response += event.text;
        if (mounted && event.text.isNotEmpty) {
          setState(() => _message = response);
        }
      }
      if (mounted) {
        setState(
          () => _message = _test!.cancelled ? '测试已停止' : '流式连接成功：$response',
        );
      }
    } catch (e) {
      if (mounted) {
        setState(
          () => _message =
              e is ChatFailure || e is FormatException || e is StateError
              ? e.toString()
              : '测试失败',
        );
      }
    } finally {
      if (mounted) setState(() => _busy = false);
    }
  }

  Future<void> _delete() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除接口？'),
        content: const Text('引用此接口的任务会暂停，需要重新选择；备用引用也将停止切换。旧解释会保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(context, false),
            child: const Text('取消'),
          ),
          TextButton(
            onPressed: () => Navigator.pop(context, true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (confirmed != true) return;
    setState(() => _busy = true);
    try {
      final cleaned = await deleteApiProfile(
        widget.repository,
        widget.vault,
        widget.profile!,
      );
      if (mounted) {
        Navigator.pop(context, cleaned ? null : '接口已删除；系统加密密钥清理未完成，不会用于后续请求');
      }
    } catch (_) {
      if (mounted) {
        setState(() {
          _busy = false;
          _message = '删除未完成，请重试';
        });
      }
    }
  }

  Widget _field(
    TextEditingController c,
    String label, {
    bool secret = false,
    int? max,
    String? fieldKey,
  }) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: TextField(
      key: fieldKey == null ? null : ValueKey(fieldKey),
      controller: c,
      obscureText: secret,
      autocorrect: !secret,
      enableSuggestions: !secret,
      maxLength: max,
      decoration: InputDecoration(
        labelText: label,
        border: const OutlineInputBorder(),
      ),
      enabled: !_busy,
    ),
  );
  @override
  Widget build(BuildContext context) => PaperPage(
    appBar: AppBar(title: Text(widget.profile == null ? '新增接口' : '编辑接口')),
    body: Center(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 720),
        child: ListView(
          padding: const EdgeInsets.all(20),
          children: [
            const PaperSectionTitle('连接信息'),
            _field(_name, '显示名称', max: 100),
            _field(_url, 'API 地址 · HTTPS', max: 2000),
            _field(_model, '模型名称', max: 200, fieldKey: 'api-model'),
            OutlinedButton.icon(
              key: const ValueKey('fetch-api-models'),
              onPressed: _busy ? null : _loadModels,
              icon: const Icon(Icons.refresh),
              label: const Text('获取模型列表'),
            ),
            const Padding(
              padding: EdgeInsets.only(bottom: 16),
              child: Text('可从接口获取模型，也可以手动填写。此操作只查询模型名称。'),
            ),
            _field(
              _key,
              widget.profile == null ? 'API 密钥' : 'API 密钥 · 留空保留原密钥',
              secret: true,
              max: 4096,
            ),
            SwitchListTile(
              title: const Text('作为新书的默认接口'),
              value: _default,
              onChanged: _busy ? null : (v) => setState(() => _default = v),
            ),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('请求设置'),
              children: [
                _field(_timeout, '超时（秒）'),
                _field(_retries, '收到文字前自动重试次数 · 0–2'),
                _field(_tokens, '单次回答 token 上限 · 64–8192'),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('请求流式用量统计'),
                  subtitle: const Text('部分兼容接口需要开启才会报告 token 用量；请确认所用接口支持。'),
                  value: _requestUsage,
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _requestUsage = value),
                ),
                const Text('如果生成途中断开，已收到的文字会保留。需要继续时可手动重试。'),
              ],
            ),
            const SizedBox(height: 12),
            if (_message.isNotEmpty)
              Semantics(liveRegion: true, child: Text(_message)),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              title: const Text('单价与金额估算'),
              children: [
                SwitchListTile(
                  title: const Text('填写模型单价'),
                  value: _hasPricing,
                  onChanged: _busy
                      ? null
                      : (value) => setState(() => _hasPricing = value),
                ),
                const Text(
                  '按每 100 万 token 填写输入与输出单价。单价用于预解析金额粗估；只适用于所填的确切模型，后续请求按当时单价保存估算依据，已有记录不补算。',
                ),
                if (_hasPricing) ...[
                  _field(
                    _priceModel,
                    '单价适用模型',
                    max: 200,
                    fieldKey: 'api-price-model',
                  ),
                  _field(
                    _priceCurrency,
                    '币种代码，例如 CNY、USD',
                    max: 3,
                    fieldKey: 'api-price-currency',
                  ),
                  _field(
                    _priceInput,
                    '每百万输入 token 单价',
                    max: 14,
                    fieldKey: 'api-price-input',
                  ),
                  _field(
                    _priceOutput,
                    '每百万输出 token 单价',
                    max: 14,
                    fieldKey: 'api-price-output',
                  ),
                ],
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 12,
              children: [
                OutlinedButton(
                  onPressed: _busy ? null : _probe,
                  child: const Text('测试流式连接 · 少量 token'),
                ),
                FilledButton(
                  onPressed: _busy ? null : _save,
                  child: const Text('保存接口'),
                ),
                if (_busy)
                  TextButton(
                    onPressed: () {
                      _test?.cancel();
                      _modelsRequest?.cancel();
                    },
                    child: Text(_modelsRequest != null ? '取消获取' : '停止测试'),
                  ),
                if (widget.profile != null)
                  TextButton(
                    onPressed: _busy ? null : _delete,
                    child: const Text('删除接口'),
                  ),
              ],
            ),
          ],
        ),
      ),
    ),
  );
}
