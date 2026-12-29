part of 'main.dart';

const _desktopWidgetChannel = MethodChannel('pace/desktop_widgets');

class _DesktopWidgets {
  _DesktopWidgets(this.app, Obj initial) {
    committed = initial;
    _desktopWidgetChannel.setMethodCallHandler((call) async {
      switch (call.method) {
        case 'openReady':
          wake();
        case 'windowsActive' when Platform.isWindows:
          hasWindows = call.arguments == true;
          if (hasWindows) app._cloud.resume();
        default:
          throw MissingPluginException();
      }
    });
    if (Platform.isWindows) {
      unawaited(invoke('configure', '${app.widget.store!.path}.widgets.ini'));
    }
    if (!unlocked) unawaited(clear());
    wake();
  }

  final PaceState app;
  late Obj committed;
  bool initialized = false;
  bool suspended = false;
  bool hasWindows = false;
  bool waiting = false, scheduled = false, busy = false, disposed = false;
  Obj? deferred;
  _WorkspacePreferences preferences = const _WorkspacePreferences();

  void setPreferences(_WorkspacePreferences next) {
    final changed =
        preferences.style != next.style ||
        preferences.followSystem != next.followSystem;
    preferences = next;
    if (changed && initialized) publish();
  }

  String get scope => sha256
      .convert(
        utf8.encode(jsonEncode([app.assistantScope, app._reminderGeneration])),
      )
      .toString();

  bool get unlocked =>
      !disposed && !suspended && !app._writeBlocked && !app._assistantLocked;

  Future<Object?> invoke(String operation, [Object? value]) async {
    try {
      return await _desktopWidgetChannel.invokeMethod<Object>(operation, value);
    } on MissingPluginException {
      return null;
    } on PlatformException {
      return operation == 'clear' ? false : null;
    }
  }

  void update(String raw) {
    committed = jsonDecode(raw) as Obj;
    publish();
  }

  void publish() {
    if (!initialized) return;
    if (!unlocked) {
      unawaited(clear());
      return;
    }
    final snapshot = DesktopWidgetSnapshot(
      scope: scope,
      time: app.currentTime,
      rows: (committed['data'] as List).cast<Obj>(),
      manualCountdowns: (committed['countdowns'] as List? ?? const [])
          .cast<Obj>(),
      theme: preferences.style.name,
      followSystem: preferences.followSystem,
    );
    unawaited(invoke('publish', snapshot.encode()));
  }

  Future<Object?> clear() => invoke('clear');

  Future<Object?> suspend() {
    suspended = true;
    return clear();
  }

  void resume() {
    suspended = false;
    publish();
  }

  void dispose() {
    disposed = true;
    _desktopWidgetChannel.setMethodCallHandler(null);
  }

  void wake() {
    waiting = true;
    schedule();
  }

  bool get ready =>
      !disposed &&
      initialized &&
      app.mounted &&
      (Platform.isWindows ||
          WidgetsBinding.instance.lifecycleState ==
              AppLifecycleState.resumed) &&
      ModalRoute.isCurrentOf(app.context) == true;

  void schedule() {
    if (scheduled || busy || !waiting || disposed) return;
    scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      scheduled = false;
      if (ready && waiting) unawaited(drain());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  Future<void> drain() async {
    busy = true;
    try {
      while (waiting && ready) {
        waiting = false;
        await app.saving;
        if (!ready) {
          waiting = true;
          return;
        }
        final reply = deferred ?? await invoke('takeOpen');
        deferred = null;
        if (disposed || !app.mounted || reply is! Map) return;
        final target = Obj.from(reply);
        waiting = true;
        if (!ready) {
          deferred = target;
          return;
        }
        final kind = target['kind'], id = target['id'];
        final page = switch (kind) {
          'agenda' || 'agenda-grid' => 0,
          'tasks' => 8,
          'deadlines' || 'countdowns' => 6,
          _ => null,
        };
        if (!unlocked || target['scope'] != scope || page == null) {
          app.toast('桌面小组件入口已失效，请刷新后重试。');
          continue;
        }
        if (id == null) {
          if (kind == 'agenda-grid') {
            _openAgendaGrid();
          } else {
            app.showPage(page, taskDeadlines: kind == 'deadlines');
          }
          continue;
        }
        if (kind == 'countdowns') {
          final originals = app.countdowns.where((row) => row['id'] == id);
          final saved = (committed['countdowns'] as List? ?? const [])
              .cast<Obj>()
              .where((row) => row['id'] == id);
          if (id is! int ||
              originals.length != 1 ||
              saved.length != 1 ||
              !sameSyncValue(originals.single, saved.single)) {
            app.toast('桌面小组件中的事项已失效。');
            continue;
          }
          app.showPage(page);
          unawaited(app._editCountdown(originals.single));
          return;
        }
        final originals = app.data.where((row) => row['id'] == id);
        final saved = (committed['data'] as List).cast<Obj>().where(
          (row) => row['id'] == id,
        );
        if (id is! int ||
            originals.length != 1 ||
            saved.length != 1 ||
            !sameSyncValue(originals.single, saved.single) ||
            !_matchesKind(originals.single, kind)) {
          app.toast('桌面小组件中的事项已失效。');
          continue;
        }
        final original = originals.single;
        if (kind == 'agenda-grid') {
          _openAgendaGrid();
        } else {
          app.showPage(kind == 'agenda' ? 0 : 8);
        }
        app.detail(original);
        return;
      }
    } finally {
      busy = false;
      if (waiting && ready) schedule();
    }
  }

  void _openAgendaGrid() {
    app._rollingAnchor = null;
    app.go(5, app.today);
  }

  bool _matchesKind(Obj row, Object? kind) {
    if (kind == 'agenda' || kind == 'agenda-grid') {
      final time = app.currentTime;
      final day = num(time.year, time.month - 1, time.day);
      if (row['task'] == true || row['d'] is! int) return false;
      if (kind == 'agenda-grid') {
        return (row['d'] as int) <= day + 5 && lastDay(row) >= day - 1;
      }
      return lastDay(row) >= day;
    }
    return row['task'] == true &&
        row['done'] != true &&
        (kind != 'deadlines' || row['due'] is int && row['due'] != 0);
  }
}

extension _DesktopWidgetMenu on PaceState {
  Widget desktopWidgetMenu() => PopupMenuButton<String>(
    tooltip: '桌面小组件',
    onSelected: (kind) async {
      final opened = await _desktopWidgets?.invoke(
        kind == 'exit' ? 'exit' : 'add',
        kind,
      );
      if (mounted && opened != true && kind != 'exit') {
        toast('桌面小组件无法打开，请重试。');
      }
    },
    itemBuilder: (context) => const [
      PopupMenuItem(value: 'agenda', child: Text('添加今日日程')),
      PopupMenuItem(value: 'agenda-grid', child: Text('添加日程视图')),
      PopupMenuItem(value: 'tasks', child: Text('添加待办清单')),
      PopupMenuItem(value: 'deadlines', child: Text('添加截止日期小组件')),
      PopupMenuItem(value: 'countdowns', child: Text('添加倒数日小组件')),
      PopupMenuItem(value: 'exit', child: Text('退出步调')),
    ],
    child: const Padding(
      padding: EdgeInsets.symmetric(horizontal: 12, vertical: 11),
      child: Row(
        children: [
          Icon(Icons.widgets_outlined, size: 19),
          SizedBox(width: 12),
          Expanded(child: Text('桌面小组件')),
        ],
      ),
    ),
  );
}
