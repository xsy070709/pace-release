part of 'main.dart';

class _RegisterCloud extends StatefulWidget {
  const _RegisterCloud({required this.origin, required this.showServer});
  final Uri origin;
  final bool showServer;
  @override
  State<_RegisterCloud> createState() => _RegisterCloudState();
}

class _RegisterCloudState extends State<_RegisterCloud> {
  final name = TextEditingController();
  final invitation = TextEditingController();
  final issued = TextEditingController();
  final newPassword = TextEditingController(),
      confirmation = TextEditingController();
  String? mode;
  bool loadingMode = true;
  final active = <HttpClient>{};
  late final AppLifecycleListener lifecycle;
  bool busy = false, visible = false, saved = false;
  String? problem;
  bool get created => issued.text.isNotEmpty;

  @override
  void initState() {
    super.initState();
    lifecycle = AppLifecycleListener(
      onInactive: () {
        if (mounted && visible) setState(() => visible = false);
      },
    );
    unawaited(loadMode());
  }

  Future<void> loadMode() async {
    if (mounted)
      setState(() {
        loadingMode = true;
        problem = null;
      });
    try {
      final value = await CloudClient.registrationMode(
        widget.origin,
        active: active,
      );
      if (mounted) setState(() => mode = value);
    } catch (_) {
      if (mounted) setState(() => problem = '无法连接注册服务，请检查网络或稍后重试。');
    } finally {
      if (mounted) setState(() => loadingMode = false);
    }
  }

  @override
  void dispose() {
    lifecycle.dispose();
    for (final client in active.toList()) {
      client.close(force: true);
    }
    name.dispose();
    invitation.dispose();
    issued.dispose();
    newPassword.dispose();
    confirmation.dispose();
    super.dispose();
  }

  Future<void> create() async {
    if (busy || created || loadingMode || mode == null || mode == 'closed')
      return;
    FocusScope.of(context).unfocus();
    final user = name.text.trim();
    final code = invitation.text.trim();
    final chosen = newPassword.text;
    if (mode == 'self_service' && chosen != confirmation.text) {
      setState(() => problem = '两次输入的密码不一致。');
      return;
    }
    setState(() {
      busy = true;
      problem = null;
    });
    try {
      if (mode == 'self_service') {
        await CloudClient.registerPassword(
          widget.origin,
          user,
          chosen,
          active: active,
        );
        if (!mounted) return;
        setState(() => busy = false);
        Navigator.pop(context, (name: user, key: chosen));
        return;
      }
      final accessKey = await CloudClient.register(
        widget.origin,
        user,
        code,
        active: active,
      );
      if (!mounted) return;
      invitation.clear();
      name.text = user;
      issued.text = accessKey;
    } on FormatException catch (e) {
      if (mounted) problem = e.message;
    } on CloudException catch (e) {
      if (!mounted) return;
      if (e.code != 409) invitation.clear();
      problem = e.message;
    } catch (_) {
      if (mounted) problem = '未能确认注册结果。请先尝试登录；若未创建，再重新注册。';
    } finally {
      if (mounted) setState(() => busy = false);
    }
  }

  void finish(bool login) {
    if (busy || !created || !saved) return;
    Navigator.pop(context, (name: name.text, key: login ? issued.text : null));
  }

  @override
  Widget build(BuildContext context) => PopScope(
    canPop: !busy && !created,
    child: AlertDialog(
      scrollable: true,
      title: Text(created ? '请保存登录口令' : '注册步调账号'),
      content: SizedBox(
        width: 375,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (widget.showServer) ...[
              Text('注册服务：${widget.origin}'),
              const SizedBox(height: 12),
            ],
            if (!created) ...[
              if (loadingMode)
                const LinearProgressIndicator()
              else if (mode == null)
                TextButton(onPressed: loadMode, child: const Text('重新连接注册服务'))
              else if (mode == 'closed')
                const Text('服务器暂未开放注册。')
              else if (mode == 'self_service')
                const Text('设置账号和密码，在其他设备用同一账号登录即可同步。')
              else
                const Text('此服务器采用一次性邀请码注册。已有账号请直接登录。'),
              if (mode != null && mode != 'closed') ...[
                TextField(
                  key: const ValueKey('register-name'),
                  controller: name,
                  enabled: !busy,
                  decoration: const InputDecoration(labelText: '新账号'),
                  autocorrect: false,
                  enableSuggestions: false,
                ),
                if (mode == 'self_service') ...[
                  TextField(
                    key: const ValueKey('register-password'),
                    controller: newPassword,
                    enabled: !busy,
                    obscureText: true,
                    enableSuggestions: false,
                    autocorrect: false,
                    enableIMEPersonalizedLearning: false,
                    decoration: const InputDecoration(
                      labelText: '密码（12–128 个字符）',
                      helperText: '使用英文字母、数字或符号，不含空格',
                    ),
                  ),
                  TextField(
                    key: const ValueKey('register-confirmation'),
                    controller: confirmation,
                    enabled: !busy,
                    obscureText: true,
                    enableSuggestions: false,
                    autocorrect: false,
                    enableIMEPersonalizedLearning: false,
                    decoration: const InputDecoration(labelText: '确认密码'),
                  ),
                ] else
                  TextField(
                    key: const ValueKey('register-invitation'),
                    controller: invitation,
                    enabled: !busy,
                    decoration: const InputDecoration(labelText: '邀请码'),
                    autocorrect: false,
                    enableSuggestions: false,
                    obscureText: true,
                    enableIMEPersonalizedLearning: false,
                    autofillHints: null,
                  ),
              ],
              if (problem != null)
                Text(
                  problem!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
            ] else ...[
              Text('账号  ${name.text}'),
              const Text('该口令只显示一次，请妥善保存在密码管理器中。请勿发送至群聊或保存到共享文件。'),
              TextField(
                key: const ValueKey('issued-key'),
                controller: issued,
                readOnly: true,
                obscureText: !visible,
                enableSuggestions: false,
                autocorrect: false,
                enableIMEPersonalizedLearning: false,
                autofillHints: null,
                decoration: InputDecoration(
                  labelText: '新账号登录口令',
                  suffixIcon: IconButton(
                    tooltip: visible ? '隐藏口令' : '查看口令',
                    icon: Icon(
                      visible ? Icons.visibility_off : Icons.visibility,
                    ),
                    onPressed: () => setState(() => visible = !visible),
                  ),
                ),
              ),
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('已妥善保存口令'),
                value: saved,
                onChanged: (v) => setState(() => saved = v == true),
              ),
            ],
          ],
        ),
      ),
      actions: [
        if (!created) ...[
          TextButton(
            onPressed: busy ? null : () => Navigator.pop(context),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed:
                busy || loadingMode || mode == null || mode == 'closed'
                    ? null
                    : create,
            child: Text(busy ? '正在注册…' : '创建账号'),
          ),
        ] else ...[
          TextButton(
            onPressed: saved ? () => finish(false) : null,
            child: const Text('稍后登录'),
          ),
          FilledButton(
            onPressed: saved ? () => finish(true) : null,
            child: const Text('继续登录'),
          ),
        ],
      ],
    ),
  );
}
