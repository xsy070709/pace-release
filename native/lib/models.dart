part of 'main.dart';

String modelLabel(Obj config) => switch (config['provider']) {
  'chatgpt' => config['chatgpt'] == 'ready' ? 'ChatGPT 订阅' : '登录 ChatGPT',
  'paratera' => 'Paratera',
  'custom' =>
    (config['model'] ?? '').toString().isNotEmpty ? config['model'] : '配置 API',
  _ => '模型设置',
};

class _ModelSettings extends StatefulWidget {
  const _ModelSettings({
    required this.client,
    required this.initial,
    this.androidOverride,
  });
  final AssistantClient client;
  final Obj initial;
  final bool? androidOverride;
  @override
  State<_ModelSettings> createState() => _ModelSettingsState();
}

@visibleForTesting
Widget modelSettingsForTest(AssistantClient client, Obj initial) =>
    _ModelSettings(client: client, initial: initial, androidOverride: true);

class _ModelSettingsState extends State<_ModelSettings>
    with WidgetsBindingObserver {
  late Obj config = widget.initial;
  late String provider = config['provider'] ?? 'custom';
  late String protocol = switch (config['protocol']) {
    'anthropic_messages' => 'anthropic_messages',
    'responses' => 'responses',
    null when isAndroid && (config['baseUrl'] as String? ?? '').endsWith('/responses') => 'responses',
    _ => 'chat_completions',
  };
  late bool promptCache = config['promptCache'] == true;
  String _lastEndpointText = '';
  late final url = TextEditingController(text: config['baseUrl'] ?? '');
  late final model = TextEditingController(text: config['model'] ?? '');
  late String chatGptModel = config['chatgptModel'] ?? '';
  final secret = TextEditingController();
  bool busy = false;
  bool readBusy = false;
  int _requestGeneration = 0;
  void _abandonRead() {
    if (readBusy) { ++_requestGeneration; readBusy = false; }
  }
  String notice = '';
  Timer? loginPoll;
  bool refreshOnResume = false;
  bool pollSuspended = false;
  bool get isAndroid => widget.androidOverride ?? Platform.isAndroid;

  void syncLoginPoll() {
    if (pollSuspended || !isAndroid || provider != 'chatgpt' || config['chatgpt'] != 'pending') {
      loginPoll?.cancel();
      loginPoll = null;
      return;
    }
    loginPoll ??= Timer.periodic(const Duration(seconds: 2), (_) {
      if (WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        unawaited(perform('provider_get'));
      }
    });
  }

  @override
  void initState() {
    super.initState();
    _lastEndpointText = url.text.trim();
    url.addListener(_resetCacheOnEndpointChange);
    if (isAndroid) {
      WidgetsBinding.instance.addObserver(this);
      syncLoginPoll();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted && provider == 'chatgpt') {
          unawaited(perform('provider_get'));
        }
      });
    }
  }

  // Endpoint changes can select a different cache service or policy.
  // Require visible re-enablement rather than silently carrying the switch.
  void _resetCacheOnEndpointChange() {
    final address = url.text.trim();
    if (address == _lastEndpointText) return; // selection movement isn't an address edit
    _lastEndpointText = address;
    if (mounted && promptCache) setState(() => promptCache = false);
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed && provider == 'chatgpt' && !pollSuspended) {
      if (busy || readBusy) {
        refreshOnResume = true;
      } else {
        unawaited(perform('provider_get'));
      }
    }
  }

  @override
  void dispose() {
    if (isAndroid) WidgetsBinding.instance.removeObserver(this);
    loginPoll?.cancel();
    url.dispose();
    model.dispose();
    secret.dispose();
    super.dispose();
  }

  Future<void> perform(String op) async {
    final reading = op == 'provider_get' || op == 'provider_models';
    if (busy || (reading && readBusy)) return;
    if (reading || op == 'provider_login') pollSuspended = false;
    if (!reading) _abandonRead();
    if (op == 'provider_set' && provider == 'custom') {
      final host = Uri.tryParse(url.text.trim())?.host;
      if (!(Platform.isWindows &&
              ['localhost', '127.0.0.1', '::1'].contains(host)) &&
          secret.text.trim().isEmpty &&
          (config['hasKey'] != true || url.text.trim() != config['baseUrl'])) {
        setState(() => notice = '请输入该地址对应的 API 密钥。');
        return;
      }
    }
    final generation = ++_requestGeneration;
    final selected = provider;
    bool current() => mounted && generation == _requestGeneration && provider == selected;
    setState(() {
      if (reading) readBusy = true; else busy = true;
      notice = '';
    });
    var loadModels = false;
    try {
      final waiting = widget.client.request(
        op,
        op == 'provider_set'
            ? {
              'provider': provider,
              'baseUrl': provider == 'custom' ? url.text.trim() : '',
              'model': switch (provider) {
                'custom' => model.text.trim(),
                'chatgpt' when isAndroid => chatGptModel,
                _ => '',
              },
              'apiKey': provider == 'custom' ? secret.text.trim() : '',
              if (provider == 'custom') 'protocol': protocol,
              if (provider == 'custom' && protocol == 'anthropic_messages')
                'promptCache': promptCache,
            }
            : {},
      );
      final value = reading ? await waiting.timeout(const Duration(seconds: 12)) : await waiting;
      if (!current()) return;
      if (op == 'provider_set') {
        Navigator.pop(context, value);
        return;
      }
      if (isAndroid &&
          (op == 'provider_login' || op == 'provider_cancel' || op == 'provider_logout')) {
        if (op == 'provider_login') config = {...config, 'chatgpt': 'pending'};
        if (op == 'provider_logout') {
          chatGptModel = '';
          config = {...config, 'chatgpt': 'login', 'chatgptModels': []};
        }
        if (op == 'provider_cancel') {
          config = {...config, 'chatgpt': 'login', 'chatgptModels': []};
        }
        notice = (value['message'] ?? '').toString();
        if (op == 'provider_logout') notice = value['success'] == true
          ? '已退出登录。' : '已清除本机凭据，远程撤销尚未确认。';
        syncLoginPoll();
        refreshOnResume = true;
      } else if (op == 'provider_login') {
        notice = (value['message'] ?? '').toString();
      } else if (op == 'provider_logout') {
        chatGptModel = '';
        final status = await widget.client.request('provider_get', {});
        if (!current()) return;
        config = {...config, ...status};
        notice = value['success'] == true ? '已退出登录。' : '已退出本机登录，暂未确认远程授权撤销。';
      } else {
        config = {...config, ...value};
        if (isAndroid &&
            op == 'provider_get' &&
            config['chatgpt'] != 'pending') {
          loadModels = config['chatgpt'] == 'ready' && chatGptChoices.isEmpty;
        }
        if (isAndroid && op == 'provider_get') syncLoginPoll();
        if (op == 'provider_models' &&
            !chatGptChoices.any((m) => m['slug'] == chatGptModel)) {
          chatGptModel = chatGptChoices.firstOrNull?['slug'] as String? ?? '';
        }
      }
    } on TimeoutException {
      if (current()) notice = '订阅响应较慢，可切换服务或稍后刷新。';
    } on FormatException catch (e) {
      if (current()) notice = e.message;
    } catch (_) {
      if (current()) notice = '无法更新设置，请重试。';
    } finally {
      if (current()) setState(() {
        if (reading) readBusy = false; else busy = false;
      });
    }
    if (!current()) return;
    if (mounted && refreshOnResume && provider == 'chatgpt') {
      refreshOnResume = false;
      await perform('provider_get');
      return;
    }
    if (mounted && loadModels) await perform('provider_models');
  }

  List<Obj> get chatGptChoices =>
      List<Obj>.from(config['chatgptModels'] ?? const []);

  Widget choice(String id, String title, IconData icon) => Padding(
    padding: const EdgeInsets.only(bottom: 7),
    child: Material(
      color: provider == id ? soft : wash,
      borderRadius: BorderRadius.circular(12),
      child: ListTile(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(12)),
        leading: Icon(icon, size: 21, color: provider == id ? accent : muted),
        title: Text(
          title,
          style: TextStyle(
            fontSize: 15,
            color: provider == id ? accent : ink,
            fontWeight: FontWeight.w600,
          ),
        ),
        trailing:
            provider == id
                ? const Icon(Icons.check_rounded, color: accent)
                : null,
        onTap:
            busy
                ? null
                : () {
                  setState(() {
                    _abandonRead();
                    refreshOnResume = false;
                    pollSuspended = false;
                    provider = id;
                    notice = '';
                    syncLoginPoll();
                  });
                  if (isAndroid && id == 'chatgpt') {
                    unawaited(perform('provider_get'));
                  }
                },
      ),
    ),
  );
  Widget field(
    String label,
    String hint,
    TextEditingController controller, {
    bool hide = false,
  }) => Padding(
    padding: const EdgeInsets.only(top: 12),
    child: TextField(
      controller: controller,
      enabled: !busy,
      obscureText: hide,
      enableSuggestions: false,
      autocorrect: false,
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        floatingLabelBehavior: FloatingLabelBehavior.always,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
      ),
    ),
  );
  @override
  Widget build(BuildContext context) {
    final status = config['chatgpt'];
    final available =
        provider == 'custom' ||
        (provider == 'chatgpt'
            ? status == 'ready' && (!isAndroid || chatGptChoices.any((m) => m['slug'] == chatGptModel))
            : config['parateraReady'] == true);
    return SafeArea(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          22,
          12,
          22,
          20 + MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          mainAxisSize: MainAxisSize.min,
          children: [
            Row(
              children: [
                const Expanded(
                  child: Text(
                    '模型设置',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.w700),
                  ),
                ),
                IconButton(
                  onPressed: busy ? null : () => Navigator.pop(context),
                  icon: const Icon(Icons.close, size: 20),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              '模型配置和凭据保存在当前设备，跨步调账号共用，不会随工作区同步或写入聊天日志。',
              style: TextStyle(
                color: Theme.of(context).colorScheme.onSurfaceVariant,
                fontSize: 12,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 10),
            if (Platform.isWindows || isAndroid)
              choice('chatgpt', 'ChatGPT 订阅', Icons.auto_awesome_outlined),
            choice('custom', '自定义 API', Icons.tune_rounded),
            if (Platform.isWindows &&
                (config['parateraReady'] == true || provider == 'paratera'))
              choice('paratera', 'Paratera', Icons.cloud_outlined),
            const SizedBox(height: 9),
            if (provider == 'chatgpt' && isAndroid) ...[
              Text(
                switch (status) {
                  'ready' => '已授权使用 ChatGPT 订阅。请选择模型。',
                  'pending' => '正在等待浏览器授权。未完成时可取消并重新登录。',
                  'limited' => '已验证账号，但尚未授权使用 ChatGPT 订阅。可以重新授权或退出登录。',
                  _ => '在手机上登录 ChatGPT 并授权使用订阅额度。若授权期间应用已重启，请重新登录。',
                },
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  height: 1.55,
                ),
              ),
              if (status == 'ready' && chatGptChoices.isNotEmpty)
                DropdownButtonFormField<String>(
                  initialValue:
                      chatGptChoices.any((m) => m['slug'] == chatGptModel)
                          ? chatGptModel
                          : null,
                  isExpanded: true,
                  decoration: const InputDecoration(labelText: '订阅模型'),
                  items: [
                    for (final model in chatGptChoices)
                      DropdownMenuItem(
                        value: model['slug'] as String,
                        child: Text(
                          model['display_name'] as String,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged:
                      busy
                          ? null
                          : (value) =>
                              setState(() => chatGptModel = value ?? ''),
                ),
              if ((config['chatgptNotice'] ?? '').toString().isNotEmpty &&
                  status != 'ready')
                Padding(
                  padding: const EdgeInsets.only(top: 8),
                  child: Text(config['chatgptNotice'] as String),
                ),
              Wrap(
                spacing: 8,
                children: [
                  if (status != 'ready')
                    TextButton(
                      onPressed:
                          busy || status == 'pending'
                              ? null
                              : () => perform('provider_login'),
                      child: const Text('用 ChatGPT 登录'),
                    ),
                  if (status == 'pending')
                    TextButton(
                      onPressed: busy ? null : () => perform('provider_cancel'),
                      child: const Text('取消登录'),
                    ),
                  TextButton(
                    onPressed:
                        busy || readBusy
                            ? null
                            : () => perform(
                              status == 'ready'
                                  ? 'provider_models'
                                  : 'provider_get',
                            ),
                    child: Text(status == 'ready' ? '刷新模型' : '刷新登录状态'),
                  ),
                  if (status == 'ready' || status == 'limited')
                    TextButton(
                      onPressed: busy ? null : () => perform('provider_logout'),
                      child: const Text('退出登录'),
                    ),
                ],
              ),
            ] else if (provider == 'chatgpt') ...[
              Text(
                switch (status) {
                  'ready' => '已通过 ChatGPT 登录。使用订阅中的 Codex 额度。',
                  'missing' => '请先安装官方 Codex CLI，然后刷新登录状态。',
                  'api_key' => '当前是 API 密钥登录。订阅模式不会使用这份密钥。',
                  _ => '使用包含 Codex 的 ChatGPT 账户授权，登录状态将保存在此设备上。',
                },
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  height: 1.55,
                ),
              ),
              if (status != 'ready')
                Wrap(
                  spacing: 8,
                  children: [
                    if (status != 'missing')
                      TextButton(
                        onPressed:
                            busy ? null : () => perform('provider_login'),
                        child: const Text('用 ChatGPT 登录'),
                      ),
                    TextButton(
                      onPressed: busy || readBusy ? null : () => perform('provider_get'),
                      child: const Text('刷新登录状态'),
                    ),
                  ],
                ),
            ] else if (provider == 'custom') ...[
              Text(
                '选择服务商支持的 API 协议，按其规则计费。',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                  height: 1.5,
                ),
              ),
              const SizedBox(height: 12),
              DropdownButtonFormField<String>(
                initialValue: protocol,
                isExpanded: true,
                decoration: const InputDecoration(labelText: 'API 协议'),
                items: const [
                  DropdownMenuItem(value: 'chat_completions', child: Text('Chat Completions')),
                  DropdownMenuItem(value: 'responses', child: Text('Responses')),
                  DropdownMenuItem(value: 'anthropic_messages', child: Text('Anthropic Messages')),
                ],
                onChanged: busy ? null : (value) {
                  if (value != null) setState(() {
                    protocol = value;
                    if (value != 'anthropic_messages') promptCache = false;
                  });
                },
              ),
              field('API 地址', protocol == 'anthropic_messages'
                  ? 'https://api.anthropic.com/v1' : 'https://api.openai.com/v1', url),
              field('模型名称', '填写服务商提供的模型 ID', model),
              field(
                'API 密钥',
                config['hasKey'] == true ? '地址不变时留空沿用原密钥' : '输入 API Key',
                secret,
                hide: true,
              ),
              if (protocol == 'anthropic_messages')
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('提示缓存'),
                  subtitle: const Text('可选。服务支持时缓存已发送的上下文，可能产生缓存写入费用；不支持请关闭。'),
                  value: promptCache,
                  onChanged: busy ? null : (value) => setState(() => promptCache = value),
                ),
            ] else
              Text(
                config['parateraReady'] == true
                    ? '使用此 Windows 账户配置的 Paratera 密钥。'
                    : '未检测到本机密钥，请选择自定义 API。',
                style: TextStyle(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            if (readBusy && provider == 'chatgpt') Row(
              children: [
                const SizedBox(width: 16,height:16,child:CircularProgressIndicator(strokeWidth:2)),
                const SizedBox(width:8),
                const Expanded(child:Text('正在刷新订阅…')),
                TextButton(onPressed:()=>setState(() { _abandonRead(); pollSuspended=true; refreshOnResume=false; syncLoginPoll(); }),child:const Text('停止等待')),
              ],
            ),
            if (notice.isNotEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 12),
                child: SelectableText(
                  notice,
                  style: TextStyle(
                    color: Theme.of(context).colorScheme.onSurface,
                  ),
                ),
              ),
            const SizedBox(height: 18),
            FilledButton(
              onPressed:
                  busy || !available ? null : () => perform('provider_set'),
              child: Text(busy ? '处理中…' : '保存设置'),
            ),
          ],
        ),
      ),
    );
  }
}
