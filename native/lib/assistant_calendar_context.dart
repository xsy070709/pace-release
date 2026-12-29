part of 'main.dart';

typedef _CalendarWindow = ({int first, int last});

class _CalendarQueryContext {
  const _CalendarQueryContext(this.window, this.items);
  final _CalendarWindow window;
  final List<Obj> items;

  static _CalendarQueryContext? fromResponse(Object? value, List<Obj> sent) {
    if (value is! Map ||
        value['first'] is! String ||
        value['last'] is! String ||
        value['uids'] is! List)
      return null;
    try {
      final first = dayOf(value['first']), last = dayOf(value['last']);
      final window = (first: first, last: last);
      if (last < first || last - first >= 62) return null;
      final uids = (value['uids'] as List).toSet();
      if (uids.length != (value['uids'] as List).length) return null;
      final matches = sent.where((item) => uids.contains(item['uid'])).toList();
      if (matches.length != uids.length ||
          matches.map((item) => item['uid']).toSet().length != matches.length ||
          matches.any((item) => !_inCalendarWindow(item, window)))
        return null;
      return _CalendarQueryContext(window, matches);
    } on FormatException {
      return null;
    }
  }
}

bool _inCalendarWindow(Obj item, _CalendarWindow window) {
  if (item['all_day'] == true) {
    return dayOf(item['start']) <= window.last &&
        dayOf(item['end']) > window.first;
  }
  final start = assistantMinute(item['start']),
      end = assistantMinute(item['end']);
  final first = window.first * 1440, stop = (window.last + 1) * 1440;
  return start < stop && (end == start ? start >= first : end > first);
}

_CalendarWindow? _relativeCalendarWindow(String text, DateTime now) {
  final phrase = text.trim().replaceFirst(RegExp(r'[。？?！!]$'), '');
  final day = num(now.year, now.month - 1, now.day);
  final monday = day - now.weekday + 1;
  return switch (phrase) {
    '未来两周' || '未来2周' || '接下来两周' || '未来两周呢' => (first: day, last: day + 13),
    '这周和下周' || '本周和下周' => (first: monday, last: monday + 13),
    '这周' || '本周' => (first: monday, last: monday + 6),
    '下周' => (first: monday + 7, last: monday + 13),
    _ => null,
  };
}

bool _calendarDuplicateRequest(String text) => RegExp(
  r'重复(?:的)?(?:日程|安排|记录)|去重|每个时段保留|重复.*保留|duplicate',
  caseSensitive: false,
).hasMatch(text);

bool _plainCancellationRequest(String text) =>
    !_calendarDuplicateRequest(text) &&
    !RegExp(
      "[\"'“”‘’「」『』<>：:?\\r\\n？]|不|别|能否|是否|怎么|如何|如果|引用|示例|历史",
    ).hasMatch(text) &&
    RegExp(r'^(?:请|帮我|把|取消)|取消[。！!]?$').hasMatch(text.trim()) &&
    text.contains('取消');

class _CalendarReview {
  const _CalendarReview(
    this.query,
    this.snapshot, {
    this.cancellation = false,
    this.duplicates,
  });
  final _CalendarQueryContext query;
  final String snapshot;
  final bool cancellation;
  final List<CalendarDuplicateGroup>? duplicates;
}

extension _CalendarConversation on _AssistantState {
  _CalendarReview _reviewCalendarQuery(
    _CalendarQueryContext query,
    String question,
    String snapshot,
  ) {
    if (_calendarDuplicateRequest(question)) {
      final uids = query.items.map((item) => item['uid']).toSet();
      final groups =
          app
              .localDuplicateReport()
              .groups
              .where(
                (group) => group.records.every(
                  (row) => uids.contains('e${row.snapshot['id']}'),
                ),
              )
              .toList();
      return _CalendarReview(query, snapshot, duplicates: groups);
    }
    return _CalendarReview(
      query,
      snapshot,
      cancellation: _plainCancellationRequest(question),
    );
  }

  Future<bool> _continueCalendarRead(String question) async {
    final previous = _calendarQuery;
    if (previous == null) return false;
    final now = app.currentTime;
    final window = _relativeCalendarWindow(question, now);
    final duplicates =
        _calendarDuplicateRequest(question) &&
        RegExp(r'^(?:请|帮我|把|检查|核对|删除|每个|每段|去重|先)').hasMatch(question.trim()) &&
        !RegExp("[\"'“”‘’「」『』<>：:\\r\\n]|不要|引用|示例|历史").hasMatch(question);
    if (window == null && !duplicates) return false;
    final revision = _draftRevision;
    final expectedThread = thread;
    await run(() async {
      plan = null;
      selected.clear();
      _pickedCancellationPlan = null;
      _calendarReview = null;
      _setAgentPhase('reading');
      final state = await client!.request('assistant_state', {});
      if (!_current || !widget.active || revision != _draftRevision) return;
      if (expectedThread != state['current']) {
        load(state);
        error = '对话已切换，请在当前对话重新询问。';
        return;
      }
      final mentionsBoth =
          question.contains('下周') &&
          (question.contains('这周') || question.contains('本周'));
      final effective =
          window ??
          (mentionsBoth
              ? _relativeCalendarWindow('这周和下周', now)!
              : previous.window);
      final items =
          app
              .exportItems()
              .where((item) => _inCalendarWindow(item, effective))
              .toList();
      final query = _CalendarQueryContext(effective, items);
      final review = _reviewCalendarQuery(
        query,
        question,
        jsonEncode(app.data),
      );
      _calendarQuery = query;
      _calendarReview = review;
      draft.clear();
      messages.add({'role': 'user', 'text': question});
      final conflicts = _calendarConflictCount(items);
      messages.add({
        'role': 'assistant',
        'text':
            review.duplicates != null
                ? '找到 ${review.duplicates!.length} 组需要核对的日程。'
                : '这段时间有 ${items.length} 项安排，${conflicts == 0 ? '没有定时日程冲突' : '有 $conflicts 对定时日程重叠'}。',
      });
    });
    return true;
  }

  Widget _calendarReviewCard(_CalendarReview review) {
    final query = review.query;
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '${ymd(query.window.first)} 至 ${ymd(query.window.last)}',
              style: Theme.of(context).textTheme.titleSmall,
            ),
            if (review.duplicates case final groups?) ...[
              if (groups.isEmpty) const Text('这段时间没有发现需要核对的重复记录。'),
              if (groups.isNotEmpty)
                const Text('同名同时间的记录可能来自不同日历。请核对来源，原记录已保留。'),
              for (final group in groups) ...[
                const Divider(),
                for (final entry in group.records)
                  Text(
                    '${entry.title} · ${entry.timeLabel}\n来源：${entry.sources.join('、')}',
                  ),
              ],
            ] else ...[
              if (query.items.isEmpty) const Text('这段时间没有安排。'),
              for (final item in query.items.take(60))
                Padding(
                  padding: const EdgeInsets.only(top: 6),
                  child: Text(
                    '${describeItem(item)}\n来源：${_calendarItemOrigin(item)}',
                  ),
                ),
              if (query.items.length > 60)
                Text('显示前 60 项，共 ${query.items.length} 项。'),
              if (review.cancellation &&
                  query.items.length <= 60 &&
                  query.items.any(_eligibleCalendarCancellation))
                TextButton(
                  onPressed:
                      busy ? null : () => _chooseCalendarCancellations(review),
                  child: const Text('选择要取消的本机日程'),
                ),
            ],
          ],
        ),
      ),
    );
  }

  Obj? _calendarRecord(Obj item) {
    final uid = item['uid'] as String;
    if (uid.length < 2) return null;
    final id = int.tryParse(uid.substring(1));
    return id == null ? null : app.byId(id);
  }

  String _calendarItemOrigin(Obj item) {
    final record = _calendarRecord(item);
    if (record?['device_uid'] != null) return '手机日历关联';
    if (app.profileKey != _localProfile || record?['cloudId'] != null)
      return '当前账号日历';
    return '本机日历';
  }

  bool _eligibleCalendarCancellation(Obj item) {
    final record = _calendarRecord(item);
    return item['type'] == 'event' &&
        record != null &&
        app._canCancelFromCalendarReview(record);
  }

  Future<void> _chooseCalendarCancellations(_CalendarReview review) async {
    if (!_current ||
        busy ||
        !identical(_calendarReview, review) ||
        !review.cancellation ||
        plan != null)
      return;
    bool current() =>
        _current &&
        widget.active &&
        identical(_calendarReview, review) &&
        review.snapshot == jsonEncode(app.data);
    if (!current()) {
      setState(() {
        _calendarReview = null;
        error = '日历已变化，请重新查询后选择。';
      });
      return;
    }
    final options =
        review.query.items.where(_eligibleCalendarCancellation).toList();
    final picked = <String>{};
    final ids = await _workspaceDialog<Set<String>>(
      context: context,
      builder:
          (ctx) => StatefulBuilder(
            builder:
                (ctx, change) => AlertDialog(
                  title: const Text('要取消哪些日程？'),
                  scrollable: true,
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (final item in options)
                        CheckboxListTile(
                          value: picked.contains(item['uid']),
                          title: Text(describeItem(item)),
                          subtitle: const Text('来源：本机日历'),
                          onChanged:
                              (checked) => change(() {
                                if (checked == true) {
                                  picked.add(item['uid']);
                                } else {
                                  picked.remove(item['uid']);
                                }
                              }),
                        ),
                    ],
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('返回'),
                    ),
                    FilledButton(
                      onPressed:
                          picked.isEmpty
                              ? null
                              : () =>
                                  Navigator.pop(ctx, Set<String>.of(picked)),
                      child: const Text('核对已选日程'),
                    ),
                  ],
                ),
          ),
    );
    if (!_current || ids == null || ids.isEmpty) return;
    if (!current()) {
      setState(() => error = '日历已变化，请重新查询后选择。');
      return;
    }
    final rows = <Obj>[];
    for (final item in options) {
      if (ids.contains(item['uid'])) {
        rows.add({
          'id': rows.length,
          'kind': 'delete',
          'before': item,
          'after': null,
        });
      }
    }
    final answer = <String, dynamic>{
      'rows': rows,
      'editable': [for (final row in rows) row['id']],
      'conflicts': [],
      '_receipt': _CalendarReceipt('not_written', rows.length),
    };
    setState(() {
      _pickedCancellationPlan = answer;
      plan = answer;
      baseline = review.snapshot;
      _calendarReview = null;
      selected
        ..clear()
        ..addAll(rows.map((row) => row['id'] as int));
      error = '';
    });
    bottom();
    await apply(answer);
  }
}

extension _CalendarCancellation on PaceState {
  bool _canCancelFromCalendarReview(Obj item) =>
      profileKey == _localProfile &&
      item['cloudId'] == null &&
      item['device_uid'] == null &&
      item['series'] == null &&
      item['task'] != true &&
      item['all_day'] != true &&
      item['d'] != null;
}

int _calendarConflictCount(List<Obj> items) {
  final timed = [
    for (final item in items)
      if (item['type'] == 'event' && item['all_day'] != true)
        (
          start: assistantMinute(item['start']),
          end: assistantMinute(item['end']),
        ),
  ]..sort((a, b) => a.start.compareTo(b.start));
  var count = 0;
  for (var i = 0; i < timed.length; i++) {
    for (
      var j = i + 1;
      j < timed.length && timed[j].start < timed[i].end;
      j++
    ) {
      count++;
    }
  }
  return count;
}
