part of 'main.dart';

// Android retains opaque notification handles until Flutter is ready. Pull
// them on cold start, on resume and when a singleTop activity gets a new
// intent. Never dismiss an editor, assistant review or permission dialog.
typedef _ReminderScope = (String?, Object?, Object?, int);

class _ReminderTaps {
  _ReminderTaps(this.app) {
    _reminderChannel.setMethodCallHandler((call) async {
      if (call.method != 'openReady') throw MissingPluginException();
      wake();
    });
    wake();
  }

  final PaceState app;
  bool waiting = false, scheduled = false, busy = false;
  (_ReminderScope, Obj)? deferred;

  _ReminderScope get scope => (
    app._reminderGeneration,
    app.cloudBinding?['origin'],
    app.cloudBinding?['username'],
    app._identityEpoch,
  );

  void dispose() => _reminderChannel.setMethodCallHandler(null);

  void wake() {
    waiting = true;
    schedule();
  }

  void schedule() {
    if (scheduled || busy || !waiting || !app.mounted) return;
    scheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      scheduled = false;
      if (app.mounted && ready) unawaited(drain());
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  bool get ready =>
      app.mounted &&
      WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed &&
      ModalRoute.isCurrentOf(app.context) == true;

  Future<void> drain() async {
    if (busy) return;
    busy = true;
    try {
      while (waiting && ready) {
        waiting = false;
        await app.saving;
        if (!ready) {
          waiting = true;
          return;
        }
        final (atPull, result) =
            deferred ?? (scope, await _reminderRequest('takeOpen'));
        deferred = null;
        if (!app.mounted) return;
        final state = result['state'];
        if (!const {'ignored', 'open', 'expired'}.contains(state)) continue;
        // Check the next queued tap only after this detail sheet closes.
        waiting = true;
        if (state == 'ignored') continue;
        if (!ready) {
          deferred = (atPull, result);
          return;
        }
        final item =
            app._writeBlocked ||
                    scope != atPull ||
                    result['generation'] != app._reminderGeneration
                ? null
                : resolve(result);
        if (item == null) {
          app.toast('这条提醒已失效，请在日历中核对。');
          continue;
        }
        app.detail(item);
        return;
      }
    } finally {
      busy = false;
      if (waiting && ready) schedule();
    }
  }

  // Never look up by title, list position or date alone. The committed
  // snapshot may have changed again while the native reply was in flight.
  Obj? resolve(Obj message) {
    final id = message['id'],
        lead = message['lead'],
        minute = message['minute'];
    final target = message['target'];
    if (message['state'] != 'open' ||
        id is! int ||
        id <= 0 ||
        lead is! int ||
        lead < 1 ||
        lead > 40320 ||
        target is! int ||
        minute is! int)
      return null;
    final delta = app.currentTime.millisecondsSinceEpoch - target;
    if (delta < -lead * 60000 || delta > 300000) return null;
    final matches = app.data.where((row) => row['id'] == id);
    if (matches.length != 1) return null;
    final item = matches.single;
    if (item['id'] is! int ||
        item['rem'] is! int ||
        item['rem'] != lead ||
        item['done'] == true)
      return null;
    final d = item['d'], start = item['s'];
    return switch (message['kind']) {
      'due'
          when item['task'] == true &&
              item['due'] is int &&
              item['due'] != 0 &&
              item['due'] == minute =>
        item,
      'start'
          when d is int &&
              start is int &&
              !isAllDay(item) &&
              d * 1440 + start == minute =>
        item,
      _ => null,
    };
  }
}
