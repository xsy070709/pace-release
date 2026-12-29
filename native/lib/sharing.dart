part of 'main.dart';

typedef SharedLink = ({String uid, String? calendarId});

String? _calendarId(Object? raw) =>
    raw is String && RegExp(r'^[a-f0-9]{32}$').hasMatch(raw) ? raw : null;

// One explicit publication at a time. A local task and its scheduled slot
// have different keys. Only a verified mapping survives the dialog.
class SharedDraft {
  SharedDraft(this.item, this.link, {this.linkCalendar});
  SharedDraft.fromLink(Obj item, SharedLink? stored)
    : this(item, stored?.uid, linkCalendar: stored?.calendarId);

  final Obj item;
  final String? link;
  final String? linkCalendar;
  String? calendarId;
  String? _revision;
  bool get bound =>
      calendarId != null && linkCalendar == calendarId && link != null;
  Obj? target;
  Obj? plan;
  List<Obj> candidates = [];
  String? choiceRevision;
  bool get needsChoice => choiceRevision != null;
  bool get canAdd => !candidates.any((e) => _sameSlot(e, item));

  static bool _sameSlot(Obj a, Obj b) =>
      a['title'].trim() == b['title'].trim() &&
      a['start'] == b['start'] &&
      a['end'] == b['end'];

  static bool _matches(Obj a, Obj b) =>
      _sameSlot(a, b) &&
      (a['type'] ?? 'event') == (b['type'] ?? 'event') &&
      a['all_day'] == false &&
      b['all_day'] == false &&
      a['completed'] == b['completed'] &&
      a.containsKey('reminder_minutes') == b.containsKey('reminder_minutes') &&
      a['reminder_minutes'] == b['reminder_minutes'];

  // A matching title alone never identifies an event. Legacy records and
  // missing links require a separate choice, then the normal confirmation.
  bool resolve(Obj state, {String? selected, bool separate = false}) {
    final events = List<Obj>.from(state['events']);
    final revision = state['revision'] as String;
    final scope = _calendarId(state['calendar_id']);
    plan = null;
    _revision = null;
    final choosing = selected != null || separate;
    if (choosing &&
        (choiceRevision != revision ||
            calendarId != scope ||
            (separate && selected != null))) {
      throw const FormatException('共享日历已变化，请重新预览');
    }
    calendarId = scope;
    final uid =
        choosing
            ? selected
            : bound
            ? link
            : null;
    final found = events.where((e) => e['uid'] == uid);
    if (found.length > 1) throw const FormatException('共享标识重复，请先核对日历');
    target = uid == null ? null : found.firstOrNull;
    bool eligible(Obj e) =>
        e['all_day'] == false && (e['type'] ?? 'event') == item['type'];
    if (target != null && !eligible(target!)) {
      throw const FormatException('原记录类型已变化或为全天，请先核对日历');
    }
    if (selected != null &&
        (target == null ||
            !candidates.any(
              (e) => e['uid'] == selected && _matches(e, target!),
            ))) {
      throw const FormatException('所选记录已变化，请重新预览');
    }
    candidates =
        events
            .where(
              (e) => eligible(e) && e['title'].trim() == item['title'].trim(),
            )
            .toList();
    if (!choosing &&
        target == null &&
        (link != null || candidates.isNotEmpty)) {
      choiceRevision = revision;
      return false;
    }
    if (events.any((e) => e['uid'] != target?['uid'] && _sameSlot(e, item))) {
      throw const FormatException('已有其他同名同时段记录，请读取共享日历核对');
    }
    choiceRevision = null;
    _revision = revision;
    return true;
  }

  Future<Obj> preview(PaceGateway api, String revision, Obj change) async {
    if (needsChoice || revision != _revision)
      throw const FormatException('请先核对原件');
    plan = null;
    final p = await api.request('preview_changes', {
      'revision': revision,
      'changes': [
        {
          ...change,
          'action': target == null ? 'add' : 'move',
          if (target != null) 'uid': target!['uid'],
          'source': '步调',
        },
      ],
    });
    final row = List<Obj>.from(p['rows']).single;
    final Obj after = row['after'];
    final editable = List<int>.from(p['editable']);
    final same = row['kind'] == 'same';
    final validChoice =
        same
            ? editable.isEmpty
            : editable.length == 1 && editable.first == row['id'];
    final validTarget =
        target == null
            ? row['kind'] == 'add' && row['before'] == null
            : (same || row['kind'] == 'move') &&
                after['uid'] == target!['uid'] &&
                row['before']?['uid'] == target!['uid'] &&
                _matches(row['before'], target!) &&
                (!same || _matches(after, target!));
    if (p['revision'] != revision ||
        after['uid'] is! String ||
        (after['uid'] as String).isEmpty ||
        !_matches(after, item) ||
        !validChoice ||
        !validTarget) {
      throw const FormatException('共享预览和所选记录不符，请重新读取');
    }
    plan = p;
    return p;
  }

  Future<String> confirm(
    PaceGateway api, {
    bool linkOnly = false,
    VoidCallback? checkLocal,
  }) async {
    final p = plan;
    if (p == null) throw const FormatException('请重新预览');
    plan = null;
    final Obj row = p['rows'].single;
    final Obj after = row['after'];
    final uid = after['uid'] as String;
    if (linkOnly != (row['kind'] == 'same')) {
      throw const FormatException('请核对变更类型');
    }
    if (!linkOnly) {
      final current = await api.request('list_items', {});
      final original = List<Obj>.from(
        current['events'],
      ).where((e) => e['uid'] == uid);
      if (_calendarId(current['calendar_id']) != calendarId ||
          current['revision'] != _revision ||
          (target == null
              ? original.isNotEmpty
              : original.length != 1 || !_matches(original.single, target!))) {
        throw const FormatException('目标日历或内容已变化，请重新选择原件');
      }
      checkLocal?.call();
      final answer = await api.request('commit_changes', {
        'ticket': p['ticket'],
        'revision': p['revision'],
        'ids': [row['id']],
      });
      final results = List<Obj>.from(answer['results']);
      if (results.length != 1 ||
          results.first['status'] != 'applied' ||
          results.first['uid'] != uid ||
          results.first['id'] != row['id']) {
        throw const FormatException('写入结果不确定，请先读取共享日历核对，勿重复提交');
      }
    }
    checkLocal?.call();
    final state = await api.request('list_items', {});
    final found = List<Obj>.from(state['events']).where((e) => e['uid'] == uid);
    if (_calendarId(state['calendar_id']) != calendarId ||
        found.length != 1 ||
        !_matches(found.single, after)) {
      throw const FormatException('读回与预览不符，请先核对共享日历，勿重复提交');
    }
    return uid;
  }
}

extension SharedPublication on PaceState {
  void checkLocalShare(SharedDraft draft) {
    final key = draft.item['uid'];
    final items = exportItems();
    final actual = items.where((e) => e['uid'] == key);
    if (actual.length != 1 ||
        jsonEncode(actual.single) != jsonEncode(draft.item) ||
        sharedLinks[key]?.uid != draft.link ||
        sharedLinks[key]?.calendarId != draft.linkCalendar) {
      throw const FormatException('本机记录已变化，请重新打开共享日历');
    }
    final uid = draft.target?['uid'];
    if (uid != null &&
        sharedLinks.entries.any(
          (e) =>
              e.key != key &&
              e.value.uid == uid &&
              (draft.calendarId == null ||
                  e.value.calendarId == null ||
                  e.value.calendarId == draft.calendarId) &&
              items.any((i) => i['uid'] == e.key),
        )) {
      throw const FormatException('原件已关联其他本机事项，请先核对');
    }
  }

  Future<String> confirmShare(
    PaceGateway api,
    SharedDraft draft, {
    bool linkOnly = false,
  }) async {
    final scope = activeScope;
    void checkScoped() {
      if (!sameScope(scope)) {
        throw const FormatException('账号或工作区已变化，请重新打开共享日历');
      }
      checkLocalShare(draft);
    }

    checkScoped();
    final uid = await draft.confirm(
      api,
      linkOnly: linkOnly,
      checkLocal: checkScoped,
    );
    checkScoped();
    sharedLinks[draft.item['uid']] = (uid: uid, calendarId: draft.calendarId);
    if (!await persistWorkspace(expectedScope: scope)) {
      return '共享记录已核对，但本机关联保存失败。请先读取核对，勿重复提交';
    }
    if (draft.calendarId == null) {
      return '已读回，服务未提供日历标识。下次分享请重新核对原件';
    }
    return linkOnly ? '已关联原记录，共享日历未改动' : '共享日历已写入并读回';
  }
}
