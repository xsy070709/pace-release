part of 'main.dart';

// Only a completed local save/readback can change a live preview to 'saved'.
// Never interpret model text (including JSON in the text) as a receipt.
class _CalendarReceipt {
  _CalendarReceipt(this.state, this.editable, [this.count = 0]);
  String state;
  final int editable;
  int count;

  factory _CalendarReceipt.history(dynamic data) {
    if (data is Map && data['editable_count'] is int && data['count'] is int) {
      final int edits = data['editable_count'], n = data['count'];
      final state = data['state'];
      if (state == 'not_written' && edits >= 0 && n == 0) {
        return _CalendarReceipt('not_written', edits);
      }
      if (n > 0 && n <= edits && const {'failed', 'saved'}.contains(state)) {
        return _CalendarReceipt(state, edits, n);
      }
    }
    // Older messages and interrupted saves have no verified outcome.
    return _CalendarReceipt('unknown', 0);
  }

  String get label => switch (state) {
    'saved' => '本机日历 · 当时已保存 $count 项',
    'failed' => '本机日历 · 保存失败，未写入',
    'saving' => '本机日历 · 正在核实保存结果',
    'not_written' => editable > 0 ? '本机日历 · 预览未确认，未写入' : '本机日历 · 本轮未写入',
    'temporary' => '临时日历 · 仅本次运行有效',
    'invalid' => '本机日历 · 预览状态异常，未写入',
    _ => '本机日历 · 写入结果未核实，请打开日历核对',
  };
}

Obj _historyMessage(Obj item) {
  if (item['role'] != 'assistant' || item['workspace'] == true) return item;
  return {
    ...item,
    '_receipt': _CalendarReceipt.history(item['calendar_write']),
  };
}

Obj _previewMessage(Obj answer, String text, {bool canConfirm = true}) {
  final status = answer['calendar_write'];
  final editable = (answer['editable'] as List?)?.length ?? 0;
  final valid =
      status == null && answer['calendar_turn'] == null ||
      status is Map &&
          status['state'] == 'not_written' &&
          status['editable_count'] is int &&
          status['editable_count'] == editable;
  // Older helpers can return only text. Even an apparent success in an
  // untrusted preview is a read-only answer until the user confirms.
  return {
    'role': 'assistant',
    'text': text,
    if (_AgentMetrics.parse(answer['agent_metrics']) case final metrics?)
      '_agentMetrics': metrics,
    '_receipt': _CalendarReceipt(
      valid ? 'not_written' : 'invalid',
      canConfirm ? editable : 0,
    ),
  };
}

extension _CalendarMessages on _AssistantState {
  Widget _withReceipt(Obj item) {
    final rawReceipt = item['_receipt'];
    final receipt = rawReceipt is _CalendarReceipt ? rawReceipt : null;
    if (receipt == null && item['_agentMetrics'] is! _AgentMetrics) return message(item);
    // Old clients use a fixed first line. The live receipt supersedes it,
    // especially after saving. Leave ordinary chat and clarifications intact.
    var text = item['text'] as String;
    for (final prefix in ['本轮仅供预览，未写入日历。', '本轮未写入日历。']) {
      if (text == prefix || text.startsWith('$prefix\n')) {
        text = text.substring(prefix.length).trimLeft();
        break;
      }
    }
    final colors = Theme.of(context).colorScheme;
    final color = switch (receipt?.state) {
      'saved' => colors.primary,
      'unknown' || 'failed' => colors.error,
      _ => colors.onSurfaceVariant,
    };
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        if (text.isNotEmpty) message({'role': 'assistant', 'text': text}),
        if (item['_agentMetrics'] case final _AgentMetrics metrics)
          Padding(
            padding: const EdgeInsets.only(left: 30),
            child: TextButton.icon(
              onPressed: !_current ? null : () => _workspaceDialog<void>(
                context: context,
                builder: (ctx) => AlertDialog(
                  title: const Text('本轮执行详情'),
                  scrollable: true,
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      for (final (i, call) in metrics.calls.indexed)
                        Padding(
                          padding: const EdgeInsets.only(bottom: 8),
                          child: Text('第 ${i + 1} 轮 · ${_AgentMetrics.seconds(call.elapsed)} 秒\n'
                            '总输入 ${call.input ?? "未报告"} / 输出 ${call.output ?? "未报告"} token\n'
                            '输入缓存命中 ${call.cached ?? "未报告"} token${_AgentMetrics.cacheRatio(call.cached, call.input)}'
                            '${call.created != null || call.uncached != null ? "\n缓存写入 ${call.created ?? "未报告"} / 非缓存输入 ${call.uncached ?? "未报告"} token" : ""}'),
                        ),
                      const Text('数据由模型服务返回；未报告不代表零。缓存命中不是实际计费金额。'),
                    ],
                  ),
                  actions: [TextButton(onPressed: () => Navigator.pop(ctx), child: const Text('关闭'))],
                ),
              ),
              icon: const Icon(Icons.info_outline, size: 15),
              label: Text('本轮执行 · ${metrics.calls.length} 轮 · ${_AgentMetrics.seconds(metrics.elapsed)} 秒'),
            ),
          ),
        if (receipt != null)
        Padding(
          padding: const EdgeInsets.only(left: 30, bottom: 16),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                receipt.state == 'saved'
                    ? Icons.check_circle_outline
                    : Icons.event_note_outlined,
                size: 17,
                color: color,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  item['synced'] == true
                      ? receipt.label.replaceFirst('本机日历', '原设备日历')
                      : receipt.label,
                  style: TextStyle(
                    fontSize: 13,
                    height: 1.4,
                    color: color,
                    fontWeight: FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _recordCalendarWrite(
    Obj preview,
    int count,
    _WorkspaceScope scope,
    Future<void> Function() confirm,
  ) async {
    final receipt = preview['_receipt'] as _CalendarReceipt;
    final turn = preview['calendar_turn'];
    final api = client!;
    final name = thread;
    bool current() =>
        mounted &&
        app.mounted &&
        app.sameScope(scope) &&
        !app._assistantLocked &&
        thread == name;
    Future<void> record(String state) async {
      if (turn == null)
        return; // Legacy helpers have no persistent receipt API.
      final ack = await api.request('calendar_receipt', {
        'turn': turn,
        'thread': name,
        'state': state,
        'count': count,
      });
      if (ack['state'] != state || ack['count'] != count) {
        throw const FormatException('日历回执未核实。');
      }
    }

    if (!current() || count <= 0 || count > receipt.editable) {
      throw const _CalendarInvalidated();
    }
    if (app.widget.store == null) {
      await confirm();
      receipt.state = 'temporary';
      return;
    }
    try {
      await record('saving');
    } catch (_) {
      throw const FormatException('未能登记本次确认，日历未更改。请重新预览。');
    }
    if (!current()) return;
    receipt.state = 'saving';
    receipt.count = count;
    var outcome = 'unknown';
    try {
      // Registering the attempt is asynchronous. Recheck the exact preview
      // and calendar before passing the selection to the existing write queue.
      if (!identical(plan, preview) || baseline != jsonEncode(app.data)) {
        throw const _CalendarInvalidated();
      }
      await confirm();
      outcome = 'saved';
    } on _CalendarInvalidated catch (e) {
      if (!e.uncertain) outcome = 'failed';
      rethrow;
    } on FormatException {
      outcome = 'failed';
      rethrow;
    } finally {
      if (current()) {
        receipt.state = outcome;
        try {
          await record(outcome);
        } catch (_) {
          // Never replay a successful calendar mutation to repair its history.
          if (current() && outcome == 'saved') {
            error = '日历已保存，对话回执未核实。请重开日历核对，勿重复提交。';
          }
        }
      }
    }
  }
}


/// Device-local, numeric provider observations. Never persisted as chat memory
/// or synced with conversational history.
class _AgentMetrics {
  _AgentMetrics(this.elapsed, this.calls);
  final int elapsed;
  final List<({int elapsed, int? input, int? output, int? cached, int? created, int? uncached})> calls;
  static int? _number(dynamic value) =>
      value is int && value >= 0 && value <= 1000000000 ? value : null;
  static String seconds(int ms) => (ms / 1000).toStringAsFixed(1);
  static String cacheRatio(int? cached, int? total) {
    if (cached == null || total == null || total <= 0 || cached > total) return '';
    return '（占总输入 ${(cached * 100 / total).toStringAsFixed(1)}%）';
  }
  static _AgentMetrics? parse(dynamic value) {
    if (value is! Map || value['calls'] is! List) return null;
    final elapsed = _number(value['elapsedMs']);
    final calls = value['calls'] as List;
    if (elapsed == null || calls.isEmpty || calls.length > 5) return null;
    final result = <({int elapsed, int? input, int? output, int? cached, int? created, int? uncached})>[];
    for (final call in calls) {
      if (call is! Map) return null;
      final duration = _number(call['elapsedMs']);
      if (duration == null) return null;
      final usage = call['usage'];
      result.add((
        elapsed: duration,
        input: usage is Map ? _number(usage['inputTokens']) : null,
        output: usage is Map ? _number(usage['outputTokens']) : null,
        cached: usage is Map ? _number(usage['cachedInputTokens']) : null,
        created: usage is Map ? _number(usage['cacheCreationInputTokens']) : null,
        uncached: usage is Map ? _number(usage['uncachedInputTokens']) : null,
      ));
    }
    return _AgentMetrics(elapsed, result);
  }
}
