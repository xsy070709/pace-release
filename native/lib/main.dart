import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride, mapEquals;
import 'package:flutter/material.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart';
import 'package:path_provider/path_provider.dart';
import 'package:file_picker/file_picker.dart';
import 'package:open_filex/open_filex.dart';

import 'cloud_route.dart';
import 'calendar_duplicate_diagnostics.dart';
import 'device_calendar_bridge.dart';
import 'device_dates.dart';
import 'note_attachment_sync.dart';
import 'note_incremental_sync.dart';
import 'schedule_cutover_sync.dart';
import 'schedule_dates.dart';
import 'workspace_incremental_sync.dart';
import 'workspace_sync_bridge.dart';
import 'widget_snapshot.dart';
export 'schedule_dates.dart';

part 'overview.dart';
part 'tablet.dart';
part 'countdown.dart';
part 'countdown_actions.dart';
part 'local_actions.dart';
part 'workspace_tools.dart';
part 'workspace_commands.dart';
part 'workspace_agent.dart';
part 'workspace_turn.dart';
part 'focus.dart';
part 'system_reminders.dart';
part 'reminder_taps.dart';
part 'desktop_widgets.dart';
part 'grid.dart';
part 'calendar.dart';
part 'editor.dart';
part 'record_actions.dart';
part 'pages.dart';
part 'project_groups.dart';
part 'gateway.dart';
part 'calendar_receipt.dart';
part 'assistant_history.dart';
part 'sharing.dart';
part 'assistant.dart';
part 'assistant_calendar_context.dart';
part 'assistant_surfaces.dart';
part 'workspace_palette.dart';
part 'workspace_type.dart';
part 'workspace_preferences.dart';
part 'workspace_settings.dart';
part 'workspace_navigation.dart';
part 'runtime.dart';
part 'models.dart';
part 'cloud.dart';
part 'cloud_account.dart';
part 'cloud_registration.dart';
part 'device_calendar.dart';
part 'calendar_duplicate_review.dart';
part 'calendar_exchange.dart';

typedef Obj = Map<String, dynamic>;
typedef _WorkspaceScope = ({String profile, String scope, int epoch});
const accent = Color(0xff096be6),
    ink = Color(0xff19212e),
    muted = Color(0xff6d7686),
    wash = Color(0xfff4f6fa),
    line = Color(0xffe6eaf2),
    paper = Color(0xffffffff),
    soft = Color(0xffe6f0fd);
const weekdays = ['一', '二', '三', '四', '五', '六', '日'];
Color tone(String c) =>
    const {
      'blueP': Color(0xff1667cd),
      'jade': Color(0xff008772),
      'rose': Color(0xffd34753),
      'amber': Color(0xffbb620f),
      'violet': Color(0xff7855ca),
    }[c] ??
    accent;
int num(int y, int m, int d) =>
    DateTime.utc(y, m + 1, d).difference(epoch).inDays;
int yr(int d) => date(d).year;
int mo(int d) => date(d).month - 1;
int dt(int d) => date(d).day;
int wd(int d) => date(d).weekday - 1;
int week(int d) => d - wd(d);
String md(int d) => '${mo(d) + 1}月${dt(d)}日';
String wk(int d) => '周${weekdays[wd(d)]}';
String pad(int n) => n.toString().padLeft(2, '0');
String hm(int t) => '${pad(t ~/ 60)}:${pad(t % 60)}';
String span(Obj e) {
  if (isAllDay(e)) {
    return lastDay(e) == e['d'] ? '全天' : '全天至 ${ymd(lastDay(e))}';
  }
  final end = e['e'] as int;
  final suffix = end < 1440 ? '' : '${ymd(e['d'] + end ~/ 1440)} ';
  return '${hm(e['s'])}–$suffix${hm(end % 1440)}';
}

String dayStartLabel(Obj e, int day) =>
    isAllDay(e)
        ? '全天'
        : e['d'] < day
        ? '延续'
        : hm(e['s']);
String dayEndLabel(Obj e, int day) =>
    isAllDay(e)
        ? ''
        : endMinute(e) > (day + 1) * 1440
        ? '跨日'
        : hm(endMinute(e) - day * 1440);

Obj emptyCalendar() => {
  'data': <Obj>[],
  'projects': <Obj>[],
  'notes': <String, dynamic>{},
  'seq': 0,
};

Future<Obj> readCalendar(File file) async {
  final source = await file.exists() ? file : File('${file.path}.bak');
  if (!await source.exists()) return emptyCalendar();
  final Obj root = jsonDecode(await source.readAsString());
  if (!root.containsKey('sample') && !root.containsKey('alternate'))
    return root;
  final archive = File('${file.path}.legacy');
  if (!await archive.exists()) await source.copy(archive.path);
  final Obj? personal = root['sample'] == true ? root['alternate'] : root;
  if (personal == null) return emptyCalendar();
  return {...personal}
    ..remove('alternate')
    ..remove('sample');
}

Future<void> main(List<String> args) async {
  WidgetsFlutterBinding.ensureInitialized();
  // path_provider creates the Windows support folder as part of resolving it.
  // Match the company and product names in runner/Runner.rc.
  final roaming = Platform.isWindows ? Platform.environment['APPDATA'] : null;
  final windowsSupport =
      roaming == null ? null : Directory('$roaming\\com.pace\\pace');
  final missingWindowsSupport =
      windowsSupport != null && !windowsSupport.existsSync();
  var dir = await getApplicationSupportDirectory();
  var firstInstall =
      Platform.isAndroid
          ? args.contains('--pace-first-install')
          : missingWindowsSupport &&
              windowsSupport.existsSync() &&
              FileSystemEntity.identicalSync(windowsSupport.path, dir.path);
  if (_cloudTestCertificate.isNotEmpty) {
    const profile = String.fromEnvironment(
      'PACE_CLOUD_TEST_PROFILE',
      defaultValue: 'demo',
    );
    if (!RegExp(r'^[a-zA-Z0-9_-]+$').hasMatch(profile)) {
      throw const FormatException('测试工作区名称无效');
    }
    final testDir = Directory('${dir.path}/cloud-test-$profile');
    if (Platform.isWindows) firstInstall = !await testDir.exists();
    dir = await testDir.create(recursive: true);
  }
  final file = File('${dir.path}/pace-v1.json');
  final calendarWake = Platform.isAndroid && args.contains('--calendar-job');
  final openAssistant = args.contains('--assistant');
  final firstRun =
      firstInstall &&
      !calendarWake &&
      !openAssistant &&
      await _emptyFirstRunDirectory(dir);
  runApp(
    PaceApp(
      initial: await readCalendar(file),
      store: file,
      preferencesFile: File('${dir.path}/workspace-ui.json'),
      assistant:
          _appleHost ? null : LocalAssistantClient('${dir.path}/assistant'),
      openAssistant: openAssistant,
      calendarWake: calendarWake,
      firstRun: firstRun,
    ),
  );
}

Future<bool> _emptyFirstRunDirectory(Directory dir) async {
  try {
    await for (final entry in dir.list(followLinks: false)) {
      final name = entry.path.split(RegExp(r'[/\\]')).last;
      if (name.startsWith('pace-v1.json') ||
          name.startsWith('workspace-ui.json') ||
          name == 'assistant') {
        return false;
      }
    }
    return true;
  } on FileSystemException {
    return false;
  }
}

bool get _appleHost => !_androidHost && (Platform.isIOS || Platform.isMacOS);

bool desktopLayout(BuildContext context) =>
    _androidHost
        ? _tabletWindow(context)
        : (Platform.isWindows || Platform.isMacOS) &&
            MediaQuery.sizeOf(context).width >= 720;

bool shortLandscape(BuildContext context) {
  final size = MediaQuery.sizeOf(context);
  return size.width >= 400 &&
      size.width < 720 &&
      size.height < 430 &&
      size.width > size.height;
}

// Dialog routes live outside the home subtree. Rebuilding the home alone
// leaves a previous account's draft, pairing or confirmation on screen.
WidgetBuilder _guardWorkspaceBuilder(
  BuildContext context,
  WidgetBuilder builder, {
  PaceState? owner,
  bool dialog = false,
}) {
  final state =
      owner ??
      (context is StatefulElement && context.state is PaceState
          ? context.state as PaceState
          : context.findAncestorStateOfType<PaceState>());
  if (state == null) return builder;
  final scope = state.activeScope;
  return (ctx) => ValueListenableBuilder<int>(
    valueListenable: state._scopeChanges,
    builder: (ctx, _, _) {
      if (state.mounted && state.sameScope(scope)) return builder(ctx);
      final close = TextButton(
        onPressed: () => Navigator.pop(ctx),
        child: const Text('关闭'),
      );
      const message = Text('账号或本机内容已变化，请关闭后重新打开。');
      return dialog
          ? AlertDialog(content: message, actions: [close])
          : SafeArea(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [message, close],
            ),
          );
    },
  );
}

Future<T?> _workspaceDialog<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  PaceState? owner,
  bool barrierDismissible = true,
}) => showDialog<T>(
  context: context,
  barrierDismissible: barrierDismissible,
  builder: _guardWorkspaceBuilder(context, builder, owner: owner, dialog: true),
);

Future<T?> showPanel<T>({
  required BuildContext context,
  required WidgetBuilder builder,
  Color? backgroundColor,
  bool isScrollControlled = false,
  ShapeBorder? shape,
  bool? showDragHandle,
}) {
  final guarded = _guardWorkspaceBuilder(context, builder);
  final surface = backgroundColor ?? _WorkspacePalette(context).surface;
  if (desktopLayout(context)) {
    return showDialog<T>(
      context: context,
      builder:
          (ctx) => Dialog(
            backgroundColor: surface,
            clipBehavior: Clip.antiAlias,
            child: SizedBox(width: 560, child: Builder(builder: guarded)),
          ),
    );
  }
  return showModalBottomSheet<T>(
    context: context,
    useSafeArea: true,
    builder: guarded,
    backgroundColor: surface,
    isScrollControlled: isScrollControlled,
    shape: shape,
    showDragHandle: showDragHandle,
  );
}

class PaceApp extends StatefulWidget {
  const PaceApp({
    super.key,
    required this.initial,
    this.store,
    this.preferencesFile,
    this.time,
    this.openAssistant = false,
    this.assistant,
    this.calendarWake = false,
    this.firstRun = false,
  });
  final bool openAssistant;
  final AssistantClient? assistant;
  final bool calendarWake;
  final bool firstRun;
  final Obj initial;
  final File? store;
  final File? preferencesFile;
  final DateTime Function()? time;

  @override
  State<PaceApp> createState() => _PaceAppState();
}

class _PaceAppState extends State<PaceApp> {
  _WorkspacePreferences _preferences = const _WorkspacePreferences();
  final _messenger = GlobalKey<ScaffoldMessengerState>();
  @override
  void initState() {
    super.initState();
    final file = widget.preferencesFile;
    if (file != null) _preferences = _WorkspacePreferences.read(file);
  }

  Future<void> _updatePreferences(_WorkspacePreferences preferences) async {
    setState(() => _preferences = preferences);
    final file = widget.preferencesFile;
    if (file == null) return;
    try {
      final temporary = File('${file.path}.tmp');
      temporary.writeAsStringSync(
        jsonEncode(preferences.toJson()),
        flush: true,
      );
      temporary.renameSync(file.path);
    } on FileSystemException {
      _messenger.currentState?.showSnackBar(
        const SnackBar(content: Text('暂时无法保存本机外观和快捷栏设置')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final effective = _preferences.effective(
      MediaQuery.maybePlatformBrightnessOf(context) ??
          WidgetsBinding.instance.platformDispatcher.platformBrightness,
    );
    final colors = _WorkspacePalette(context, appearance: effective);
    final theme = colors
        .theme(
          ThemeData(
            useMaterial3: true,
            fontFamily: _WorkspaceType.family,
            fontFamilyFallback: _WorkspaceType.fallback,
          ),
        )
        .copyWith(
          scaffoldBackgroundColor: colors.canvas,
          dividerColor: colors.border,
        );
    return _WorkspacePreferencesScope(
      preferences: _preferences,
      update: _updatePreferences,
      child: _AppearanceScope(
        effective: effective,
        child: MaterialApp(
          title: '步调 PACE',
          debugShowCheckedModeBanner: false,
          scaffoldMessengerKey: _messenger,
          locale: const Locale('zh', 'CN'),
          supportedLocales: const [Locale('zh', 'CN')],
          localizationsDelegates: GlobalMaterialLocalizations.delegates,
          theme: theme,
          themeAnimationDuration: Duration.zero,
          home: PaceHome(
            initial: widget.initial,
            store: widget.store,
            time: widget.time,
            openAssistant: widget.openAssistant,
            assistant: widget.assistant,
            calendarWake: widget.calendarWake,
            firstRun: widget.firstRun,
          ),
        ),
      ),
    );
  }
}

class PaceHome extends StatefulWidget {
  const PaceHome({
    super.key,
    required this.initial,
    this.store,
    this.time,
    this.openAssistant = false,
    this.assistant,
    this.calendarWake = false,
    this.firstRun = false,
  });
  final bool openAssistant;
  final bool calendarWake;
  final bool firstRun;
  final AssistantClient? assistant;
  final Obj initial;
  final File? store;
  final DateTime Function()? time;
  @override
  PaceState createState() => PaceState();
}

class PaceState extends State<PaceHome> {
  // Settings is non-editing. Sync may update the workspace behind it, but
  // never while a dialog or another route above it is current.
  Route<void>? _workspaceSettingsRoute;
  bool get _cloudReadRouteOpen =>
      ModalRoute.of(context)?.isCurrent != false ||
      _workspaceSettingsRoute?.isCurrent == true;

  late List<Obj> data, projects;
  late Obj notes, focusData, deviceCalendars;
  final sharedLinks = <String, SharedLink>{};
  Obj? cloudBinding;
  Obj _cloudProfiles = {};
  late final _CloudAccount _cloud = _CloudAccount(this);
  int _workspaceGeneration = 0;
  int _identityEpoch = 0;
  final _scopeChanges = ValueNotifier<int>(0);
  String? _reminderGeneration;
  String? get reminderGeneration => _reminderGeneration;
  String get profileKey => _profileKey(cloudBinding);
  String get assistantScope => assistantScopeId(profileKey);
  int get identityEpoch => _identityEpoch;
  // A retained offline calendar is not authority to open the signed-out
  // account's private assistant. Wait for its device session to be restored.
  bool get _assistantLocked =>
      widget.store != null &&
      profileKey != _localProfile &&
      _cloud.client?.account != profileKey;

  static String _newReminderGeneration() {
    final random = math.Random.secure();
    return List.generate(
      16,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
  }

  // Rotate only at a workspace boundary. Ordinary edits keep the original
  // notification identity, and this local marker never enters syncWorkspace.
  void beginReminderWorkspace() {
    _reminderGeneration = _newReminderGeneration();
  }

  _WorkspaceScope get activeScope => (
    profile: profileKey,
    scope: assistantScope,
    epoch: _identityEpoch,
  );
  bool sameScope(_WorkspaceScope expected) =>
      profileKey == expected.profile &&
      assistantScope == expected.scope &&
      _identityEpoch == expected.epoch;

  void _syncAssistantScope() {
    if (mounted) _scopeChanges.value = _identityEpoch;
    final api = widget.assistant;
    if (api is ScopedAssistantClient) {
      unawaited(api.switchScope(assistantScope, _identityEpoch));
    }
  }

  void _publishPhone(List<Obj> rows, Obj links, int next) {
    setState(() {
      data = rows.map(Obj.from).toList();
      deviceCalendars = jsonDecode(jsonEncode(links)) as Obj;
      seq = next;
      undo = null;
      resetSelection();
    });
  }

  String? _phoneReport;
  @visibleForTesting
  String? get phoneReportForTest => _phoneReport;
  List<_PhoneDifference> _phoneDifferences = [];
  Map<String, List<Obj>> _phoneEchoRows = {};
  final _phoneDecisions = <String, _PhoneDecision>{};
  void _clearPhoneReview() {
    _phoneReport = null;
    _phoneDifferences = [];
    _phoneEchoRows = {};
    _phoneDecisions.clear();
  }

  bool _phoneRunning = false;
  DeviceCalendarSyncLedger? deviceCalendarLedger() {
    final file = widget.store;
    if (file == null) return null;
    final scope = assistantScope;
    return DeviceCalendarSyncLedger(
      scope: scope,
      storeFile: File(
        '${file.path}.sync${Platform.pathSeparator}$scope${Platform.pathSeparator}phone.json',
      ),
    );
  }

  void _invalidateIdentity({bool clearSnackBar = true}) {
    _clearPhoneReview();
    _cloud.resetIncrementalBridge();
    if (!mounted) {
      _identityEpoch++;
      _syncAssistantScope();
      return;
    }
    setState(() {
      _identityEpoch++;
      undo = null;
      resetSelection();
    });
    if (clearSnackBar) {
      ScaffoldMessenger.of(context).removeCurrentSnackBar();
    }
    _syncAssistantScope();
  }

  void markNotesDirtyForSync() => _cloud.markNotesDirty();

  void requestAttachmentGcForSync() => _cloud.requestAttachmentGc();

  void queueDeleteSyncedNoteForSync(
    String? cloudId, {
    int? localId,
    int? baseVersion,
  }) => _cloud.queueDeleteSyncedNote(
    cloudId,
    localId: localId,
    baseVersion: baseVersion,
  );

  void recordFocusForSync(String day, int minutes) =>
      _cloud.enqueueFocusEntry(day, minutes);

  @visibleForTesting
  void publishWorkspaceForTest(
    Obj active, {
    Obj parked = const {},
    bool switchProfile = false,
    bool pull = false,
  }) => _publishCloudWorkspace(
    active,
    Obj.from(parked),
    switchProfile: switchProfile,
    pull: pull,
  );

  @visibleForTesting
  void pauseCloudForTest() => _cloud.pause();

  @visibleForTesting
  bool get cloudBusyForTest => _cloud.busy;

  @visibleForTesting
  void invalidateSessionForTest() => _invalidateIdentity();

  @visibleForTesting
  Future<void> commitCloudForTest(
    Obj active, {
    Obj? profiles,
    bool switchProfile = false,
    bool pull = false,
  }) => _cloud._commit(
    jsonEncode(workspace),
    active,
    profiles: profiles,
    switchProfile: switchProfile,
    pull: pull,
  );
  late List<Obj> countdowns;
  late int seq;
  int today = 0, now = 0, day = 0, page = 5, v = 2, backPage = 0;
  int? _rollingAnchor;
  int get _rollingStart => _rollingAnchor ?? today - 1;
  int get stamp => today * 1440 + now;
  int? selected, noteSource;
  Obj? queue, ghost;

  final trail = <(int, int)>[];
  (List<Obj>, int, int, int)? undo;
  int _toastGeneration = 0;

  Timer? clock;
  // Modal sheets do not rebuild with the home page.
  final _deadlineClock = ValueNotifier<int>(0);
  AppLifecycleListener? _reminderLifecycle;
  _ReminderTaps? _reminderTaps;
  _DesktopWidgets? _desktopWidgets;

  void listenForReminderTaps() {
    if (_reminderTaps != null) return;
    _reminderTaps = _ReminderTaps(this);
    _reminderLifecycle ??= AppLifecycleListener(
      onResume: () {
        _refreshReminders();
        _reminderTaps?.wake();
        _cloud.resume();
      },
      onPause: () => _cloud.pause(),
    );
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final preferences =
        context
            .dependOnInheritedWidgetOfExactType<_WorkspacePreferencesScope>();
    if (preferences != null) {
      _desktopWidgets?.setPreferences(preferences.preferences);
    }
    if (ModalRoute.isCurrentOf(context) == true) {
      _reminderTaps?.schedule();
      _desktopWidgets?.schedule();
    }
  }

  void _refreshReminders() {
    if (Platform.isAndroid && widget.store != null && !_writeBlocked) {
      unawaited(_reminderRequest('refresh'));
    }
  }

  final _shortcutFocus = FocusNode(debugLabel: 'PACE shortcuts');
  Future<void> saving = Future.value();
  // Only a new PaceHome loaded from disk may resume after an uncertain rename.
  bool _writeBlocked = false;
  @override
  void initState() {
    super.initState();
    if (widget.store != null) {
      if (widget.calendarWake &&
          WidgetsBinding.instance.lifecycleState != AppLifecycleState.resumed) {
        _cloud.pause();
      }
      _reminderLifecycle = AppLifecycleListener(
        onResume: () {
          if (Platform.isAndroid) _startClock();
          _syncAssistantScope();
          _refreshReminders();
          _reminderTaps?.wake();
          _desktopWidgets?.wake();
          _desktopWidgets?.publish();
          _cloud.resume();
        },
        onPause: () {
          if (_desktopWidgets?.hasWindows != true) _cloud.pause();
        },
        onDetach: () {
          if (Platform.isAndroid) {
            clock?.cancel();
            clock = null;
          }
        },
      );
      if (Platform.isAndroid) {
        listenForReminderTaps();
        _deviceCalendarChannel.setMethodCallHandler((call) async {
          if (call.method == 'calendarChanged' && mounted) {
            _cloud.calendarProviderChanged();
          } else if (call.method == 'calendarJobChanged' && mounted) {
            return _cloud.syncObservedCalendar();
          }
          return null;
        });
      }
    }
    if (widget.openAssistant) page = 4;
    final root = widget.initial;
    _cloudProfiles = Obj.from(root['cloudProfiles'] as Map? ?? {});
    _loadWorkspace(root);
    if (widget.store != null && (Platform.isAndroid || Platform.isWindows)) {
      _desktopWidgets = _DesktopWidgets(this, root);
    }
    _syncAssistantScope();
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      if (!widget.calendarWake ||
          WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
        tickFocus();
      }
      if (widget.store != null) unawaited(_restoreWorkspaceSession());
    });
    updateClock();
    if (!widget.calendarWake ||
        WidgetsBinding.instance.lifecycleState == AppLifecycleState.resumed) {
      _startClock();
    }
  }

  void _startClock() {
    if (clock != null) return;
    clock = Timer.periodic(const Duration(seconds: 1), (_) {
      if (focusRunning) {
        tickFocus();
        if (focusRunning && page == 7) setState(() {});
      }
      final t = currentTime;
      _deadlineClock.value = t.millisecondsSinceEpoch ~/ 1000;
      if (now != t.hour * 60 + t.minute ||
          today != num(t.year, t.month - 1, t.day))
        setState(() {
          final previousDay = today;
          updateClock();
          if (today != previousDay) _desktopWidgets?.publish();
        });
    });
  }

  Future<void> _restoreWorkspaceSession() async {
    await _cloud.restore(calendarWake: widget.calendarWake);
    if (mounted && Platform.isAndroid) {
      await _deviceCalendarChannel.invokeMethod<void>('workspaceReady');
    }
    final widgets = _desktopWidgets;
    if (mounted && widgets != null) {
      widgets.initialized = true;
      widgets.publish();
      widgets.wake();
    }
  }

  void _loadWorkspace(Obj root) {
    data = List<Obj>.from(root['data']);
    projects = List<Obj>.from(root['projects']);
    notes = Obj.from(root['notes'] ?? const {});
    seq = root['seq'];
    ensureNoteIds();
    countdowns = List<Obj>.from(root['countdowns'] ?? const []);
    // Older hand-entered countdowns had no ID. Allocate once and persist
    // with the next save, independent of display order or the target date.
    for (final e in countdowns) {
      if (e['id'] is int) seq = math.max(seq, e['id'] as int);
    }
    countdowns = [
      for (final e in countdowns)
        if (e['id'] == null) {...e, 'id': ++seq} else e,
    ];
    focusData = Obj.from(root['focus'] ?? const {});
    deviceCalendars =
        root['deviceCalendars'] is Map ? Obj.from(root['deviceCalendars']) : {};
    final generation = root['reminderGeneration'];
    _reminderGeneration =
        generation is String && generation.isNotEmpty ? generation : null;
    cloudBinding = root['cloud'] is Map ? Obj.from(root['cloud']) : null;
    sharedLinks.clear();
    if (root['sharedLinks'] case final Map links) {
      for (final entry in links.entries) {
        final value = entry.value;
        final uid = value is Map ? value['uid'] : value;
        if (entry.key is String && uid is String && uid.isNotEmpty) {
          sharedLinks[entry.key] = (
            uid: uid,
            calendarId: value is Map ? _calendarId(value['calendar_id']) : null,
          );
        }
      }
    }
  }

  void _publishCloudWorkspace(
    Obj active,
    Obj parked, {
    required bool switchProfile,
    required bool pull,
    bool sessionChanged = false,
    bool incremental = false,
  }) {
    setState(() {
      _cloudProfiles = parked;
      if (switchProfile) {
        _loadWorkspace(active);
        noteSource = null;
        trail.clear();
      } else {
        cloudBinding =
            active['cloud'] is Map ? Obj.from(active['cloud']) : null;
        seq = active['seq'];
        if (active['reminderGeneration'] case final String generation
            when generation.isNotEmpty) {
          _reminderGeneration = generation;
        }
        if (incremental) {
          if (!sameSyncValue(notes, active['notes']))
            notes = Obj.from(active['notes']);
          if (!sameSyncValue(focusData, active['focus']))
            focusData = Obj.from(active['focus']);
        }
        if (pull ||
            incremental &&
                !sameSyncValue(
                  [data, projects, countdowns],
                  [active['data'], active['projects'], active['countdowns']],
                )) {
          data = List<Obj>.from(active['data']);
          projects = List<Obj>.from(active['projects']);
          countdowns = List<Obj>.from(active['countdowns']);
        }
      }
      if (pull || switchProfile || sessionChanged) {
        _identityEpoch++;
        undo = null;
        resetSelection();
      }
    });
    if (switchProfile || sessionChanged) {
      _clearPhoneReview();
      _cloud.resetIncrementalBridge();
    }
    if (switchProfile || sessionChanged || pull) {
      if (mounted) ScaffoldMessenger.of(context).removeCurrentSnackBar();
      _syncAssistantScope();
    }
  }

  DateTime get currentTime => widget.time?.call() ?? DateTime.now();

  void updateClock() {
    final t = currentTime;
    final wasToday = day == today;
    now = t.hour * 60 + t.minute;
    today = num(t.year, t.month - 1, t.day);
    if (wasToday && (v != 5 || _rollingAnchor == null)) day = today;
    if (v == 5) day = day.clamp(_rollingStart, _rollingStart + 6);
  }

  @override
  void dispose() {
    clock?.cancel();
    _deadlineClock.dispose();
    _scopeChanges.dispose();
    _cloud.dispose();
    _reminderTaps?.dispose();
    _desktopWidgets?.dispose();
    _reminderLifecycle?.dispose();
    if (Platform.isAndroid) _deviceCalendarChannel.setMethodCallHandler(null);
    _shortcutFocus.dispose();
    final api = widget.assistant;
    if (api is LocalAssistantClient) unawaited(api.close());
    super.dispose();
  }

  Obj? proj(int p) => projects.where((x) => x['idx'] == p).firstOrNull;
  Obj? byId(int id) => data.where((x) => x['id'] == id).firstOrNull;
  List<Obj> events(int d) =>
      data.where((e) => occursOn(e, d)).toList()..sort((a, b) {
        if (isAllDay(a) != isAllDay(b)) return isAllDay(a) ? -1 : 1;
        if (isAllDay(a)) return (a['d'] as int).compareTo(b['d']);
        return startMinute(a).compareTo(startMinute(b));
      });
  List<Obj> pending() =>
      data
          .where(
            (e) => e['task'] == true && e['done'] != true && e['d'] == null,
          )
          .toList();
  Color color(Obj e) => tone(proj(e['p'] ?? 0)?['c'] ?? 'violet');
  bool past(Obj e) => eventPast(e, stamp);
  bool cur(Obj e) => eventCurrent(e, stamp);
  String dueText(Obj e) {
    final int t = e['due'] ?? 0;
    if (t == 0) return '';
    final d = (t / 1440).floor();
    return '${d == today ? '今天' : md(d)} ${hm(t % 1440)}';
  }

  bool overflow(Obj e, [List<Obj>? pool]) {
    if (!isTimed(e)) return false;
    final others =
        (pool ?? data)
            .where(
              (x) =>
                  (e['id'] == null || x['id'] != e['id']) &&
                  timedOverlapMinutes(e, x) > 0,
            )
            .toList()
          ..sort((a, b) => startMinute(a).compareTo(startMinute(b)));
    int? end;
    for (final x in others) {
      if (end != null && startMinute(x) < end) return true;
      end = endMinute(x);
    }
    return false;
  }

  Obj fresh({bool task = false, bool schedule = true}) {
    var s = day == today ? math.min(1365, ((now + 14) ~/ 15) * 15) : 540;
    while (schedule &&
        s < 1320 &&
        events(day).any(
          (e) =>
              isTimed(e) &&
              startMinute(e) < day * 1440 + s + 60 &&
              endMinute(e) > day * 1440 + s,
        )) {
      s += 15;
    }
    return {
      't': '',
      'd': schedule ? day : null,
      's': s,
      'e': s + 60,
      'task': task,
      'priority': 3,
      'p': 0,
      'group': 0,
      'rem': 15,
      'loc': '',
      'remark': '',
      'due': task ? day * 1440 + 1080 : 0,
      'done': false,
    };
  }

  void snapshot() {
    undo = (data.map((x) => Obj.from(x)).toList(), day, v, page);
  }

  void restore() {
    if (undo == null) return;
    final old = undo!;
    data = old.$1;
    day = old.$2;
    v = old.$3;
    page = old.$4;
    undo = null;
    resetSelection();
    changed();
    toast('已撤销');
  }

  void resetSelection() {
    queue = ghost = null;
    selected = null;
  }

  void changed() {
    if (!mounted || _writeBlocked) return;
    setState(() {});
    unawaited(persistWorkspace());
  }

  Future<bool> saveLocalChange(
    VoidCallback apply,
    VoidCallback rollback,
    String Function() revision,
  ) async {
    final scope = activeScope;
    setState(apply);
    final after = revision();
    final file = widget.store;
    final expected = file == null ? null : jsonEncode(workspace);
    if (await persistWorkspace(expectedScope: scope)) {
      if (file == null) return sameScope(scope);
      try {
        if (await file.readAsString() == expected &&
            mounted &&
            sameScope(scope) &&
            revision() == after) {
          return true;
        }
      } on FileSystemException {
        // A successful rename may still be followed by a failed read.
      } on FormatException {
        // The file changed after saving.
      }
      throw const FormatException('已提交本机保存，但读回未核实。请先重开核对，勿重复提交。');
    }
    if (mounted && sameScope(scope) && revision() == after) setState(rollback);
    return false;
  }

  Future<bool> persistWorkspace({_WorkspaceScope? expectedScope}) {
    if (_writeBlocked) return Future.value(false);
    final scope = expectedScope ?? activeScope;
    if (!sameScope(scope)) return Future.value(false);
    final file = widget.store;
    if (file == null) return Future.value(true);
    return _writeWorkspace(file, jsonEncode(workspace), expectedScope: scope);
  }

  // Keep pending edits out of the visible calendar and the undo stack until
  // this exact snapshot has made it through the existing serial write queue.
  Future<void> saveAssistantCalendar(List<Obj> staged, int next) =>
      _saveRecords(staged, next);

  Future<void> _saveRecords(
    List<Obj> staged,
    int next, {
    List<Obj>? revisedProjects,
    bool manual = false,
  }) async {
    if (_writeBlocked) throw const _CalendarInvalidated(uncertain: true);
    final scope = activeScope;
    final file = widget.store;
    final before = jsonEncode(workspace);
    final raw = jsonEncode({
      ...workspace,
      'data': staged,
      'seq': next,
      if (revisedProjects != null) 'projects': revisedProjects,
    });
    bool current() =>
        mounted && sameScope(scope) && jsonEncode(workspace) == before;
    void publish() {
      if (manual) {
        // An older calendar-only undo could resurrect deleted project links.
        undo = null;
      } else {
        snapshot();
      }
      setState(() {
        if (revisedProjects != null) projects = revisedProjects;
        data = staged;
        seq = next;
        resetSelection();
      });
    }

    if (file == null) {
      if (!current()) throw const _CalendarInvalidated();
      publish();
      return;
    }
    if (!await _writeWorkspace(
      file,
      raw,
      current: current,
      publish: publish,
      cloudCommit: manual,
      expectedScope: scope,
    )) {
      throw const FormatException('本机保存失败，日历未更新。请检查目录和可用空间后重试。');
    }
  }

  Future<bool> _writeWorkspace(
    File file,
    String raw, {
    bool Function()? current,
    VoidCallback? publish,
    bool cloudCommit = false,
    _WorkspaceScope? expectedScope,
  }) {
    final result = Completer<bool>();
    final generation = _workspaceGeneration;
    saving = saving.then((_) async {
      // Another save may already be queued when the preceding readback fails.
      // Check inside the queue, before touching the main file, backup or tmp.
      if (_writeBlocked) {
        if (current == null) {
          result.complete(false);
        } else {
          result.completeError(const _CalendarInvalidated(uncertain: true));
        }
        return;
      }
      if (expectedScope != null && !sameScope(expectedScope)) {
        if (current == null) {
          result.complete(false);
        } else {
          result.completeError(const _CalendarInvalidated());
        }
        return;
      }
      if (current == null && generation != _workspaceGeneration) {
        // A cloud commit already included this unchanged local snapshot.
        result.complete(true);
        return;
      }
      var replaced = false;
      try {
        if (current != null && !current()) throw const _CalendarInvalidated();
        final tmp = File('${file.path}.tmp');
        await tmp.writeAsString(raw, flush: true);
        if (await file.exists()) await file.copy('${file.path}.bak');
        if (expectedScope != null && !sameScope(expectedScope)) {
          await tmp.delete();
          if (current != null) throw const _CalendarInvalidated();
          result.complete(false);
          return;
        }
        if (current != null && !current()) {
          await tmp.delete();
          throw const _CalendarInvalidated();
        }
        if (cloudCommit) {
          // Publish in the same event turn as the guarded replacement.
          tmp.renameSync(file.path);
          replaced = true;
          if (file.readAsStringSync() != raw) {
            throw const _CalendarInvalidated(uncertain: true);
          }
          _workspaceGeneration++;
          publish!();
        } else {
          // No event may change scope between the final check and rename.
          tmp.renameSync(file.path);
          replaced = true;
        }
        if (current != null && !cloudCommit) {
          if (await file.readAsString() != raw || !current()) {
            throw const _CalendarInvalidated(uncertain: true);
          }
          publish!();
        }
        _refreshReminders();
        if (mounted) _desktopWidgets?.update(raw);
        _cloud.localSaved(raw);
        result.complete(true);
      } catch (error) {
        if (current != null && replaced) {
          _writeBlocked = true;
          unawaited(_desktopWidgets?.clear());
          clock?.cancel();
          undo = null;
          if (mounted) {
            ScaffoldMessenger.of(context).removeCurrentSnackBar();
            setState(resetSelection);
          }
          result.completeError(const _CalendarInvalidated(uncertain: true));
          return;
        }
        if (error is _CalendarInvalidated) {
          result.completeError(error);
          return;
        }
        if (mounted && current == null) toast('本机保存失败，请检查可用空间');
        result.complete(false);
      }
    });
    return result.future;
  }

  void toast(String msg, [bool undo = false, VoidCallback? onUndo]) {
    if (!mounted || _writeBlocked) return;
    final scope = activeScope;
    final generation = ++_toastGeneration;
    // Each snapshot owns a new list, even if two accounts have identical rows.
    final snapshot = undo ? this.undo?.$1 : null;
    bool current() =>
        mounted &&
        !_writeBlocked &&
        generation == _toastGeneration &&
        sameScope(scope) &&
        (snapshot == null || identical(snapshot, this.undo?.$1));

    // SnackBarAction hides the current bar *after* invoking its callback.
    // Let an old pointer-up finish before presenting the next receipt.
    WidgetsBinding.instance.scheduleFrameCallback((_) {
      if (!current()) return;
      final messenger = ScaffoldMessenger.of(context);
      messenger.removeCurrentSnackBar();
      final receipt = messenger.showSnackBar(
        SnackBar(
          // Flutter 带操作的提示默认常驻。读屏时保留撤销时间，其他情况按时收起。
          persist:
              snapshot != null && MediaQuery.accessibleNavigationOf(context),
          showCloseIcon: snapshot != null,
          content: Text(msg),
          behavior: SnackBarBehavior.floating,
          margin: EdgeInsets.fromLTRB(12, 0, 12, wide ? 12 : 68),
          duration: Duration(milliseconds: undo ? 5000 : 2200),
          action:
              snapshot != null
                  ? SnackBarAction(
                    label: '撤销',
                    onPressed: () {
                      if (current()) (onUndo ?? restore)();
                    },
                  )
                  : null,
        ),
      );
      receipt.closed.then((_) {
        if (generation == _toastGeneration) _toastGeneration++;
      });
    });
  }

  void go(int view, [int? d, bool keep = false]) {
    if (page != 0) _shortcutFocus.requestFocus();
    if (!keep && page == 0 && v != view) {
      trail.add((v, day));
      if (trail.length > 12) trail.removeAt(0);
    }
    setState(() {
      if (view == 5 && (v != 5 || page != 0) && !keep) {
        day = d ?? today;
        _rollingAnchor = d == null || d == today ? null : day - 1;
      } else {
        day = d ?? day;
      }
      page = 0;
      v = view;
      if (v == 5) day = day.clamp(_rollingStart, _rollingStart + 6);
      resetSelection();
    });
  }

  void back() {
    if (trail.isNotEmpty) {
      final old = trail.removeLast();
      go(old.$1, old.$2, true);
    }
  }

  void toggle(Obj e) {
    snapshot();
    e['done'] = e['done'] != true;
    changed();
    toast('${e['done'] ? '已完成' : '已恢复'} · ${e['t']}', true);
  }

  void openNotes([int? id]) {
    setState(() {
      backPage = page;
      noteSource = id;
      day =
          (id == null ? null : byId(id)?['d']) ??
          (v == 2 || v == 4 ? today : day);
      page = 2;
    });
  }

  void _recenterCalendar() {
    if (v != 5) {
      go(v == 0 ? 1 : v, today, v != 0);
      return;
    }
    _rollingAnchor = null;
    go(5, today, true);
  }

  void jump(int i) {
    if (v == 5) {
      setState(() {
        _rollingAnchor = _rollingStart + i;
        day = day.clamp(_rollingStart, _rollingStart + 6);
        resetSelection();
      });
      return;
    }
    final d = switch (v) {
      0 => num(yr(day) + i, mo(day), 1),
      1 => num(yr(day), mo(day) + i, 1),
      3 => day + i,
      _ => day + 7 * i,
    };
    go(v, d, true);
  }

  void sheet(String title, Widget Function(StateSetter) body) {
    Widget content(BuildContext ctx) => SafeArea(
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          8,
          16,
          MediaQuery.viewInsetsOf(ctx).bottom + 16,
        ),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (!wide)
                Container(width: 36, height: 4, color: _workspaceColors.border),
              Row(
                children: [
                  Expanded(
                    child: Text(
                      title,
                      style: const TextStyle(
                        fontSize: 20,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                  IconButton(
                    onPressed: () => Navigator.pop(ctx),
                    icon: const Icon(Icons.close, size: 18),
                  ),
                ],
              ),
              StatefulBuilder(builder: (_, update) => body(update)),
            ],
          ),
        ),
      ),
    );
    showPanel<void>(
      context: context,
      isScrollControlled: true,
      builder: content,
    );
  }

  ValueChanged<bool> _lineVisibility(Obj project, StateSetter update) {
    final scope = activeScope;
    return (value) {
      if (!mounted || !sameScope(scope) || !projects.contains(project)) return;
      update(() => project['visible'] = value);
      changed();
    };
  }

  void projectLines() => sheet(
    '项目线',
    (update) => Column(
      children: [
        for (final p in projects)
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: CircleAvatar(radius: 5, backgroundColor: tone(p['c'])),
            title: Text(p['name']),
            subtitle: Text('${md(p['start'])} – ${md(p['end'])}'),
            trailing: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                const Text('日历线'),
                Switch(
                  value: p['visible'] != false,
                  onChanged: _lineVisibility(p, update),
                ),
              ],
            ),
          ),
      ],
    ),
  );
  void taskSheet() => sheet(
    '待安排任务',
    (update) => Column(
      children: [
        if (pending().isEmpty) const Text('所有任务都已安排'),
        for (final e in pending())
          ListTile(
            key: _rowKey(e),
            contentPadding: EdgeInsets.zero,
            title: Text(e['t']),
            subtitle: Text(dueText(e)),
            leading: IconButton(
              onPressed: _pageAction(() {
                toggle(e);
                update(() {});
              }, record: e),
              icon: const Icon(Icons.circle_outlined),
            ),
            onTap: _pageAction(() {
              Navigator.pop(context);
              detail(e);
            }, record: e),
            trailing: TextButton(
              onPressed: _pageAction(() {
                Navigator.pop(context);
                setState(() {
                  resetSelection();
                  queue = e;
                });
                toast('点空档安排「${e['t']}」');
              }, record: e),
              child: const Text('排入日程'),
            ),
          ),
      ],
    ),
  );
  Widget hit(Widget child, VoidCallback tap, {VoidCallback? hold, Key? key}) =>
      InkWell(
        key: key,
        borderRadius: BorderRadius.circular(12),
        onTap: tap,
        onLongPress: hold,
        child: child,
      );
  Obj get workspace => {
    ..._activeWorkspace,
    if (_cloudProfiles.isNotEmpty) 'cloudProfiles': _cloudProfiles,
  };

  Obj get _activeWorkspace => {
    'data': data,
    'projects': projects,
    'notes': notes,
    'seq': seq,
    'focus': focusData,
    'countdowns': countdowns,
    if (deviceCalendars.isNotEmpty) 'deviceCalendars': deviceCalendars,
    if (sharedLinks.isNotEmpty)
      'sharedLinks': {
        for (final entry in sharedLinks.entries)
          entry.key: {
            'uid': entry.value.uid,
            'calendar_id': entry.value.calendarId,
          },
      },
    if (_reminderGeneration != null) 'reminderGeneration': _reminderGeneration,
    if (cloudBinding != null) 'cloud': cloudBinding,
  };

  Key? _deadlineRequest;

  void showPage(int index, {bool taskDeadlines = false}) => setState(() {
    // A repeated launcher tap must also leave the manual or completed tab.
    _deadlineRequest = index == 6 && taskDeadlines ? UniqueKey() : null;
    if (page != index) _shortcutFocus.requestFocus();
    resetSelection();
    noteSource = null;
    if (index == 2 && page != 2) backPage = page;
    if (index == 5) day = today;
    if (index == 0 && v == 5) day = day.clamp(_rollingStart, _rollingStart + 6);
    page = index;
  });

  bool get wide => desktopLayout(context);
  void connect() => showPage(4);

  Widget header() => Padding(
    padding:
        shortLandscape(context)
            ? const EdgeInsets.only(left: 4)
            : const EdgeInsets.fromLTRB(17, 3, 11, 5),
    child: SizedBox(
      height: 41,
      child: Row(
        children: [
          if (trail.isNotEmpty)
            hit(
              Icon(Icons.chevron_left, color: _workspaceColors.blue, size: 22),
              back,
            ),
          Expanded(
            child: Align(
              alignment: Alignment.centerLeft,
              child: hit(
                FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Text(
                        '${yr(day)}年${v == 0 ? '' : '${mo(day) + 1}月'}',
                        style: TextStyle(
                          fontSize: (MediaQuery.sizeOf(context).width * .0565)
                              .clamp(19.0, 24.0),
                          fontWeight: FontWeight.w700,
                          letterSpacing: -.55,
                        ),
                      ),
                      Icon(
                        Icons.keyboard_arrow_down,
                        size: 16,
                        color: _workspaceColors.secondary,
                      ),
                    ],
                  ),
                ),
                () => go(v == 0 ? 1 : 0),
              ),
            ),
          ),
          Tooltip(
            message: v == 5 ? '前一天' : '上一段',
            child: hit(
              SizedBox(
                width: shortLandscape(context) ? 29 : 35,
                height: 38,
                child: const Icon(Icons.chevron_left, size: 19),
              ),
              () => jump(-1),
            ),
          ),
          hit(
            Container(
              alignment: Alignment.center,
              width: 49,
              height: 29,
              decoration: BoxDecoration(
                color: _workspaceColors.selected,
                borderRadius: BorderRadius.circular(15),
              ),
              child: FittedBox(
                fit: BoxFit.scaleDown,
                child: Text(
                  '今天',
                  style: TextStyle(
                    color: _workspaceColors.selectedText,
                    fontSize: 13,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
            ),
            _recenterCalendar,
          ),
          Tooltip(
            message: v == 5 ? '后一天' : '下一段',
            child: hit(
              SizedBox(
                width: shortLandscape(context) ? 29 : 35,
                height: 38,
                child: const Icon(Icons.chevron_right, size: 19),
              ),
              () => jump(1),
            ),
          ),
        ],
      ),
    ),
  );
  Widget segments() => Container(
    margin:
        shortLandscape(context)
            ? const EdgeInsets.fromLTRB(2, 0, 6, 2)
            : const EdgeInsets.fromLTRB(15, 0, 15, 6),
    padding: const EdgeInsets.all(3),
    decoration: BoxDecoration(
      color: _workspaceColors.inset,
      borderRadius: BorderRadius.circular(12),
    ),
    child: Row(
      children: [
        for (var i = 0; i < 6; i++)
          Expanded(
            child: hit(
              Container(
                height: 33,
                alignment: Alignment.center,
                decoration:
                    i == v
                        ? BoxDecoration(
                          color: _workspaceColors.surface,
                          borderRadius: BorderRadius.circular(9),
                          boxShadow: const [
                            BoxShadow(
                              color: Color(0x1607132a),
                              offset: Offset(0, 1),
                              blurRadius: 5,
                            ),
                          ],
                        )
                        : null,
                child: FittedBox(
                  fit: BoxFit.scaleDown,
                  child: Text(
                    const ['年', '月', '周', '日', '日程单', '滚动日程'][i],
                    style: TextStyle(
                      color:
                          i == v
                              ? _workspaceColors.selectedText
                              : _workspaceColors.secondary,
                      fontWeight: i == v ? FontWeight.w600 : FontWeight.w400,
                    ),
                  ),
                ),
              ),
              () => go(i),
            ),
          ),
      ],
    ),
  );
  @override
  Widget build(BuildContext context) {
    // A provider wake needs the workspace and route, but has no Android
    // surface yet. Mount the responsive interface once it has view metrics.
    if (widget.calendarWake && MediaQuery.sizeOf(context).isEmpty) {
      return const SizedBox.shrink();
    }
    final landscape = shortLandscape(context);
    final typing = page == 4 && MediaQuery.viewInsetsOf(context).bottom > 0;
    final body = switch (page) {
      5 => overview(),
      6 => countdownPage(),
      7 => focusPage(),
      8 => taskListPage(),
      1 => projectView(),
      2 => noteView(),
      3 => quadView(),
      4 => const SizedBox.shrink(),
      _ => switch (v) {
        0 => yearView(),
        1 => monthView(),
        4 => agenda(),
        _ => grid(),
      },
    };
    if (_writeBlocked) {
      return const Scaffold(
        body: SafeArea(
          child: Center(
            child: SingleChildScrollView(
              padding: EdgeInsets.all(24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  Icon(Icons.warning_amber_rounded, size: 36),
                  SizedBox(height: 12),
                  Text(
                    '工作区已暂停写入',
                    style: TextStyle(fontSize: 20, fontWeight: FontWeight.bold),
                  ),
                  SizedBox(height: 12),
                  Text(
                    '本机文件已替换，但未能核实内容。为保护文件和备份，后续改动未保存。\n请完全退出应用，再重开日历核对，勿重复提交。',
                    textAlign: TextAlign.center,
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }
    return PopScope(
      canPop: page < 6,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop && page >= 6) showPage(5);
      },
      child: CallbackShortcuts(
        bindings: {
          const SingleActivator(LogicalKeyboardKey.comma, control: true):
              openWorkspaceSettings,
          if (page == 5)
            const SingleActivator(LogicalKeyboardKey.slash): searchAgenda,
          const SingleActivator(LogicalKeyboardKey.digit0, control: true):
              () => showPage(5),
          const SingleActivator(LogicalKeyboardKey.keyN, control: true):
              () => edit(fresh()),
          const SingleActivator(LogicalKeyboardKey.keyT, control: true):
              () => v == 5 ? _recenterCalendar() : go(v, today, true),
          for (var i = 0; i < 4; i++)
            SingleActivator(
                  const [
                    LogicalKeyboardKey.digit1,
                    LogicalKeyboardKey.digit2,
                    LogicalKeyboardKey.digit3,
                    LogicalKeyboardKey.digit4,
                  ][i],
                  control: true,
                ):
                () => showPage(i),
          const SingleActivator(LogicalKeyboardKey.keyK, control: true):
              connect,
          const SingleActivator(LogicalKeyboardKey.escape): () {
            if (ghost != null || selected != null || queue != null) {
              setState(resetSelection);
            } else if (page == 0) {
              back();
            } else if (page >= 6) {
              showPage(5);
            }
          },
        },
        child: Focus(
          focusNode: _shortcutFocus,
          autofocus: true,
          child: Scaffold(
            // Calendar text entry lives in its own inset-aware modal.
            resizeToAvoidBottomInset: page != 0,
            backgroundColor: _workspaceColors.backdrop.color,
            body: DecoratedBox(
              decoration: _workspaceColors.backdrop,
              child: SafeArea(
                child: Row(
                  children: [
                    if (_tablet) _tabletNavigation() else if (wide) sidebar(),
                    if (landscape && !typing) compactRail(),
                    Expanded(
                      child: Column(
                        children: [
                          if (page == 0)
                            if (wide || landscape)
                              Padding(
                                padding:
                                    landscape
                                        ? EdgeInsets.zero
                                        : const EdgeInsets.only(
                                          top: 12,
                                          bottom: 6,
                                        ),
                                child: Row(
                                  children: [
                                    Expanded(child: header()),
                                    SizedBox(
                                      width:
                                          landscape
                                              ? (MediaQuery.sizeOf(
                                                        context,
                                                      ).width *
                                                      .42)
                                                  .clamp(158.0, 250.0)
                                              : MediaQuery.sizeOf(
                                                    context,
                                                  ).width >=
                                                  920
                                              ? 350
                                              : 250,
                                      child: segments(),
                                    ),
                                  ],
                                ),
                              )
                            else ...[
                              header(),
                              segments(),
                            ],
                          Expanded(
                            key: const ValueKey("surface"),
                            child: Stack(
                              fit: StackFit.expand,
                              children: [
                                _windowBody(body),
                                Offstage(
                                  offstage: page != 4,
                                  child: TickerMode(
                                    enabled: page == 4,
                                    child: ListenableBuilder(
                                      listenable: _cloud,
                                      builder:
                                          (_, _) =>
                                              _assistantLocked
                                                  ? const Center(
                                                    child: Text(
                                                      '请重新登录此账号，或打开本机工作区使用助手。',
                                                    ),
                                                  )
                                                  : _Assistant(
                                                    owner: this,
                                                    active: page == 4,
                                                    scope: activeScope,
                                                  ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                          ),
                          if (!wide && !landscape && !typing) workspaceBottom(),
                        ],
                      ),
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}
