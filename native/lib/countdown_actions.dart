part of 'main.dart';

final _countdownDate = RegExp(
  r'(?<!\d)(?:(\d{4})\s*[-/.年]|(明年|今年|去年))?\s*(\d{1,2})\s*[-/.月]\s*(\d{1,2})(?!\d)\s*[日号]?|今天|明天|后天|昨天',
);

String _countdownName(String value) =>
    value
        .replaceAll(RegExp(r'[「」“”"《》]'), '')
        .replaceAll(RegExp(r'^[\s，,：:、]+|[\s，,：:、。？！!?]+$'), '')
        .trim();

extension CountdownActions on PaceState {
  int _targetDay(RegExpMatch match) {
    final delta = const {'今天': 0, '明天': 1, '后天': 2, '昨天': -1}[match[0]];
    if (delta != null) return today + delta;
    final month = int.parse(match[3]!), day = int.parse(match[4]!);
    var year =
        match[1] == null
            ? yr(today) + (const {'去年': -1, '明年': 1}[match[2]] ?? 0)
            : int.parse(match[1]!);
    if (match[1] == null &&
        match[2] == null &&
        num(year, month - 1, day) < today)
      year++;
    final target = num(year, month - 1, day);
    if (year < 1900 ||
        year > 2100 ||
        yr(target) != year ||
        mo(target) != month - 1 ||
        dt(target) != day) {
      throw const FormatException('日期无效，请指定 1900 至 2100 年内的完整日期。');
    }
    return target;
  }

  String _countdownSummary(Obj item) =>
      '${item['title']} · ${ymd(item['day'])} · ${_countdownLabel(item['day'])}';

  LocalAction? countdownAction(String text) {
    final distance = RegExp(
      r'^(?:请问|请|帮我查一下)?(?:距离|距|离|到)\s*(.+?)\s*(?:还剩|还有|还差|过去了|已经过了)(?:多少天|几天|多久|多长时间)[？?。]?$',
    );
    final question =
        distance.firstMatch(text) ??
        RegExp(r'^(.+?)(?:还剩|还有)(?:几天|多少天|多久)[？?。]?$').firstMatch(text);
    // Generic questions belong to the calendar assistant unless the whole
    // target is a date or exactly one local countdown/deadline matches it.
    if (!text.contains('倒数日') && !text.contains('倒计时')) {
      if (question == null) return null;
      final name = _countdownName(question[1]!);
      final date = _countdownDate.firstMatch(name);
      if (date != null && date.start == 0 && date.end == name.length) {
        final day = _targetDay(date);
        return LocalAction('${ymd(day)} · ${_countdownLabel(day)}');
      }
      final manual = countdowns.where((e) => e['title'] == name).toList();
      final records = data.where((e) => e['t'] == name).toList();
      if (manual.length + records.length != 1) return null;
      if (manual.isNotEmpty)
        return LocalAction(_countdownSummary(manual.single));
      final task = records.single;
      if (task['task'] != true ||
          task['done'] == true ||
          (task['due'] ?? 0) == 0)
        return null;
      return LocalAction(
        '任务 · $name · ${dueText(task)} · ${deadlineLabel(task)}',
      );
    }
    final dates = _countdownDate.allMatches(text).toList();
    if (dates.length > 1 || RegExp(r'\d[:：]\d|[早晚上下]午?\d+点').hasMatch(text)) {
      return const LocalAction('倒数日只记录一个日期。请一次指定一天，定时活动请另建日程。');
    }
    final target = dates.isEmpty ? null : _targetDay(dates.single);
    final input = text
        .replaceAll('倒计时', '倒数日')
        .replaceFirst(RegExp(r'^(?:请|麻烦|帮我|给我|替我|为我|想要|我想|一下|\s)+'), '');
    final create = RegExp(r'^(?:创建|新建|新增|添加|设置|设立|建|加|设|记录|记下)(?:一个|个|一条)?\s*');
    final delete = RegExp(r'^(?:删除|删掉|移除)\s*');
    final change = RegExp(
      r'(?:的?目标日期|的?日期|的?时间)?(?:修改为|改为|改成|改到|调整到|改至|设为|推迟到|提前到|改名为|重命名为)',
    );
    final editing = change.hasMatch(input) && !create.hasMatch(input);
    final adding = create.hasMatch(input), removing = delete.hasMatch(input);
    final writing = adding || removing || editing;
    if (writing &&
        (question != null ||
            RegExp(r'不要|取消|暂定|不确定|先别|[？?；;\n]|并且|然后').hasMatch(input))) {
      return const LocalAction('没有写入。请一次明确指定一个倒数日操作。');
    }
    if (!writing && question != null && target != null) {
      return LocalAction('${ymd(target)} · ${_countdownLabel(target)}');
    }
    if (RegExp(
      r'(?:查看|查询|列出|显示|所有|全部|已完成|未完成|^)(?:任务(?:的)?倒数日|截止任务|任务截止)',
    ).hasMatch(input)) {
      if (writing) return const LocalAction('任务倒数日随原任务截止时间更新，请在任务详情中编辑。');
      final tasks = deadlines(completed: input.contains('已完成'));
      return LocalAction(
        tasks.isEmpty
            ? '没有匹配的截止任务。'
            : tasks
                .map(
                  (e) => "任务 · ${e['t']} · ${dueText(e)} · ${deadlineLabel(e)}",
                )
                .join('\n'),
      );
    }
    final clean = input
        .replaceFirst(create, '')
        .replaceFirst(delete, '')
        .replaceFirst(
          RegExp(r'^(?:把|将|修改|更新|调整|查询|查看|列出|显示|看看|查一下|查|所有|全部|我的)+'),
          '',
        )
        .replaceAll(RegExp(r'的?倒数日'), '');
    final parts = clean.split(change);
    if (parts.length > 2 || (editing && removing))
      return const LocalAction('请一次只修改一个倒数日。');
    var name = _countdownName(
      parts.first
          .replaceAll(_countdownDate, '')
          .replaceFirst(
            RegExp(r'^[\s，,：:]*(?:名称|标题|名字)?(?:是|为|叫|名叫|名为|的)?'),
            '',
          )
          .replaceFirst(
            RegExp(r'[,，\s]*(?:目标)?(?:日期|时间)?(?:为|是|在|定在|设在|到)?[，,\s]*$'),
            '',
          ),
    );
    if (!writing && question != null)
      name = _countdownName(question[1]!.replaceAll(RegExp('的?倒数日'), ''));
    if (!writing &&
        (name.isEmpty ||
            RegExp(r'^(?:列表|有哪些|所有|全部|还有哪些|有什么)$').hasMatch(name))) {
      final items = _orderedCountdowns.where(
        (e) => target == null || e['day'] == target,
      );
      return LocalAction(
        items.isEmpty ? '没有匹配的倒数日。' : items.map(_countdownSummary).join('\n'),
      );
    }
    if (name.isEmpty || name.length > 40 || RegExp(r'[，,；;]').hasMatch(name)) {
      return const LocalAction('请给出一个完整名称，例如「新建倒数日 旅行 2027-01-01」。');
    }
    final matches = countdowns.where((e) => e['title'] == name).toList();
    if (matches.length > 1)
      return LocalAction('有多个同名倒数日「$name」，请在倒数日页核对日期后操作。');
    final found = matches.firstOrNull;
    if (!writing) {
      if (found != null) return LocalAction(_countdownSummary(found));
      return LocalAction('未找到唯一的倒数日「$name」。可直接问「距离 2027-01-01 还有多久」。');
    }
    if (adding && found != null)
      return LocalAction('已有同名倒数日，未重复创建。${_countdownSummary(found)}');
    if (!adding && found == null) return LocalAction('未找到倒数日「$name」，未写入。');
    if (removing && target != null && target != found!['day'])
      return const LocalAction('删除日期与原记录不符，未写入。');
    final rename = editing && RegExp('改名为|重命名为').hasMatch(input);
    if (!removing && !rename && target == null)
      return const LocalAction('请补充目标日期，例如 2027 年 1 月 1 日。');
    final newName = rename ? _countdownName(parts.last) : name;
    if (newName.isEmpty ||
        newName.length > 40 ||
        (rename &&
            (target != null || countdowns.any((e) => e['title'] == newName)))) {
      return const LocalAction('请提供未重复的新名称，长度为 1 至 40 个字符。');
    }
    return _saveCountdown(
      newName: newName,
      found: found,
      target: target,
      removing: removing,
    );
  }

  LocalAction _saveCountdown({
    required String newName,
    Obj? found,
    int? target,
    bool removing = false,
  }) {
    final adding = found == null, editing = !adding && !removing;
    if (newName.trim().isEmpty ||
        newName.length > 40 ||
        newName.contains('\n') ||
        (adding && (target == null || removing))) {
      return const LocalAction('请核对倒数日名称和目标日期。');
    }
    if (!removing &&
        countdowns.any(
          (e) => e != found && _key(e['title']) == _key(newName),
        )) {
      return const LocalAction('已有同名倒数日，未重复写入。');
    }
    if (found != null &&
        (found['id'] is! int ||
            found['id'] <= 0 ||
            countdowns.where((e) => e['id'] == found['id']).length != 1)) {
      return const LocalAction('倒数日编号冲突，请先核对。');
    }
    final old = countdowns, oldSeq = seq;
    final next = List<Obj>.of(old);
    final updated = <String, dynamic>{
      ...?found,
      'title': newName,
      'day': target ?? found?['day'],
    };
    if (adding) {
      updated['id'] =
          [seq, for (final c in old) c['id'] as int? ?? 0].reduce(math.max) + 1;
      next.add(updated);
    } else if (removing) {
      next.remove(found);
    } else {
      if (newName == found['title'] && found['day'] == updated['day'])
        return const LocalAction('日期未变化，无需保存。');
      next[next.indexOf(found)] = updated;
    }
    final verb =
        adding
            ? '新增'
            : removing
            ? '删除'
            : '修改';
    final info =
        removing ? _countdownSummary(found!) : _countdownSummary(updated);
    return localWrite(
      preview:
          '${verb}倒数日\n${editing ? "${_countdownSummary(found)}\n→ " : ""}$info',
      receipt: '已${verb}倒数日 · $info',
      operation: {
        'entity': 'countdown',
        'action':
            adding
                ? 'create'
                : removing
                ? 'delete'
                : 'edit',
        'ids': [updated['id']],
      },
      deleting: removing,
      read: () => [seq, countdowns],
      apply: () {
        countdowns = next;
        if (adding) seq = updated['id'];
      },
      rollback: () {
        countdowns = old;
        seq = oldSeq;
      },
    );
  }
}
