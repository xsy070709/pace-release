part of 'main.dart';

const _reminderChannel = MethodChannel('pace/reminders');

// The native side re-reads the last committed file. No calendar contents or
// unconfirmed editor drafts are sent over the channel.
Future<Obj> _reminderRequest(String operation) async {
  try {
    final result = await _reminderChannel.invokeMethod<Map>(operation);
    if (result != null) return Obj.from(result);
  } on PlatformException {
    // Only return public status text to the view.
  } on MissingPluginException {
    // Older builds have no scheduling bridge.
  }
  return {'state': 'error'};
}

class AndroidReminderSettings extends StatefulWidget {
  const AndroidReminderSettings({super.key});
  @override
  State<AndroidReminderSettings> createState() =>
      _AndroidReminderSettingsState();
}

class _AndroidReminderSettingsState extends State<AndroidReminderSettings> {
  Obj result = {};
  bool busy = true;
  @override
  void initState() {
    super.initState();
    unawaited(request('refresh'));
  }

  Future<void> request(String operation) async {
    if (!busy) setState(() => busy = true);
    final response = await _reminderRequest(operation);
    if (mounted)
      setState(() {
        result = response;
        busy = false;
      });
  }

  @override
  Widget build(BuildContext context) {
    final state = result['state'];
    final summary = switch (state) {
      'enabled' =>
        '提醒已开启，等待触发 ${result['pending'] ?? 0} 项。'
            '${(result['skipped'] ?? 0) == 0 ? '' : '有 ${result['skipped']} 项时间或标识需要核对。'}',
      'blocked' => '系统未允许通知，请检查应用权限和日程通知频道。',
      'off' => '手机提醒尚未开启。',
      _ => '暂时无法核实提醒，请检查日历后重试。',
    };
    return PopScope(
      canPop: !busy,
      child: AlertDialog(
        scrollable: true,
        title: const Text('手机提醒'),
        content: SizedBox(
          width: 360,
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(busy ? '正在核对…' : summary),
              const SizedBox(height: 12),
              const Text('按本机时区提醒定时日程开始和任务截止。已完成、不提醒或没有具体时刻的事项不安排。'),
              const SizedBox(height: 8),
              const Text('系统可能延后通知。若已到提醒时间，开启时可能立即通知。关闭不会改变各事项的提前时长。'),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: busy ? null : () => Navigator.pop(context),
            child: const Text('关闭'),
          ),
          if (state != 'off' && !busy)
            TextButton(
              onPressed: () => request('disable'),
              child: const Text('停用提醒'),
            ),
          if (!busy)
            FilledButton(
              onPressed:
                  () => request(
                    state == 'enabled' || state == 'error'
                        ? 'refresh'
                        : 'enable',
                  ),
              child: Text(
                state == 'enabled' || state == 'error' ? '重新核对' : '开启手机提醒',
              ),
            ),
        ],
      ),
    );
  }
}
