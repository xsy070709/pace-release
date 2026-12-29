part of 'main.dart';

/// Personal workspace tools run before the model, even without a provider.
/// Only the explicit confirmation button may invoke the pending write.
class LocalAction {
  const LocalAction(this.message, {this.write, this.deleting = false});
  final String message;
  final Future<String> Function(void Function(Obj)? verified)? write;
  Future<String> Function()? get commit =>
      write == null ? null : () => write!(null);
  final bool deleting;

  Future<String> resolve(
    BuildContext context, {
    Future<bool> Function()? check,
    void Function(Obj)? verified,
  }) async {
    if (write == null) return message;
    final approved = await _workspaceDialog<bool>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            title: Text(deleting ? '核对删除对象' : '核对本地变更'),
            content: SingleChildScrollView(child: Text(message)),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                style:
                    deleting
                        ? FilledButton.styleFrom(backgroundColor: tone('rose'))
                        : null,
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(deleting ? '确认删除' : '确认保存'),
              ),
            ],
          ),
    );
    if (!context.mounted || approved != true) return '已取消，未写入。';
    if (check != null && (!await check() || !context.mounted)) {
      return '对话或工作区已变化，预览已失效。';
    }
    return write!(verified);
  }
}

// Only route to guidance. Never split text into executable subcommands.
LocalAction? _mixedDeletion(String text) {
  bool has(String pattern) =>
      RegExp(pattern, caseSensitive: false).hasMatch(text);
  if (!has(r'删除|删掉|移除|清除|\b(?:delete|remove)\b')) return null;
  final countdown = has(r'倒数日|倒计时|\bcountdown\b');
  final other = has(
    r'(?:^|[，,。；;！!？?、：:\n]|并且?|然后|同时|还要|再|接着|以及|且)\s*(?:请|帮我|再|先|另|同时|并){0,4}'
    r'(?:修改|更新|调整|改期|更改|创建|新建|添加|新增|清空|设置|改为|改到|(?:把|将).{1,60}改|(?:取消)?完成|(?:取消)?勾选|恢复未完成|(?:把|将)?.{0,60}标(?:记)?为(?:未|已)?完成)|'
    r'(?:^|[\s,;:.])(?:add|create|edit|update|reschedule|change|clear|mark|reopen|complete|uncomplete|uncheck)\b',
  );
  if (!other && !(countdown && has(r'任务|日程|活动|\b(?:task|event)s?\b')))
    return null;
  final extra = countdown ? '\n倒数日请单独发送「新建倒数日 名称 YYYY-MM-DD」，不会作为任务创建。' : '';
  return LocalAction(
    '本轮未写入。删除与其他变更请分批预览，每批单独确认。\n'
    '仅在确要删除时，每项都写「删除」和完整名称，多项用逗号分隔。勾选后还需再次确认。\n'
    '新增、改期、完成或取消完成、修改地点或说明请另发，指明事项全名和新内容。$extra',
  );
}

extension WorkspaceActions on PaceState {
  LocalAction? localAction(String text) {
    try {
      // The workspace parser owns its payload, including note bodies and
      // project descriptions. Never interpret those as calendar instructions.
      final input = text.trim();
      return workspaceCommand(input) ??
          _mixedDeletion(input) ??
          countdownAction(input);
    } on FormatException catch (e) {
      return LocalAction(e.message);
    }
  }

  LocalAction localWrite({
    required String preview,
    required String receipt,
    required Obj operation,
    required Object Function() read,
    required void Function() apply,
    required void Function() rollback,
    bool deleting = false,
  }) {
    final scope = activeScope;
    String revision() => jsonEncode([today, read()]);
    final baseline = revision();
    var used = false;
    return LocalAction(
      preview,
      deleting: deleting,
      write: (verified) async {
        if (used || !mounted || !sameScope(scope) || revision() != baseline) {
          return '预览已失效，请重新查询。';
        }
        used = true;
        if (!await saveLocalChange(apply, rollback, revision)) {
          return '本机保存失败，请核对存储空间后重试。';
        }
        if (!sameScope(scope)) return '预览已失效，请重新查询。';
        verified?.call(operation);
        return receipt;
      },
    );
  }
}
