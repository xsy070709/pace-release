part of 'main.dart';

String _when(String s) {
  final n = assistantWallMinute(DateTime.parse(s));
  return '${ymd(minuteDay(n))} ${hm(n % 1440)}';
}

String _allDayRange(Obj item) {
  final last = dayOf(item['end']) - 1;
  return last == dayOf(item['start']) ? ' 全天' : ' 至 ${ymd(last)} 全天';
}

String describeItem(Obj a) =>
    "${a['title']} · ${a['all_day'] == true ? a['start'] : _when(a['start'])}"
    "${a['type'] == 'task'
        ? (a['completed'] == true ? ' 已完成' : ' 截止')
        : a['all_day'] == true
        ? _allDayRange(a)
        : ' – ${_when(a['end'])}'}"
    "${(a['loc'] ?? '') != '' ? ' · ${a['loc']}' : ''}"
    "${(a['remark'] ?? '') != '' ? ' · 说明：${a['remark']}' : ''}"
    "${a['priority'] != null ? ' · 重要性 ${a['priority']}' : ''}"
    "${a.containsKey('reminder_minutes') ? (a['reminder_minutes'] == null ? ' · 不提醒' : ' · 提前 ${a['reminder_minutes']} 分钟') : ''}";

class PaceGateway {
  PaceGateway(this.token, {this.port = 18765});
  final String token;
  final int port;
  Future<Obj> request(String op, Obj body) async {
    if (token.trim().isEmpty) throw const FormatException('请输入电脑端配对码');
    final client =
        HttpClient()
          ..connectionTimeout = const Duration(seconds: 5)
          ..findProxy = (_) => 'DIRECT';
    try {
      final req = await client.postUrl(
        Uri.http('127.0.0.1:$port', '/tools/$op'),
      );
      req.followRedirects = false;
      req.headers.set(
        HttpHeaders.authorizationHeader,
        'Bearer ${token.trim()}',
      );
      req.headers.contentType = ContentType.json;
      final bytes = utf8.encode(jsonEncode(body));
      req.contentLength = bytes.length;
      req.add(bytes);
      final response = await req.close().timeout(const Duration(seconds: 95));
      final result =
          jsonDecode(await response.transform(utf8.decoder).join()) as Obj;
      if (result['error'] != null)
        throw FormatException(result['error'].toString());
      if (response.statusCode != 200) throw const FormatException('请重新读取共享日历');
      return result;
    } finally {
      client.close(force: true);
    }
  }
}

String _itemKey(Obj item) {
  // Equivalent UTC offsets describe one instant. Keep date-only values as dates.
  Object? endpoint(Object? value) {
    if (value is! String || !value.contains('T')) return value;
    return DateTime.tryParse(value)?.microsecondsSinceEpoch ?? value;
  }

  return jsonEncode([
    item['type'],
    item['title'],
    endpoint(item['start']),
    endpoint(item['end']),
  ]);
}

extension Gateway on PaceState {
  List<Obj> exportItems() {
    final items = <Obj>[];
    for (final e in data) {
      final common = {
        'title': e['t'],
        'loc': e['loc'] ?? '',
        'remark': e['remark'] ?? '',
        'priority': e['priority'] ?? 3,
        'all_day': false,
        'reminder_minutes': e['rem'] == 0 ? null : e['rem'],
      };
      if (e['d'] != null)
        items.add({
          ...common,
          'uid': 'e${e['id']}',
          'type': 'event',
          ...scheduleWire(e),
        });
      if (e['task'] == true && (e['due'] ?? 0) != 0)
        items.add({
          ...common,
          'uid': 't${e['id']}',
          'type': 'task',
          'start': assistantUtc(e['due']),
          'end': assistantUtc(e['due']),
          'completed': e['done'] == true,
        });
    }
    return items;
  }

  // This bypass is reserved for the in-app checklist of exact local records.
  // A row or a model response cannot set it.
  Future<void> applyPreview(List<Obj> rows, {
    bool deletionConfirmed = false,
    bool pickedLocalCancellation = false,
  }) {
    if (rows.isEmpty) return Future.value();
    final original = exportItems();
    var next = seq;
    final staged = data.map((e) => Obj.from(e)).toList();
    // Check additions against *all* selected move destinations, even when a
    // provider puts the addition first. Keep the original slots reserved too.
    final destinations = {
      for (final row in rows)
        if (row['kind'] == 'move') _itemKey(row['after'] as Obj),
    };
    final touched = <int>{};
    final occupied = original.map(_itemKey).toSet();
    Obj localTarget(int id) {
      final target = staged.singleWhere((e) => e['id'] == id);
      if (target['device_uid'] != null) {
        throw const FormatException('此事项已关联手机日历，请在日历中单独处理。');
      }
      return target;
    }

    for (final row in rows) {
      if (row['kind'] == 'delete') {
        final before = row['before'];
        if (!deletionConfirmed || before is! Obj) {
          throw const FormatException('请先确认要删除的事项');
        }
        final matches = original.where((e) => e['uid'] == before['uid']);
        if (matches.length != 1 || !mapEquals(matches.single, before)) {
          throw const FormatException('删除对象已变化，请重新预览');
        }
        String name(String title) =>
            title.replaceAll(RegExp(r'\s+'), '').toLowerCase();
        final title = name(before['title']);
        if (!pickedLocalCancellation && data.where((e) => name(e['t']) == title).length != 1) {
          throw const FormatException('有同名事项，请打开日历核对后手动删除');
        }
        final id = int.parse((before['uid'] as String).substring(1));
        if (!touched.add(id)) throw const FormatException('不能重复删除同一事项');
        final target = localTarget(id);
        if (pickedLocalCancellation && !_canCancelFromCalendarReview(target)) {
          throw const FormatException('这项日程需要到原日历单独处理。');
        }
        if (target['series'] != null ||
            (target['task'] == true && target['d'] != null)) {
          throw const FormatException('重复、系列或关联事项请到日历中单独处理');
        }
        staged.remove(target);
        continue;
      }
      final Obj a = row['after'];
      final task = a['type'] == 'task';
      final uid = a['uid'] as String;
      final Obj target;
      if (row['kind'] == 'add') {
        final key = _itemKey(a);
        if (destinations.contains(key) || !occupied.add(key)) {
          throw const FormatException('这条安排已存在，请重新预览');
        }
        target = {
          ...fresh(task: task, schedule: !task),
          'id': ++next,
          'short': String.fromCharCodes((a['title'] as String).runes.take(2)),
        };
        staged.add(target);
      } else if (row['kind'] == 'move' && uid.startsWith(task ? 't' : 'e')) {
        final matches = original.where((e) => e['uid'] == uid);
        if (matches.length != 1 ||
            (row['before'] != null &&
                !mapEquals(matches.single, row['before'] as Obj))) {
          throw const FormatException('原事项已变化，请重新预览');
        }
        final id = int.parse(uid.substring(1));
        if (touched.contains(id)) throw const FormatException('同一事项不能重复修改');
        target = localTarget(id);
        if (target['series'] != null) {
          throw const FormatException('请在日历中选择修改此次或整个系列');
        }
      } else {
        throw const FormatException('原事项已变化，请重新预览');
      }
      if (!touched.add(target['id']))
        throw const FormatException('请分别调整同一任务的计划时间和截止时间');
      if (task) {
        if (a['all_day'] == true || a['start'] != a['end']) {
          throw const FormatException('任务截止时间须为同一时刻');
        }
        final due = assistantMinute(a['start']);
        if (due == 0) throw const FormatException('此时刻为旧版未设截止时间的保留值');
        target['due'] = due;
        target['done'] = a['completed'] ?? false;
      } else {
        final schedule = scheduleFromWire(a);
        target.removeWhere(
          (key, _) => const {'s', 'e', 'all_day', 'endDay'}.contains(key),
        );
        target.addAll(schedule);
      }
      target.addAll({
        't': a['title'],
        'loc': a['loc'] ?? target['loc'],
        'remark': a['remark'] ?? target['remark'],
        'priority': a['priority'] ?? target['priority'],
        'rem': a['reminder_minutes'] ?? 0,
      });
    }
    for (final e in staged.where((e) => touched.contains(e['id']))) {
      if (overflow(e, staged)) throw const FormatException('此时段最多并列两项，未保存');
    }
    return saveAssistantCalendar(staged, next);
  }

  void sharedCalendar({PaceGateway Function(String)? gateway}) {
    final scope = activeScope;
    void checkScope() {
      if (!mounted || !sameScope(scope)) {
        throw const FormatException('账号或工作区已变化，请重新打开共享日历');
      }
    }

    var sharedCode = '';
    String status = '';
    bool busy = false;
    SharedDraft? draft;
    final choices = <int>{};
    // The shared-calendar service currently accepts timed changes only.
    final items = exportItems().where((e) => e['all_day'] != true).toList();
    Obj? item;
    final panel = GlobalKey();
    sheet('共享日历', (update) {
      void reset() {
        draft = null;
        choices.clear();
        status = '';
      }

      Future<void> run(Future<void> Function(PaceGateway) fn) async {
        if (busy) return;
        update(() {
          busy = true;
          status = '正在连接…';
        });
        try {
          checkScope();
          await fn(gateway?.call(sharedCode) ?? PaceGateway(sharedCode));
          checkScope();
        } on FormatException catch (e) {
          reset();
          status = e.message;
        } catch (_) {
          reset();
          status = '请求未确认，请检查电脑服务和配对码，写入前先重新读取。';
        } finally {
          busy = false;
          if (mounted && panel.currentContext?.mounted == true) {
            update(() {});
          }
        }
      }

      Future<void> preview({String? selected, bool separate = false}) async {
        if (busy) return;
        final next =
            selected != null || separate
                ? draft!
                : SharedDraft.fromLink(item!, sharedLinks[item!['uid']]);
        reset();
        await run((api) async {
          final state = await api.request('list_items', {});
          checkScope();
          final change = Obj.from(item!)..removeWhere(
            (k, _) =>
                ['uid', 'loc', 'remark', 'all_day', 'priority'].contains(k),
          );
          draft = next;
          if (!next.resolve(state, selected: selected, separate: separate)) {
            status =
                next.link == null
                    ? '有同名记录，请核对后选择原件。'
                    : '目标日历不同、身份不明或原件已丢失。请先核对当前日历，再选择原件或另存。';
            return;
          }
          checkLocalShare(next);
          final p = await next.preview(api, state['revision'], change);
          checkScope();
          status =
              [
                p['notes'] ?? '',
                if (p['editable'].isEmpty) '已存在相同事项',
                for (final c in p['conflicts'])
                  "冲突 · ${c['titles'].join(' / ')}，重叠 ${c['minutes']} 分钟",
              ].join('\n').trim();
        });
      }

      Future<void> confirm({bool linkOnly = false}) async {
        if (busy) return;
        final pending = draft!;
        reset();
        await run((api) async {
          status = await confirmShare(api, pending, linkOnly: linkOnly);
        });
      }

      final plan = draft?.plan;
      return Column(
        key: panel,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          TextFormField(
            initialValue: sharedCode,
            enabled: !busy,
            obscureText: true,
            decoration: const InputDecoration(labelText: '电脑端配对码'),
            onChanged:
                (s) => update(() {
                  sharedCode = s;
                  reset();
                }),
          ),
          TextButton(
            onPressed:
                busy
                    ? null
                    : () => run((api) async {
                      reset();
                      final state = await api.request('list_items', {});
                      checkScope();
                      status = [
                        '共享日历 · ${state['events'].length} 项',
                        for (final e in state['events']) describeItem(e),
                      ].join('\n');
                    }),
            child: const Text('读取共享日历'),
          ),
          if (items.isNotEmpty) ...[
            DropdownButton<Obj>(
              isExpanded: true,
              value: item,
              hint: const Text('选择本机日程或截止任务'),
              items: [
                for (final e in items)
                  DropdownMenuItem(
                    value: e,
                    child: Text(
                      describeItem(e),
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
              ],
              onChanged:
                  busy
                      ? null
                      : (e) => update(() {
                        reset();
                        item = e;
                      }),
            ),
            TextButton(
              onPressed: item == null || busy ? null : () => preview(),
              child: const Text('预览分享到共享日历'),
            ),
            if (item != null)
              Text(
                '仅分享标题、时间、任务完成状态及提醒。地点、说明和优先级保留在本机。',
                style: TextStyle(
                  color: _workspaceColors.secondary,
                  fontSize: 13,
                ),
              ),
          ],
          if (status.isNotEmpty) SelectableText(status),
          if (draft?.needsChoice == true) ...[
            for (final e in draft!.candidates)
              OutlinedButton(
                onPressed: busy ? null : () => preview(selected: e['uid']),
                child: Text('核对原件 · ${describeItem(e)}'),
              ),
            if (draft!.canAdd)
              TextButton(
                onPressed: busy ? null : () => preview(separate: true),
                child: const Text('预览另存为独立记录'),
              ),
          ],
          if (plan != null)
            for (final r in plan['rows'])
              CheckboxListTile(
                contentPadding: EdgeInsets.zero,
                value: choices.contains(r['id']),
                title: Text(describeItem(r['after'])),
                subtitle: Text(
                  r['before'] != null
                      ? '原安排 · ${describeItem(r['before'])}'
                      : r['kind'] == 'same'
                      ? '已记录'
                      : '新增',
                ),
                onChanged:
                    busy || !plan['editable'].contains(r['id'])
                        ? null
                        : (yes) => update(() {
                          if (yes == true) {
                            choices.add(r['id']);
                          } else {
                            choices.remove(r['id']);
                          }
                        }),
              ),
          if (plan != null &&
              plan['editable'].isEmpty &&
              (!draft!.bound || draft!.link != draft!.target?['uid']))
            OutlinedButton(
              onPressed: busy ? null : () => confirm(linkOnly: true),
              child: const Text('仅关联这条原记录'),
            ),
          if (choices.isNotEmpty)
            FilledButton(
              onPressed: busy ? null : () => confirm(),
              child: const Text('确认写入共享日历'),
            ),
        ],
      );
    });
  }
}
