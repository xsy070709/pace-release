part of 'main.dart';

const _cloudPoll = Duration(seconds: 12);
const _cloudDebounce = Duration(milliseconds: 850);
const _localProfile = 'local';

// Only the pinned loopback demo may poll faster. A user-entered server,
// including another localhost port, keeps the normal cadence.
Duration cloudForegroundPoll(Uri origin) {
  const demo = bool.fromEnvironment('PACE_DEMO_FAST_SYNC');
  if (!demo || !_cloudTestOrigin(origin)) return _cloudPoll;
  return const Duration(milliseconds: 700);
}

String _profileKey(Obj? binding) {
  if (binding == null) return _localProfile;
  final origin = binding['origin'], username = binding['username'];
  if (origin is String && username is String) {
    return jsonEncode([origin, username]);
  }
  return 'legacy-unidentified';
}

String assistantScopeId(String profileKey) {
  if (profileKey == _localProfile) return _localProfile;
  final digest = sha256.convert(utf8.encode(profileKey)).toString();
  return 'acct_${digest.substring(0, 32)}';
}

typedef _CloudConflict = ({Obj local, _CloudVersion remote});

class _CloudAccount extends ChangeNotifier {
  _CloudAccount(this.owner);

  final PaceState owner;
  static const _credentials = MethodChannel('pace/cloud_credentials');
  CloudClient? client;
  _CloudConflict? conflict;
  Future<void>? _operation;
  bool _polling = false, _signOutPending = false;
  int _historyRevision = 0;
  bool _panelOpen = false;
  CloudClient? _pullAfterPanel;
  Timer? _timer;
  Timer? _providerTimer;
  bool _observingCalendar = false;
  bool _observedRoundCompleted = false;
  bool _paused = false, _disposed = false, _pendingSave = false;
  bool _retryable = false, _needsReopen = false;
  int _failures = 0;
  String _status = '仅本机';
  String? _durable;
  Obj? _receipt;
  WorkspaceSyncBridge? _incremental;
  ScheduleCutoverClient? _cutover;
  String? _incrementalScope;
  final Set<String> _unsupportedSyncOrigins = {};
  String? _syncWarning;
  bool _legacyReview = false;
  bool _firstMigratedLogin = false;
  bool _recoveryReview = false;
  String? _lastNotesDigest;
  String _digest(Object? value) =>
      sha256.convert(utf8.encode(jsonEncode(value))).toString();

  void _done() {
    _failures = 0;
    if (_incrementalUnsupported) {
      _setStatus('日程已同步。当前服务不支持笔记及专注同步');
      return;
    }
    _setStatus(
      _syncWarning ??
          (hasAnyConflict || noteConflicts.isNotEmpty ? '同步冲突，两端数据已保留' : '已同步'),
      canRetry: _syncWarning != null,
    );
  }

  bool _scheduleDirty = false;
  bool _attachmentGcPending = false;
  List<dynamic> _list(Obj obj, String key) =>
      obj.putIfAbsent(key, () => <dynamic>[]) as List;
  bool get busy => _operation != null;
  bool get canSignOut =>
      !_disposed && client != null && !_signOutPending && (!busy || _polling);
  String get status => _signOutPending && _polling ? '本次同步结束后退出登录' : _status;
  bool get canRetry => _retryable && !_needsReopen && client != null;
  bool get _incrementalUnsupported =>
      client != null &&
      _unsupportedSyncOrigins.contains(client!.origin.toString());
  bool get scheduleCutoverActive => _incremental?.engine.scheduleMode != null;
  bool get canMigrateSchedule =>
      client != null &&
      !_incrementalUnsupported &&
      !scheduleCutoverActive &&
      !_legacyReview &&
      !_recoveryReview &&
      conflict == null &&
      !_needsReopen;
  // A never-written workspace can enter the new schedule protocol without
  // asking a new user to operate a migration panel. Existing data still
  // requires the explicit upgrade/backup workflow.
  bool get canInitializeEmptySchedule =>
      canMigrateSchedule &&
      !_signOutPending &&
      owner.cloudBinding?['revision'] == 0 &&
      _cloudEmpty(_local) &&
      _baseDigest(owner.cloudBinding!) == _cloudDigest(_local);
  Map<String, WorkspaceConflictDraft> get noteConflicts =>
      _incremental?.noteConflicts ?? const {};
  Map<String, WorkspaceConflictDraft> get scheduleConflicts {
    final engine = _incremental?.engine;
    if (engine == null) return const {};
    return {
      for (final entry in engine.conflicts.entries)
        if (SyncRecordKind.isSchedule(entry.value.kind)) entry.key: entry.value,
    };
  }

  bool get hasAnyConflict => conflict != null || scheduleConflicts.isNotEmpty;

  void resetIncrementalBridge() {
    _incremental?.abort();
    _cutover?.abort();
    _incremental = null;
    _cutover = null;
    _incrementalScope = null;
    _syncWarning = null;
    _firstMigratedLogin = false;
    _legacyReview = _recoveryReview = false;
    _lastNotesDigest = null;
    _scheduleDirty = false;
    _attachmentGcPending = false;
    if (!_disposed) notifyListeners();
  }

  void markNotesDirty() {
    if (client == null || _disposed || _incrementalUnsupported) return;
    _pendingSave = true;
    if (_failures == 0) _schedule(_cloudDebounce);
  }

  void requestAttachmentGc() {
    if (client == null || _disposed || _incrementalUnsupported) return;
    _attachmentGcPending = true;
    _pendingSave = true;
    if (_failures == 0) _schedule(_cloudDebounce);
  }

  void queueDeleteSyncedNote(
    String? cloudId, {
    int? localId,
    int? baseVersion,
  }) {
    if (_disposed || _profile == _localProfile) return;
    final known = cloudId != null && cloudId.isNotEmpty;
    if (!known && localId == null) return;
    // Copy on write: the pre-delete workspace is also the rollback snapshot.
    // Persist the reviewed version together with removal of the local note.
    owner.notes['pendingDeletes'] = <dynamic>[
      ...?owner.notes['pendingDeletes'] as List?,
      {
        if (known) 'cloudId': cloudId else 'localId': localId,
        'baseVersion': known ? baseVersion : null,
      },
    ];
    requestAttachmentGc();
    markNotesDirty();
  }

  void enqueueFocusEntry(String day, int minutes) {
    if (_disposed || _profile == _localProfile) return;
    _list(
      owner.focusData,
      'pendingSync',
    ).add({'id': newSyncUuidV4(), 'day': day, 'minutes': minutes});
    markNotesDirty();
  }

  WorkspaceSyncBridge? _ensureIncremental(CloudClient session) {
    final file = owner.widget.store;
    if (file == null || _incrementalUnsupported) return null;
    final scope = owner.assistantScope;
    if (_incremental != null && _incrementalScope == scope) return _incremental;
    if (client != session || session.account != _profile)
      throw const _CalendarInvalidated();
    final baseDir = Directory(
      '${file.path}.sync${Platform.pathSeparator}$scope',
    );
    final wsTransport = HttpWorkspaceSyncTransport(
      origin: session.origin,
      token: session._token,
    );
    final attTransport = HttpAttachmentSyncTransport(
      origin: session.origin,
      token: session._token,
    );
    _incrementalScope = scope;
    _incremental = WorkspaceSyncBridge(
      scope: scope,
      engine: WorkspaceIncrementalSyncEngine(
        scope: scope,
        storeFile: File('${baseDir.path}${Platform.pathSeparator}sync.json'),
        transport: wsTransport,
      ),
      attachments: attTransport,
      cache: AccountAttachmentCache(
        scope: scope,
        rootDir: Directory(
          '${baseDir.path}${Platform.pathSeparator}attachments',
        ),
      ),
      migrator: LocalNoteMigrator(
        scope: scope,
        mappingFile: File(
          '${baseDir.path}${Platform.pathSeparator}note-map.json',
        ),
      ),
    );
    return _incremental;
  }

  List<Obj> _docs(Obj notes) =>
      ((notes['notes']?['docs'] as List?) ?? const []).cast<Obj>();

  String _noteDigest(Obj doc) => _digest([doc['title'], doc['f'], doc['rows']]);

  Future<void> _syncIncremental(CloudClient session) async {
    if (_disposed ||
        client != session ||
        session.account != _profile ||
        _incrementalUnsupported)
      return;
    final expected = owner.activeScope;
    final bridge = _ensureIncremental(session);
    if (bridge == null) return;
    final engine = bridge.engine;
    final before = jsonEncode(owner.workspace);
    final stagedNotes = jsonDecode(jsonEncode(owner.notes)) as Obj;
    final stagedFocus = jsonDecode(jsonEncode(owner.focusData)) as Obj;
    void check() {
      if (_disposed ||
          client != session ||
          !owner.sameScope(expected) ||
          jsonEncode(owner.workspace) != before)
        throw const _CalendarInvalidated();
    }

    if (engine.reconcileRequired) {
      _recoveryReview = true;
      throw const CloudException('云端恢复后需先核对，暂停上传本机草稿', 409, 'review_required');
    }
    final skipped = <String>{};
    try {
      // Probe before sending any attachments. A legacy server supports
      // calendar snapshots only. Never treat a missing blob as a missing API.
      final hasBlobEdits = _docs(stagedNotes).any(
        (doc) =>
            doc['localOnly'] != true &&
            doc['syncDigest'] != _noteDigest(doc) &&
            (doc['rows'] as List? ?? const []).any((row) => row['src'] != null),
      );
      final deletions = stagedNotes['pendingDeletes'] as List? ?? const [];
      if (engine.epoch == null || hasBlobEdits || deletions.isNotEmpty) {
        await engine.refresh();
        check();
      }
      for (final deletion in deletions) {
        await bridge.applyPendingNoteDelete(
          activeScope: expected.scope,
          deletion: deletion,
        );
        check();
      }
      for (final task
          in (stagedFocus['pendingSync'] as List? ?? const []).cast<Obj>()) {
        await bridge.enqueueCompletedFocus(
          activeScope: expected.scope,
          id: task['id'],
          day: task['day'],
          minutes: task['minutes'],
        );
        check();
      }
      for (final doc in _docs(stagedNotes)) {
        check();
        if (doc['localOnly'] == true || doc['syncDigest'] == _noteDigest(doc))
          continue;
        final id = doc['cloudId'] as String?;
        final rows = doc['rows'] as List? ?? const [];
        if (id == null &&
            (doc['title'] as String? ?? '').trim().isEmpty &&
            rows.every(
              (r) =>
                  (r['t'] as String? ?? '').trim().isEmpty && r['src'] == null,
            ))
          continue;
        try {
          await bridge.pushLocalNote(
            activeScope: expected.scope,
            localDoc: doc,
            syncNow: false,
          );
        } on AttachmentMigrationException {
          if (id != null) skipped.add(id);
          _syncWarning = '有笔记附件缺失或超过 8 MiB，原稿保留在本机';
        } on NoteSyncUnsupportedException {
          if (id != null) skipped.add(id);
          _syncWarning = '有笔记的格式暂不支持，原稿保留在本机';
        } on FormatException {
          if (id != null) skipped.add(id);
          _syncWarning = '有笔记超过限制或格式无效，原稿保留在本机';
        }
      }
      check();
      await bridge.pullIntoLocalWorkspace(
        activeScope: expected.scope,
        notesRoot: stagedNotes,
        focusData: stagedFocus,
        preserve: skipped,
      );
      check();
      final assistant = owner.widget.assistant;
      if (engine.assistantHistory &&
          assistant is AssistantHistoryClient &&
          assistant.canSyncHistory(expected.scope) &&
          !owner._assistantLocked &&
          expected.profile != _localProfile &&
          !_signOutPending) {
        void stillCurrent() {
          check();
          if (_signOutPending ||
              owner._assistantLocked ||
              !identical(assistant, owner.widget.assistant)) {
            throw const _CalendarInvalidated();
          }
        }

        try {
          final update = await syncAssistantHistory(
            engine,
            assistant,
            stillCurrent,
          );
          stillCurrent();
          if (update.changed) _historyRevision++;
          if (update.warning) _syncWarning ??= '部分助手记录需核对，已保留本机版本';
        } on FormatException {
          stillCurrent();
          _syncWarning ??= '助手历史未同步，已保留本机版本';
        }
      }
      for (final doc in _docs(stagedNotes)) {
        final id = doc['cloudId'];
        if (id == null ||
            skipped.contains(id) ||
            bridge.noteConflicts.containsKey(id))
          continue;
        doc['syncDigest'] = _noteDigest(doc);
        doc['syncVersion'] = engine.record('note', id)?.version;
      }
      stagedNotes.remove('pendingDeletes');
      stagedFocus.remove('pendingSync');
      final notesChanged = !sameSyncValue(stagedNotes, owner.notes);
      final focusChanged = !sameSyncValue(stagedFocus, owner.focusData);
      if (notesChanged || focusChanged) {
        await _commit(before, {
          ...owner._activeWorkspace,
          if (notesChanged) 'notes': stagedNotes,
          if (focusChanged) 'focus': stagedFocus,
        }, incremental: true);
      }
      if (_attachmentGcPending &&
          engine.conflicts.isEmpty &&
          engine.outbox.isEmpty) {
        try {
          // Use the server's 24-hour grace period. Another device may be
          // between uploading the same blob and submitting its reference.
          await bridge.collectAttachmentGarbage(activeScope: expected.scope);
          _attachmentGcPending = false;
        } on IncrementalSyncException catch (e) {
          if (e.statusCode == 401) rethrow;
        } on SocketException {
          // Retry cleanup after the next successful round.
        }
      }
      if (!_disposed) notifyListeners();
    } on IncrementalSyncException catch (error) {
      if (engine.epoch == null &&
          (error.statusCode == 404 || error.statusCode == 405)) {
        _unsupportedSyncOrigins.add(session.origin.toString());
        _incremental?.abort();
        _incremental = null;
        return;
      }
      if (error.statusCode == 401) {
        throw const CloudException('登录已失效，请重新登录', 401);
      }
      if (isRejectedScheduleWrite(error.statusCode, error.code)) {
        _scheduleDirty = true;
        await bridge.engine.releaseRejectedSchedule();
        final message = switch (error.code) {
          'group_history_quota_exceeded' => '分组历史数量已达上限。已保留本机稿，请核对分组。',
          'group_schema_conflict' => '项目已在其他设备升级。已保留本机稿，重新同步后请核对分组。',
          'group_id_reused' => '分组标识已退役，请重新建立分组。',
          'group_upgrade_required' => '旧项目需要先确认升级分组。',
          'schedule_groups_append_only' =>
            '已有分组只能在末尾追加，不能改名、重排或缩减。本地草稿已保留。请恢复原分组后重试。',
          'schedule_groups_in_use' => '该项目仍有待办或未排期任务引用分组，暂不可改名、重排或删除分组',
          'schedule_project_missing' => '该项目仍有日程或任务关联，请先改绑或移除关联后再删除项目',
          _ => '任务引用的项目分组不存在，请检查项目分组设置',
        };
        throw CloudException(message, error.statusCode, error.code);
      }
      if (error.code == 'reset_required') {
        throw const CloudException('云端已恢复，请重新登录并核对本机草稿', 401, 'reset_required');
      }
      throw CloudException('同步未完成，已保留本机草稿，请重试', error.statusCode, error.code);
    }
  }

  ScheduleCutoverClient _ensureCutover(CloudClient session) {
    if (_cutover != null &&
        _cutover!.origin == session.origin &&
        _cutover!.token == session._token) {
      return _cutover!;
    }
    _cutover?.abort();
    _cutover = ScheduleCutoverClient(
      origin: session.origin,
      token: session._token,
    );
    return _cutover!;
  }

  Future<void> _materializeScheduleFromBridge(
    WorkspaceSyncBridge bridge, {
    required bool allowDialog,
    bool reviewed = false,
  }) async {
    if (_disposed ||
        bridge != _incremental ||
        bridge.engine.scheduleMode == null)
      return;
    final before = jsonEncode(owner.workspace);
    final staged = jsonDecode(jsonEncode(owner._activeWorkspace)) as Obj;
    final binding = staged['cloud'] as Obj;
    final engine = bridge.engine;
    if (engine.reconcileRequired ||
        (binding['scheduleNamespace'] != null &&
            binding['scheduleNamespace'] != engine.scheduleMode!.namespace)) {
      throw const CloudException('迁移标识或恢复版本变化，暂停同步，请先核对本机副本');
    }
    if (!reviewed &&
        binding['scheduleNamespace'] == null &&
        _baseDigest(binding) != _cloudDigest(_local)) {
      _legacyReview = true;
      throw const CloudException(
        '其他设备已升级，检测到旧版未上传草稿，请先保留副本并核对',
        409,
        'review_required',
      );
    }
    applyRemoteScheduleToWorkspace(engine: engine, targetWorkspace: staged);
    final changed = [
      'data',
      'projects',
      'countdowns',
    ].any((key) => !sameSyncValue(staged[key], owner._activeWorkspace[key]));
    final cloud = _cloudWorkspace(staged);
    _readCloudWorkspace(cloud);
    binding['scheduleNamespace'] = engine.scheduleMode!.namespace;
    binding['scheduleBase'] = scheduleBaseline(engine, staged);
    binding['digest'] = _cloudDigest(cloud);
    if (changed ||
        !sameSyncValue(binding, owner.cloudBinding) ||
        owner.seq != staged['seq']) {
      // The sign-in dialog remains open while the very first migrated
      // snapshot loads. No local schedule has been published on this device.
      final firstPull =
          _firstMigratedLogin &&
          _cloudEmpty(_local) &&
          owner.ghost == null &&
          owner.queue == null;
      await _commit(
        before,
        staged,
        pull: changed,
        scheduleDelta:
            changed &&
            !reviewed &&
            !_firstMigratedLogin &&
            !_legacyReview &&
            !_recoveryReview &&
            engine.conflicts.isEmpty,
        allowDialog: allowDialog || firstPull || !changed,
      );
      _firstMigratedLogin = false;
      _durable = _cloudDigest(_local);
    }
    _scheduleDirty = false;
  }

  Future<void> reviewRecovery() => _runAfterCurrent(() async {
    final session = client;
    final bridge = _incremental;
    if (session == null ||
        bridge == null ||
        (!_legacyReview && !_recoveryReview))
      return;
    final file = owner.widget.store;
    if (file == null) return;
    final before = jsonEncode(owner.workspace);
    final scope = owner.activeScope;
    try {
      final backup = File(
        '${file.path}.conflict-${DateTime.now().microsecondsSinceEpoch}.json',
      );
      await backup.writeAsString(before, flush: true);
      if (await backup.readAsString() != before ||
          !owner.sameScope(scope) ||
          before != jsonEncode(owner.workspace))
        throw const _CalendarInvalidated();
      if (bridge.engine.reconcileRequired) {
        await bridge.engine.reconcileAfterLogin();
      } else if (_legacyReview) {
        await bridge.engine.sync();
      }
      if (before != jsonEncode(owner.workspace) || !owner.sameScope(scope))
        throw const _CalendarInvalidated();
      if (_legacyReview && bridge.engine.scheduleMode == null)
        throw const CloudException('未核实日程迁移，请稍后重试');
      if (bridge.engine.scheduleMode != null) {
        await _materializeScheduleFromBridge(
          bridge,
          allowDialog: true,
          reviewed: true,
        );
      }
      _legacyReview = _recoveryReview = false;
      _setStatus('已保存恢复前副本，请核对冲突与缺失记录');
      _schedule(_cloudDebounce);
    } catch (error) {
      if (await _handleExpiry(session, error)) return;
      _setStatus(_cloudError(error), canRetry: true);
    }
  });

  int get legacyNotes =>
      _docs(owner.notes)
          .where((doc) => doc['localOnly'] == true && doc['cloudId'] == null)
          .length;

  Future<void> importLegacyNotes(String reviewed) => _runAfterCurrent(() async {
    if (client == null ||
        _profile != client!.account ||
        _incrementalUnsupported ||
        _legacyReview ||
        _recoveryReview ||
        _needsReopen)
      return;
    if (reviewed != jsonEncode(owner.workspace)) {
      _setStatus('工作区已变化，请重新核对旧笔记', canRetry: true);
      return;
    }
    final staged = jsonDecode(jsonEncode(owner.notes)) as Obj;
    for (final doc in _docs(staged)) {
      if (doc['cloudId'] == null) doc.remove('localOnly');
    }
    try {
      await _commit(reviewed, {
        ...owner._activeWorkspace,
        'notes': staged,
      }, incremental: true);
      await _sync(manual: true);
    } catch (error) {
      _setStatus(_cloudError(error), canRetry: true);
      _schedule(_backoff);
    }
  });

  Future<void> migrateScheduleToIncremental({
    bool emptyOnly = false,
  }) => _runAfterCurrent(() async {
    final session = client;
    if (session == null ||
        _disposed ||
        _needsReopen ||
        conflict != null ||
        (emptyOnly && !canInitializeEmptySchedule)) {
      return;
    }
    final bridge = _ensureIncremental(session);
    if (bridge == null) return;
    try {
      _setStatus('正在升级日程同步…');
      await _sync(manual: true);
      if (_disposed ||
          client != session ||
          conflict != null ||
          _needsReopen ||
          _failures != 0 ||
          _legacyReview ||
          _recoveryReview ||
          _incrementalUnsupported ||
          _pendingSave ||
          _baseDigest(owner.cloudBinding!) != _cloudDigest(_local)) {
        return;
      }
      if (!scheduleCutoverActive) {
        // Recheck after the real server reads; a peer may have written while
        // the account panel was open. The cutover also verifies the snapshot.
        if (emptyOnly && !canInitializeEmptySchedule) return;
        final cutover = _ensureCutover(session);
        final before = jsonEncode(owner.workspace);
        await cutover.cutoverAndPull(
          bridge.engine,
          matchesLocal:
              (snap) =>
                  before == jsonEncode(owner.workspace) &&
                  !_disposed &&
                  client == session &&
                  owner.cloudBinding?['revision'] == snap.revision &&
                  (!emptyOnly ||
                      (snap.revision == 0 &&
                          _cloudEmpty(snap.workspace ?? _emptyCloud()))) &&
                  _cloudDigest(
                        _cloudWorkspace(snap.workspace ?? _emptyCloud()),
                      ) ==
                      _cloudDigest(_local),
        );
        if (before != jsonEncode(owner.workspace)) {
          _legacyReview = true;
          throw const CloudException('升级期间发生本机编辑，请先核对保留的草稿');
        }
      }
      if (_disposed || client != session) return;
      await _materializeScheduleFromBridge(bridge, allowDialog: true);
      _scheduleDirty = false;
      _failures = 0;
      _setStatus('已同步');
      _schedule(cloudForegroundPoll(session.origin));
    } catch (error) {
      if (await _handleExpiry(session, error)) return;
      _setStatus(_cloudError(error), canRetry: true);
    }
  });

  Future<void> resolveScheduleConflict(
    WorkspaceConflictDraft draft, {
    required bool keepLocal,
    String? selectedGroupId,
  }) => _runAfterCurrent(() async {
    final session = client;
    if (session == null || _disposed || _needsReopen) return;
    final bridge = _ensureIncremental(session);
    if (bridge == null) return;
    final before = jsonEncode(owner.workspace);
    try {
      if (_baseDigest(owner.cloudBinding!) != _cloudDigest(_local)) {
        throw const CloudException('日程已编辑，请在保存后重新核对');
      }
      await bridge.engine.resolveDraft(
        draft,
        keepLocal: keepLocal,
        selectedGroupId: selectedGroupId,
      );
      if (keepLocal) await bridge.engine.sync();
      if (before != jsonEncode(owner.workspace))
        throw const _CalendarInvalidated();
      if (_disposed || client != session || session.account != _profile) return;
      await _materializeScheduleFromBridge(bridge, allowDialog: true);
      _scheduleDirty = false;
      _failures = 0;
      _done();
      _schedule(_cloudDebounce);
    } catch (error) {
      if (await _handleExpiry(session, error)) return;
      _setStatus(_cloudError(error), canRetry: true);
      _schedule(_backoff);
    }
  });

  Future<void> resolveNoteConflict(
    WorkspaceConflictDraft reviewed, {
    required bool keepLocal,
  }) => _runAfterCurrent(() async {
    final session = client;
    if (session == null || _disposed || _needsReopen) return;
    final expectedScope = owner.activeScope;
    final bridge = _ensureIncremental(session);
    if (bridge == null) return;
    final stagedNotes = jsonDecode(jsonEncode(owner.notes)) as Obj;
    final before = jsonEncode(owner.workspace);
    try {
      final cloudId = reviewed.id;
      final current = bridge.noteConflicts[cloudId];
      if (current == null ||
          !sameSyncValue(current.toJson(), reviewed.toJson())) {
        throw const CloudException('此笔记的冲突内容已变化，请重新核对');
      }
      final known = _docs(stagedNotes).map((doc) => doc['cloudId']).toSet();
      await bridge.resolveNoteConflict(
        activeScope: expectedScope.scope,
        cloudId: cloudId,
        keepLocal: keepLocal,
        notesRoot: stagedNotes,
      );
      if (_disposed || client != session || !owner.sameScope(expectedScope))
        return;
      for (final doc in _docs(stagedNotes)) {
        final id = doc['cloudId'];
        if (id != null &&
            (id == cloudId || !known.contains(id)) &&
            !bridge.noteConflicts.containsKey(id)) {
          doc['syncDigest'] = _noteDigest(doc);
          doc['syncVersion'] = bridge.engine.record('note', id)?.version;
        }
      }
      await _commit(before, {
        ...owner._activeWorkspace,
        'notes': stagedNotes,
      }, incremental: true);
      if (!_disposed) notifyListeners();
      _schedule(_cloudDebounce);
    } catch (error) {
      if (await _handleExpiry(session, error)) return;
      _setStatus(_cloudError(error), canRetry: true);
      _schedule(_backoff);
    }
  });
  String get _profile => _profileKey(owner.cloudBinding);
  Obj get _local => owner.syncWorkspace;
  File? get _sessionFile {
    final file = owner.widget.store;
    return file == null ? null : File('${file.path}.cloud-session');
  }

  void _setStatus(String value, {bool canRetry = false}) {
    _pullAfterPanel = null;
    _status = value;
    _retryable = canRetry;
    if (!_disposed) notifyListeners();
  }

  Future<void> openPanel(BuildContext context) async {
    if (_panelOpen || _disposed) return;
    _panelOpen = true;
    ({_WorkspaceScope scope, CloudClient session})? connectCalendar;
    try {
      connectCalendar =
          await showDialog<({_WorkspaceScope scope, CloudClient session})>(
            context: context,
            builder: (_) => _CloudDialog(account: this),
          );
    } finally {
      _panelOpen = false;
      final session = _pullAfterPanel;
      _pullAfterPanel = null;
      if (!_disposed &&
          !_signOutPending &&
          session != null &&
          identical(session, client) &&
          session.account == _profile) {
        // Read again through the normal guarded sync path. The old response
        // may be obsolete after another device edits the same calendar.
        _setStatus('正在同步…');
        _schedule(_cloudDebounce);
      }
    }
    if (connectCalendar != null &&
        !_disposed &&
        !_signOutPending &&
        owner.mounted &&
        client == connectCalendar.session &&
        owner.sameScope(connectCalendar.scope)) {
      owner.openDeviceCalendar();
    }
  }

  Future<void> _runAfterCurrent(Future<void> Function() run) async {
    final scope = owner.activeScope;
    final session = client;
    while (!_disposed && _operation != null) {
      final inflight = _operation;
      if (inflight == null) break;
      try {
        await inflight;
      } catch (_) {}
    }
    if (_disposed || session != client || !owner.sameScope(scope)) return;
    await _run(run);
  }

  Future<void> _run(Future<void> Function() run, {bool polling = false}) async {
    if (_disposed || busy) return;
    _timer?.cancel();
    final operation = Future<void>.microtask(run);
    _operation = operation;
    _polling = polling;
    notifyListeners();
    try {
      await operation;
    } finally {
      _operation = null;
      _polling = false;
      if (!_disposed) {
        notifyListeners();
        refreshCalendarObservation();
      }
    }
  }

  bool get _readOnlyCalendarPolicy => _allowsReadOnlyCalendar();

  bool _allowsReadOnlyCalendar([DeviceCalendarSyncLedger? expected]) {
    final engine = _incremental?.engine;
    if (_disposed ||
        _signOutPending ||
        client == null ||
        client?.account != _profile ||
        engine == null ||
        engine.scheduleMode == null ||
        engine.epoch == null ||
        engine.reconcileRequired ||
        engine.conflicts.isNotEmpty ||
        conflict != null ||
        _legacyReview ||
        _recoveryReview ||
        _needsReopen ||
        owner._writeBlocked)
      return false;
    try {
      final ledger = owner.deviceCalendarLedger();
      return ledger != null &&
          ledger.automatic &&
          !ledger.writebackHalted &&
          ledger.readSourceKeys.isNotEmpty &&
          !ledger.needsWrite &&
          !ledger.propagateDeletes &&
          ledger.syncEpoch == _phoneEpoch(owner) &&
          (expected == null ||
              (ledger.deviceZone == expected.deviceZone &&
                  ledger.readSourceKeys.length ==
                      expected.readSourceKeys.length &&
                  ledger.readSourceKeys.containsAll(expected.readSourceKeys)));
    } catch (_) {
      return false;
    }
  }

  bool get _observedCalendarRouteOpen =>
      owner.mounted &&
      owner._cloudReadRouteOpen &&
      !_panelOpen &&
      owner.ghost == null &&
      owner.queue == null &&
      owner._phoneDecisions.isEmpty;

  Future<void> _checkObservedCalendar(CloudClient session) async {
    final access = await _calendarAccess();
    if (access['read'] != true ||
        client != session ||
        !_readOnlyCalendarPolicy ||
        !_observedCalendarRouteOpen) {
      throw const _CalendarInvalidated();
    }
  }

  // Subscribe only while the existing account has an authorized read-only
  // policy. The observer transports no event payload or credentials.
  void refreshCalendarObservation() {
    if (!Platform.isAndroid || _disposed) return;
    final want = _readOnlyCalendarPolicy;
    if (!want) _providerTimer?.cancel();
    if (want == _observingCalendar) return;
    _observingCalendar = want;
    unawaited(
      _deviceCalendarChannel
          .invokeMethod<bool>('observeChanges', want)
          .then((enabled) {
            if (want && enabled != true && _observingCalendar == want) {
              _observingCalendar = false;
            }
          })
          .catchError((Object _) {
            if (_observingCalendar == want) _observingCalendar = false;
          }),
    );
  }

  // Notifications and native content jobs enter the same serialized writer.
  // The job may keep the existing engine runnable while its Activity is stopped.
  void calendarProviderChanged() {
    if (!_observingCalendar || !_readOnlyCalendarPolicy) return;
    _providerTimer?.cancel();
    _providerTimer = Timer(_cloudDebounce, () {
      unawaited(syncObservedCalendar());
    });
  }

  Future<String> syncObservedCalendar() async {
    if (!_readOnlyCalendarPolicy) return 'blocked';
    _providerTimer?.cancel();
    final session = client!;
    var result = 'retry';
    await _runAfterCurrent(() async {
      if (!_readOnlyCalendarPolicy || client != session) return;
      if (!_observedCalendarRouteOpen) return;
      _observedRoundCompleted = false;
      try {
        await _checkObservedCalendar(session);
        // Revalidate the account and cached epoch before any background push.
        await _incremental!.engine.refresh();
        await _checkObservedCalendar(session);
      } catch (error) {
        await _handleExpiry(session, error);
        return;
      }
      await _sync(allowBackgroundReadOnly: true);
      // Phone imports are durable local edits. Push them promptly even when
      // the foreground polling timer is off.
      if (!_disposed &&
          client == session &&
          _readOnlyCalendarPolicy &&
          _scheduleDirty &&
          _failures == 0) {
        _observedRoundCompleted = false;
        await _sync(allowBackgroundReadOnly: true);
      }
      if (_observedRoundCompleted && !_scheduleDirty && _failures == 0) {
        result = 'complete';
      }
    });
    return client != session || !_readOnlyCalendarPolicy ? 'blocked' : result;
  }

  void pause() {
    _paused = true;
    _timer?.cancel();
  }

  void resume() {
    _paused = false;
    refreshCalendarObservation();
    if (_failures == 0) {
      _schedule(_cloudDebounce);
    } else {
      _schedule(_backoff);
    }
  }

  void _schedule(Duration delay) {
    if (_disposed ||
        _paused ||
        client == null ||
        conflict != null ||
        _legacyReview ||
        _recoveryReview ||
        _needsReopen ||
        owner._writeBlocked)
      return;
    _timer?.cancel();
    _timer = Timer(delay, () {
      if (busy) {
        _schedule(_cloudDebounce);
      } else {
        unawaited(_run(_sync, polling: true));
      }
    });
  }

  Duration get _backoff => Duration(
    seconds: math.min(60, 3 << math.min(5, math.max(0, _failures - 1))),
  );

  void localSaved(String raw) {
    if (client == null || _disposed) return;
    final saved = jsonDecode(raw) as Obj;
    final notesDigest = _digest([saved['notes'], saved['focus']]);
    if (_lastNotesDigest != notesDigest) {
      _lastNotesDigest = notesDigest;
      markNotesDirty();
    }
    final digest = _cloudDigest(_cloudWorkspace(saved));
    if (digest == _durable) return;
    _durable = digest;
    _pendingSave = true;
    if (scheduleCutoverActive) _scheduleDirty = true;
    if (_failures == 0) _schedule(_cloudDebounce);
  }

  Future<void> restore({bool calendarWake = false}) => _run(() async {
    final file = _sessionFile;
    if (file == null) return;
    _durable = _cloudDigest(_local);
    try {
      if (!await file.exists()) return;
      if (await file.length() > 8192) throw const FormatException();
      final encrypted = await file.readAsBytes();
      final clear = await _credentials.invokeMethod<Uint8List>(
        'open',
        encrypted,
      );
      final record = jsonDecode(utf8.decode(clear!));
      final session = CloudClient._(
        cloudOrigin(record['origin']),
        record['username'],
        record['token'],
      );
      if (!_cloudUsername.hasMatch(session.username) ||
          !_cloudKey.hasMatch(session._token) ||
          session.account != _profile) {
        throw const FormatException();
      }
      if (_disposed) return;
      client = session;
      owner._invalidateIdentity(clearSnackBar: false);
      if (calendarWake) _ensureIncremental(session);
      _setStatus('正在连接…');
      _schedule(Duration.zero);
    } catch (_) {
      _setStatus('请重新登录步调账号');
    }
  });

  Future<void> _saveSession(CloudClient session) async {
    final file = _sessionFile;
    if (file == null) throw const CloudException('无法保存登录状态');
    try {
      final encrypted = await _credentials.invokeMethod<Uint8List>(
        'seal',
        Uint8List.fromList(utf8.encode(jsonEncode(session._session))),
      );
      final temporary = File('${file.path}.tmp');
      await temporary.writeAsBytes(encrypted!, flush: true);
      await temporary.rename(file.path);
    } catch (_) {
      throw const CloudException('无法安全保存登录状态');
    }
  }

  Future<void> _removeSession() async {
    final file = _sessionFile;
    if (file != null && await file.exists()) await file.delete();
  }

  Future<void> signIn(
    Uri origin,
    String username,
    String accessKey,
    Future<String?> Function(bool canImport) confirmLocal,
  ) => _run(() async {
    if (client != null) return;
    CloudClient? session;
    try {
      _setStatus('正在登录…');
      final signingIn = await CloudClient.signIn(origin, username, accessKey);
      session = signingIn;
      _CloudVersion remote;
      var migrated = false;
      try {
        remote = await signingIn.request('GET');
      } on CloudException catch (error) {
        if (error.code != 409 || error.reason != 'workspace_migrated') rethrow;
        migrated = true;
        remote = (revision: 0, stamp: '', workspace: null);
      }
      await owner.saving;
      final before = jsonEncode(owner.workspace);
      final current = _local;
      final profiles = {...owner._cloudProfiles};
      final account = signingIn.account;
      final existing =
          _profile == account
              ? owner._activeWorkspace
              : profiles[account] as Obj?;
      Obj destination = existing ?? emptyCalendar();
      final hasSyncRows = !_cloudEmpty(current);
      final hasLocalContents =
          hasSyncRows ||
          owner.notes.isNotEmpty ||
          owner.focusData.isNotEmpty ||
          owner.deviceCalendars.isNotEmpty ||
          owner.sharedLinks.isNotEmpty;
      if (existing == null && _profile == _localProfile && hasLocalContents) {
        final canImport =
            !migrated &&
            hasSyncRows &&
            (remote.workspace == null || _cloudEmpty(remote.workspace!));
        final decision = await confirmLocal(canImport);
        if (decision == null) {
          _setStatus('仅本机');
          return;
        }
        if (decision == 'import' && canImport)
          destination = owner._activeWorkspace;
      }
      final switching = _profile != account;
      final adopt = identical(destination['data'], owner.data);
      if (switching && !adopt) profiles[_profile] = owner._activeWorkspace;
      profiles.remove(account);
      if (existing == null) {
        // A new account profile can use the confirmed local rows or the
        // remote rows. Local-only structures are never part of the upload.
        final base = remote.workspace ?? _emptyCloud();
        if (!adopt) destination = _withCloudRows(destination, base);
        destination = {
          ...destination,
          'cloud': _binding(signingIn, remote, base),
        };
      }
      destination = _protectLegacyNotes(destination);
      if (before != jsonEncode(owner.workspace) || _disposed)
        throw const _CalendarInvalidated();
      await _saveSession(signingIn);
      await _commit(
        before,
        destination,
        profiles: profiles,
        switchProfile: switching,
        sessionChanged: true,
        rotateReminder: true,
        incremental: !switching,
      );
      if (_disposed) return;
      client = signingIn;
      owner._desktopWidgets?.resume();
      _firstMigratedLogin = migrated && existing == null;
      session = null;
      _durable = _cloudDigest(_local);
      _failures = 0;
      _setStatus('已登录，正在同步…');
      _schedule(Duration.zero);
    } catch (error) {
      _setStatus(
        error is CloudException && error.code == 401
            ? '账号或登录口令错误'
            : _cloudError(error),
      );
    } finally {
      if (session != null) {
        // Cancelled binding and failed local commits must not resume a session.
        try {
          await _removeSession();
        } catch (_) {}
        try {
          await session.revoke();
        } catch (_) {}
      }
    }
  });

  // A conflict can suspend polling altogether. A rejected manual request
  // must lock the same workspace without waiting for a future poll.
  Future<bool> _handleExpiry(CloudClient session, Object error) async {
    final message = switch (error) {
      CloudException(code: 401) => error.message,
      IncrementalSyncException(statusCode: 401) => '登录已失效，请重新登录',
      _ => null,
    };
    if (message == null) return false;
    if (_disposed || !identical(session, client)) return true;
    client = null;
    conflict = null;
    _receipt = null;
    _failures = 0;
    try {
      await _removeSession();
    } catch (_) {}
    await _endSession();
    _setStatus(message);
    return true;
  }

  Future<void> _endSession() async {
    if (_disposed) return;
    // Reject late completions immediately. Rotating notifications must not
    // depend on the network or the previous user still being signed in.
    owner._invalidateIdentity();
    await owner._desktopWidgets?.suspend();
    if (owner.widget.store == null || owner._writeBlocked) return;
    try {
      await owner.saving;
      if (!_disposed && !owner._writeBlocked) {
        await _commit(
          jsonEncode(owner.workspace),
          owner._activeWorkspace,
          rotateReminder: true,
        );
      }
    } catch (_) {
      // The assistant remains locked. A failed write must not advance
      // the on-disk reminder generation or publish a different workspace.
      _needsReopen = true;
    }
  }

  // A foreground poll may start between the user's press and release. Queue
  // only behind automatic sync, never behind login or a manual decision.
  Future<void> signOut(CloudClient expected) async {
    if (!canSignOut || !identical(client, expected)) return;
    _signOutPending = true;
    notifyListeners();
    try {
      // Rechecks both the session and the workspace epoch after waiting.
      await _runAfterCurrent(_signOut);
    } finally {
      _signOutPending = false;
      if (!_disposed) notifyListeners();
    }
  }

  Future<void> _signOut() async {
    final session = client;
    try {
      if (await owner._desktopWidgets?.suspend() == false) {
        owner._desktopWidgets?.resume();
        _setStatus('无法清除桌面小组件内容，请重试退出');
        return;
      }
      await _removeSession();
    } catch (_) {
      owner._desktopWidgets?.resume();
      _setStatus('无法清除登录状态，请重试退出');
      return;
    }
    client = null;
    conflict = null;
    _receipt = null;
    _failures = 0;
    await _endSession();
    _setStatus('已退出，本机数据已保留');
    if (session == null) return;
    try {
      await session.revoke();
    } catch (_) {
      _setStatus('已在本机退出，联网后可联系管理员撤销旧会话');
    }
  }

  Future<void> openLocal() => _run(() async {
    if (client != null || _profile == _localProfile) return;
    try {
      await owner.saving;
      final profiles = {...owner._cloudProfiles};
      final local = profiles.remove(_localProfile) as Obj? ?? emptyCalendar();
      profiles[_profile] = owner._activeWorkspace;
      await _commit(
        jsonEncode(owner.workspace),
        local,
        profiles: profiles,
        switchProfile: true,
      );
      _durable = _cloudDigest(_local);
      owner._desktopWidgets?.resume();
      _setStatus('仅本机');
    } catch (error) {
      _setStatus(_cloudError(error));
    }
  });

  // Existing device notes are not part of "import this calendar".
  // New account notes are eligible. Old ones require a separate opt-in.
  Obj _protectLegacyNotes(Obj original) {
    if (original['cloud']?['notePolicy'] == 1) return original;
    final next = jsonDecode(jsonEncode(original)) as Obj;
    for (final doc in _docs((next['notes'] ?? {}) as Obj)) {
      if (doc['cloudId'] == null) doc['localOnly'] = true;
    }
    next['cloud']['notePolicy'] = 1;
    return next;
  }

  Obj _binding(CloudClient session, _CloudVersion version, Obj base) => {
    if (_profile == session.account && owner.cloudBinding?['notePolicy'] == 1)
      'notePolicy': 1,
    'origin': session.origin.toString(),
    'username': session.username,
    'revision': version.revision,
    'digest': _cloudDigest(base),
    'seq': base['seq'],
  };

  String? _baseDigest(Obj binding) {
    if (binding['digest'] case final String digest) return digest;
    // Previous releases kept the canonical snapshot in the binding.
    try {
      return _cloudDigest(_cloudWorkspace(jsonDecode(binding['base'])));
    } catch (_) {
      return null;
    }
  }

  Obj _withCloudRows(Obj target, Obj incoming) {
    // Only use rows from the selected profile. Legacy projects have a
    // numeric identity, independent of their displayed name or order.
    final localById = <int, Map?>{};
    for (final row in (target['projects'] as List).whereType<Map>()) {
      final id = row['idx'];
      if (id is int) localById[id] = localById.containsKey(id) ? null : row;
    }
    final projects = <Obj>[];
    final seen = <int>{};
    for (final row in List<Obj>.from(incoming['projects'])) {
      final id = row['idx'];
      if (id is! int || !seen.add(id)) {
        throw const FormatException('项目编号缺失或重复');
      }
      projects.add({...row, ...projectLocalFields(localById[id])});
    }
    final rows = List<Obj>.from(incoming['countdowns']);
    var next = math.max(target['seq'] as int, incoming['seq'] as int);
    for (final row in rows) {
      if (row['id'] is int) next = math.max(next, row['id'] as int);
    }
    return {
      ...target,
      ...incoming,
      'projects': projects,
      'countdowns': [
        for (final row in rows)
          if (row['id'] == null) {...row, 'id': ++next} else row,
      ],
      'seq': next,
    };
  }

  Future<void> _commit(
    String before,
    Obj active, {
    Obj? profiles,
    bool switchProfile = false,
    bool pull = false,
    bool allowDialog = true,
    bool sessionChanged = false,
    bool rotateReminder = false,
    bool scheduleDelta = false,
    bool incremental = false,
  }) async {
    final file = owner.widget.store;
    if (file == null) throw const CloudException('无法保存本机工作区');
    final scope = owner.activeScope;
    // Do not replace the visible workspace underneath the account dialog.
    // Keep only the pending session, never the candidate calendar or a write.
    if (pull &&
        !allowDialog &&
        _panelOpen &&
        !_disposed &&
        !_signOutPending &&
        !owner._cloudReadRouteOpen) {
      _setStatus('云端日程有更新，关闭账号窗口后自动同步');
      _pullAfterPanel = client;
      throw const _CalendarInvalidated();
    }
    final parked = profiles ?? owner._cloudProfiles;
    // A verified delta still invalidates the UI via pull. Preserve the
    // reminder marker only when every surviving local target has the
    // same cloud identity. Never carry it through a session change.
    final keepReminders =
        scheduleDelta &&
        !sessionChanged &&
        preservesScheduleTargets(owner._activeWorkspace, active);
    final nextActive =
        (switchProfile || rotateReminder || (pull && !keepReminders))
            ? {
              ...active,
              'reminderGeneration': PaceState._newReminderGeneration(),
            }
            : active;
    final raw = jsonEncode({
      ...nextActive,
      if (parked.isNotEmpty) 'cloudProfiles': parked,
    });
    bool current() =>
        !_disposed &&
        owner.sameScope(scope) &&
        !owner._writeBlocked &&
        (allowDialog ||
            (owner._cloudReadRouteOpen &&
                owner.ghost == null &&
                owner.queue == null)) &&
        jsonEncode(owner.workspace) == before;
    void publish() => owner._publishCloudWorkspace(
      nextActive,
      parked,
      switchProfile: switchProfile,
      pull: pull,
      sessionChanged: sessionChanged,
      incremental: incremental,
    );
    if (!await owner._writeWorkspace(
      file,
      raw,
      current: current,
      publish: publish,
      cloudCommit: true,
    )) {
      throw const CloudException('本机保存失败，同步已暂停');
    }
  }

  Future<void> _syncPhone(
    WorkspaceSyncBridge bridge, {
    bool allowBackgroundReadOnly = false,
  }) async {
    if (_disposed ||
        (_paused && (!allowBackgroundReadOnly || !_readOnlyCalendarPolicy)) ||
        owner._phoneRunning ||
        _legacyReview ||
        _recoveryReview ||
        owner._writeBlocked ||
        owner.ghost != null ||
        owner.queue != null ||
        !owner._cloudReadRouteOpen ||
        client?.account != owner.profileKey ||
        bridge != _incremental ||
        bridge.engine.scheduleMode == null ||
        bridge.engine.reconcileRequired ||
        bridge.engine.conflicts.isNotEmpty ||
        bridge.engine.outbox.isNotEmpty ||
        _scheduleDirty ||
        _baseDigest(owner.cloudBinding!) != _cloudDigest(_local))
      return;
    final scope = owner.activeScope;
    owner._phoneRunning = true;
    try {
      final ledger = owner.deviceCalendarLedger();
      if (ledger == null ||
          !ledger.automatic ||
          (allowBackgroundReadOnly &&
              (ledger.needsWrite || ledger.propagateDeletes)))
        return;
      final round = _PhoneRound(
        owner,
        ledger,
        bridge.engine,
        allowBackgroundReadOnly: allowBackgroundReadOnly,
      );
      round.decisions.addAll(owner._phoneDecisions);
      owner._clearPhoneReview();
      final report = await round.run();
      if (_disposed || !owner.sameScope(scope)) return;
      if (allowBackgroundReadOnly && !ledger.writebackHalted) {
        _observedRoundCompleted = true;
      }
      owner._phoneReport = report;
      owner._phoneDifferences = round.differences;
      owner._phoneEchoRows = round.echoRows;
      if (ledger.writebackHalted || round.held > 0) {
        _syncWarning = '手机日历有待核对项，请打开手机日历查看';
      } else if (_scheduleDirty) {
        _syncWarning = '手机日历变更已保存，等待同步';
      }
    } on _CalendarInvalidated {
      if (!_disposed && owner.sameScope(scope)) {
        owner._phoneReport = '工作区已变化，已停止本轮手机日历同步。';
      }
    } catch (_) {
      if (!_disposed && owner.sameScope(scope)) {
        _syncWarning = owner._phoneReport = '手机日历未完成读回核对，保留本机原件，请核对来源及权限。';
      }
    } finally {
      owner._phoneRunning = false;
    }
  }

  Future<void> _sync({
    bool manual = false,
    bool allowBackgroundReadOnly = false,
  }) async {
    final session = client;
    if (session == null ||
        _needsReopen ||
        session.account != _profile ||
        _disposed)
      return;
    _pendingSave = false;
    var next = cloudForegroundPoll(session.origin);
    try {
      await owner.saving;
      if (allowBackgroundReadOnly) await _checkObservedCalendar(session);
      if (_receipt != null) await _saveReceipt();
      final local = _local;
      final localDigest = _cloudDigest(local);
      if (localDigest != _durable || owner._writeBlocked) {
        throw const CloudException('本机更改尚未保存，同步已暂停');
      }
      _syncWarning = null;
      if (owner.cloudBinding?['notePolicy'] != 1) {
        await _commit(
          jsonEncode(owner.workspace),
          _protectLegacyNotes(owner._activeWorkspace),
          incremental: true,
        );
      }
      final existingBridge = _ensureIncremental(session);
      if (existingBridge?.engine.reconcileRequired == true) {
        _recoveryReview = true;
        _setStatus('云端恢复后需先核对，暂停上传本机草稿');
        return;
      }
      if (existingBridge != null && scheduleCutoverActive) {
        final binding = owner.cloudBinding!;
        if (binding['scheduleNamespace'] != null &&
            binding['scheduleNamespace'] !=
                existingBridge.engine.scheduleMode!.namespace) {
          throw const CloudException('迁移标识不一致，已停止上传，请核对本机副本');
        }
        if (binding['scheduleNamespace'] != null &&
            (_scheduleDirty ||
                _baseDigest(binding) != localDigest ||
                owner.projects.any(
                  (p) =>
                      p['cloudGroupIds'] != null &&
                      binding['scheduleBase']?['schedule_project:${p['cloudId']}']?['digest'] !=
                          scheduleRowDigest(p),
                ))) {
          final staged = jsonDecode(jsonEncode(owner._activeWorkspace)) as Obj;
          if (prepareScheduleIdentities(staged)) {
            await _commit(
              jsonEncode(owner.workspace),
              staged,
              incremental: true,
            );
          }
          if (allowBackgroundReadOnly) await _checkObservedCalendar(session);
          _scheduleDirty = false;
          await pushLocalScheduleDiff(
            engine: existingBridge.engine,
            localWorkspace: staged,
            baseline: Obj.from(binding['scheduleBase'] as Map? ?? const {}),
          );
        }
        if (_cloudDigest(_local) != localDigest)
          throw const _CalendarInvalidated();
        await _syncIncremental(session);
        if (_disposed || client != session || session.account != _profile)
          return;
        if (_scheduleDirty || _cloudDigest(_local) != localDigest) {
          throw const _CalendarInvalidated();
        }
        await _materializeScheduleFromBridge(
          existingBridge,
          allowDialog: manual,
        );
        await _syncPhone(
          existingBridge,
          allowBackgroundReadOnly: allowBackgroundReadOnly,
        );
        _done();
        return;
      }
      final _CloudVersion remote;
      try {
        remote = await session.request('GET');
      } on CloudException catch (error) {
        if (error.reason != 'workspace_migrated' || existingBridge == null)
          rethrow;
        if (_baseDigest(owner.cloudBinding!) != localDigest ||
            _cloudDigest(_local) != localDigest) {
          _legacyReview = true;
          _setStatus('其他设备已升级，旧版未上传修改仍保留在本机，请核对后再继续');
          return;
        }
        await _syncIncremental(session);
        if (!scheduleCutoverActive)
          throw const CloudException('已升级账号尚未核实新日程，请重试');
        if (_cloudDigest(_local) != localDigest)
          throw const _CalendarInvalidated();
        await _materializeScheduleFromBridge(
          existingBridge,
          allowDialog: manual,
        );
        await _syncPhone(
          existingBridge,
          allowBackgroundReadOnly: allowBackgroundReadOnly,
        );
        _done();
        return;
      }
      if (_disposed || client != session || session.account != _profile) return;
      if (_cloudDigest(_local) != localDigest)
        throw const _CalendarInvalidated();
      final cloud = remote.workspace ?? _emptyCloud();
      final remoteDigest = _cloudDigest(cloud);
      final binding = owner.cloudBinding!;
      final base = _baseDigest(binding);
      final oldRevision = binding['revision'];
      final localChanged = base != localDigest;
      final remoteChanged = base != remoteDigest;
      final rollback =
          oldRevision is! int ||
          remote.revision < oldRevision ||
          (remote.revision == oldRevision && remoteChanged);
      if (localDigest != remoteDigest &&
          (rollback || base == null || (localChanged && remoteChanged))) {
        conflict = (local: local, remote: remote);
        _setStatus('同步冲突，两端数据已保留');
        return;
      }
      final before = jsonEncode(owner.workspace);
      if (localDigest != remoteDigest && localChanged) {
        await _push(session, local, remote);
      } else if (localDigest != remoteDigest ||
          binding['digest'] != remoteDigest ||
          remote.revision != oldRevision) {
        final pull = localDigest != remoteDigest;
        final target =
            pull
                ? _withCloudRows(owner._activeWorkspace, cloud)
                : owner._activeWorkspace;
        await _commit(
          before,
          {...target, 'cloud': _binding(session, remote, cloud)},
          pull: pull,
          allowDialog: manual || !pull,
        );
      }
      if (conflict == null) await _syncIncremental(session);
      _done();
    } on _CalendarInvalidated catch (error) {
      _needsReopen = error.uncertain;
      if (_needsReopen) _setStatus('本机读回未核实，请重开步调');
      // A stale response does not change the session's polling interval.
      if (_pendingSave) next = _cloudDebounce;
    } on CloudException catch (error) {
      if (await _handleExpiry(session, error)) return;
      if (error.code == 409 && error.reason == 'workspace_migrated') {
        // A concurrent migration between GET and PUT is never permission
        // to overwrite the local draft or retry the legacy upload.
        _legacyReview = true;
        _setStatus('其他设备已升级，未提交的日程保留在本机，请先核对');
      } else if (error.reason == 'review_required') {
        _setStatus(error.message);
      } else if (isRejectedScheduleWrite(error.code, error.reason)) {
        _failures++;
        next = _cloudPoll;
        _setStatus(error.message, canRetry: true);
      } else if (error.code == 409) {
        next = _cloudDebounce;
      } else {
        _failures++;
        next = _backoff;
        _setStatus(error.message, canRetry: true);
      }
    } catch (error) {
      if (await _handleExpiry(session, error)) return;
      _failures++;
      next = _backoff;
      _setStatus(_cloudError(error), canRetry: true);
    } finally {
      _schedule(_pendingSave && _failures == 0 ? _cloudDebounce : next);
    }
  }

  Future<void> _push(
    CloudClient session,
    Obj local,
    _CloudVersion expected,
  ) async {
    final upload = {
      ...local,
      'seq': math.max(
        local['seq'] as int,
        expected.workspace?['seq'] as int? ?? 0,
      ),
    };
    final written = await session.request('PUT', {
      'revision': expected.revision,
      'stamp': expected.stamp,
      'workspace': upload,
    });
    if (_disposed || client != session || session.account != _profile) {
      throw const _CalendarInvalidated();
    }
    if (written.revision != expected.revision + 1 ||
        written.workspace == null ||
        _cloudDigest(written.workspace!) != _cloudDigest(upload)) {
      throw const CloudException('云端回执未核实，请重试');
    }
    // A save during the upload belongs to the next round. Persist the receipt
    // alongside the latest visible workspace, never the uploaded snapshot.
    _receipt = _binding(session, written, upload);
    await _saveReceipt();
    if (_cloudDigest(_local) != _cloudDigest(upload)) _pendingSave = true;
  }

  Future<void> _saveReceipt() async {
    await owner.saving;
    if (_disposed) return;
    await _commit(jsonEncode(owner.workspace), {
      ...owner._activeWorkspace,
      'seq': math.max(owner.seq, _receipt!['seq'] as int),
      'cloud': _receipt,
    });
    _receipt = null;
  }

  Future<void> retry() => _run(() => _sync(manual: true));

  Future<void> resolve(
    _CloudConflict reviewed, {
    required bool useCloud,
  }) => _run(() async {
    final session = client;
    if (session == null || conflict != reviewed || _needsReopen) return;
    final local = _local;
    final before = jsonEncode(owner.workspace);
    try {
      await owner.saving;
      final remote = await session.request('GET');
      if (_disposed || client != session || session.account != _profile) return;
      if (remote.stamp != reviewed.remote.stamp ||
          remote.revision != reviewed.remote.revision ||
          _cloudDigest(local) != _cloudDigest(reviewed.local) ||
          before != jsonEncode(owner.workspace)) {
        conflict = null;
        await _sync(manual: true);
        return;
      }
      final file = owner.widget.store!;
      final archive = File(
        '${file.path}.conflict-${DateTime.now().microsecondsSinceEpoch}.json',
      );
      await archive.writeAsString(
        jsonEncode({
          'account': owner.cloudBinding,
          'localWorkspace': owner._activeWorkspace,
          'cloudWorkspace': remote.workspace,
          'cloudRevision': remote.revision,
        }),
        flush: true,
      );
      if (before != jsonEncode(owner.workspace))
        throw const _CalendarInvalidated();
      if (useCloud) {
        final cloud = remote.workspace ?? _emptyCloud();
        await _commit(before, {
          ..._withCloudRows(owner._activeWorkspace, cloud),
          'cloud': _binding(session, remote, cloud),
        }, pull: true);
      } else {
        if (_cloudDigest(local) != _durable)
          throw const CloudException('请先保存本机更改');
        await _push(session, local, remote);
      }
      conflict = null;
      _failures = 0;
      _setStatus('已同步，冲突副本已存到本机');
      _schedule(_cloudDebounce);
    } catch (error) {
      if (await _handleExpiry(session, error)) return;
      _setStatus(_cloudError(error), canRetry: true);
    }
  });

  @override
  void dispose() {
    _disposed = true;
    _timer?.cancel();
    _providerTimer?.cancel();
    if (Platform.isAndroid && _observingCalendar) {
      _observingCalendar = false;
      unawaited(
        _deviceCalendarChannel
            .invokeMethod<bool>('observeChanges', false)
            .then<void>((_) {})
            .catchError((Object _) {}),
      );
    }
    _incremental?.abort();
    _cutover?.abort();
    client?.abort();
    super.dispose();
  }
}

String _cloudError(Object error) => switch (error) {
  CloudException() => error.message,
  IncrementalSyncException() => error.message,
  _CalendarInvalidated() => error.uncertain ? '本机读回未核实，请重开步调' : '本机数据刚刚有更新，请重试',
  FormatException() => '同步数据或服务地址格式无效',
  HandshakeException() => '无法验证云服务器证书，数据保存在本机',
  _ => '暂时无法连接，数据保存在本机',
};

extension CloudView on PaceState {
  Obj get syncWorkspace => _cloudWorkspace(_activeWorkspace);

  Widget cloudButton() => ListenableBuilder(
    listenable: _cloud,
    builder:
        (context, _) => IconButton(
          tooltip: '步调账号 · ${_cloud.status}',
          onPressed: () => _cloud.openPanel(context),
          icon: Icon(
            _cloud.hasAnyConflict
                ? Icons.cloud_off_outlined
                : _cloud.client == null
                ? Icons.cloud_outlined
                : Icons.cloud_done_outlined,
            color:
                _cloud.hasAnyConflict || _cloud.canRetry
                    ? Theme.of(context).colorScheme.error
                    : null,
          ),
        ),
  );
}

class _CloudDialog extends StatefulWidget {
  const _CloudDialog({required this.account});
  final _CloudAccount account;
  @override
  State<_CloudDialog> createState() => _CloudDialogState();
}

class _CloudDialogState extends State<_CloudDialog> {
  _CloudAccount get account => widget.account;
  late final TextEditingController server, username;
  final password = TextEditingController();
  String? error;
  bool advanced = false;

  @override
  void initState() {
    super.initState();
    final current = account.owner.cloudBinding;
    server = TextEditingController(
      text: current?['origin'] ?? cloudDefaultOrigin,
    );
    username = TextEditingController(text: current?['username'] ?? '');
  }

  @override
  void dispose() {
    server.dispose();
    username.dispose();
    password.dispose();
    super.dispose();
  }

  Future<void> register() async {
    final scope = account.owner.activeScope;
    if (account.busy || account.client != null) return;
    final Uri origin;
    try {
      origin = cloudOrigin(server.text);
    } on FormatException {
      setState(() {
        advanced = true;
        error = '请先填写并核对 HTTPS 服务器地址。';
      });
      return;
    }
    password.clear();
    setState(() => error = null);
    final created = await _workspaceDialog<({String name, String? key})>(
      context: context,
      owner: account.owner,
      barrierDismissible: false,
      builder:
          (_) => _RegisterCloud(
            origin: origin,
            showServer:
                advanced ||
                cloudDefaultOrigin.isEmpty ||
                origin != cloudOrigin(cloudDefaultOrigin),
          ),
    );
    if (!mounted ||
        created == null ||
        account.busy ||
        account.client != null ||
        !account.owner.sameScope(scope))
      return;
    username.text = created.name;
    if (created.key case final String key) {
      await account.signIn(origin, created.name, key, confirmLocal);
    }
  }

  void login() {
    try {
      final origin = cloudOrigin(server.text);
      final user = username.text.trim();
      final key = password.text;
      if (!_cloudUsername.hasMatch(user) || !_cloudPassword.hasMatch(key)) {
        throw const FormatException('请输入有效账号和密码（或原登录口令）');
      }
      setState(() => error = null);
      password.clear();
      unawaited(account.signIn(origin, user, key, confirmLocal));
    } on FormatException catch (problem) {
      setState(() {
        advanced = server.text.isEmpty || advanced;
        error = problem.message;
      });
    }
  }

  Future<String?> confirmLocal(bool canImport) {
    if (!mounted) return Future.value();
    return showDialog<String>(
      context: context,
      builder:
          (dialog) => AlertDialog(
            title: const Text('保留现有本机数据'),
            content: Text(
              canImport
                  ? '此设备已有日程、任务、项目或倒数日。你可以把这些内容加入账号，或将原工作区留在本机。笔记、附件和旧版助手历史始终留在本机，不会自动归入此账号。'
                  : '打开账号工作区后，原工作区和旧版助手历史会留在本机。退出登录后可以打开原工作区。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog),
                child: const Text('取消'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialog, 'separate'),
                child: const Text('保留为本机工作区'),
              ),
              if (canImport)
                FilledButton(
                  onPressed: () => Navigator.pop(dialog, 'import'),
                  child: const Text('将本机日程加入账号'),
                ),
            ],
          ),
    );
  }

  String _summary(Obj value) {
    final data = value['data'] as List<Obj>;
    final projects = value['projects'] as List<Obj>;
    final countdowns = value['countdowns'] as List<Obj>;
    final names = [
      ...data.map((row) => row['t']),
      ...projects.map((row) => row['name']),
      ...countdowns.map((row) => row['title']),
    ];
    return '${data.length} 条日程及任务，${projects.length} 个项目，${countdowns.length} 个倒数日'
        '${names.isEmpty ? '' : '\n${names.take(5).join('、')}'}';
  }

  Future<void> review(_CloudConflict conflict) async {
    final owner = account.owner;
    final scope = owner.activeScope;
    final choice = await _workspaceDialog<bool>(
      owner: owner,
      context: context,
      builder:
          (dialog) => AlertDialog(
            title: const Text('处理同步冲突'),
            content: SingleChildScrollView(
              child: Text(
                '本机  ${_summary(conflict.local)}\n\n'
                '云端  ${_summary(conflict.remote.workspace ?? _emptyCloud())}\n\n'
                '选择同步版本后，两份副本会保存到本机的步调数据目录。',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog),
                child: const Text('稍后处理'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialog, true),
                child: const Text('同步云端版本'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialog, false),
                child: const Text('同步本机版本'),
              ),
            ],
          ),
    );
    if (choice != null && mounted && owner.sameScope(scope)) {
      await account.resolve(conflict, useCloud: choice);
    }
  }

  Future<void> _confirmBoundary({required bool recover}) async {
    final session = account.client;
    final owner = account.owner;
    final expected = owner.activeScope;
    final yes = await _workspaceDialog<bool>(
      owner: owner,
      context: context,
      builder:
          (ctx) => AlertDialog(
            title: Text(recover ? '先保留本机草稿' : '确认升级测试账号日程'),
            content: Text(
              recover
                  ? '将在本机保存当前完整副本，然后拉取云端版本。旧版未提交内容可从该副本核对。恢复后请重新核对系统日历映射。'
                  : '仅供合成测试账号使用。请确认所有设备已保留离线草稿并已完成同步。升级后旧版将无法再同步本账号日程，现有分组只能在末尾追加。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: Text(recover ? '保存副本并核对' : '已确认，升级测试账号'),
              ),
            ],
          ),
    );
    if (!mounted ||
        yes != true ||
        account.client != session ||
        !owner.sameScope(expected))
      return;
    if (recover) {
      await account.reviewRecovery();
    } else {
      await account.migrateScheduleToIncremental();
    }
  }

  Future<void> _confirmLegacyNotes(CloudClient session) async {
    final owner = account.owner;
    final scope = owner.activeScope;
    final reviewed = jsonEncode(owner.workspace);
    final approved = await _workspaceDialog<bool>(
      owner: owner,
      context: context,
      builder:
          (dialog) => AlertDialog(
            title: const Text('将旧笔记加入当前账号？'),
            content: Text(
              '确认这些本机旧笔记属于你。将把共 ${account.legacyNotes} 篇笔记的正文与附件上传至 ${session.origin} 的 ${session.username}，该账号的其他设备也能读取。取消后仍仅保留在本机。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialog, true),
                child: const Text('确认上传旧笔记'),
              ),
            ],
          ),
    );
    if (approved == true &&
        mounted &&
        owner.sameScope(scope) &&
        session == account.client) {
      await account.importLegacyNotes(reviewed);
    }
  }

  Future<void> reviewScheduleConflict(WorkspaceConflictDraft draft) async {
    String label(Map<String, dynamic>? payload, bool deleted) {
      if (deleted || payload == null) return '（已删除）';
      final fields = payload['fields'] as Map?;
      final text =
          (fields?['t'] ?? fields?['name'] ?? fields?['title'] ?? '')
              .toString()
              .trim();
      final groups = payload['groups'] as List?;
      final labels =
          groups?.map((g) => g['name']) ?? (fields?['groups'] as List?);
      final name = text.isEmpty ? '（无标题记录）' : text;
      return labels == null ? name : '$name\n分组　${labels.join('、')}';
    }

    final owner = account.owner;
    final scope = owner.activeScope;
    final before = _cloudDigest(owner.syncWorkspace);
    final keepLocal = await _workspaceDialog<bool>(
      owner: owner,
      context: context,
      builder:
          (dialog) => AlertDialog(
            title: const Text('处理增量日程冲突'),
            content: SingleChildScrollView(
              child: Text(
                '本地草稿：${label(draft.localPayload, draft.localDeleted)}\n\n'
                '云端最新：${label(draft.remoteRecord?.payload, draft.remoteRecord?.deleted == true)}'
                '${draft.kind == SyncRecordKind.scheduleProject && draft.remoteRecord?.payload?['group_schema'] == 2 && !draft.localDeleted ? '\n保留本地项目字段时仍使用云端当前分组。请在解决冲突后重新核对分组改动。' : ''}',
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(dialog),
                child: const Text('稍后处理'),
              ),
              TextButton(
                onPressed: () => Navigator.pop(dialog, false),
                child: const Text('采用云端版本'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(dialog, true),
                child: const Text('保留本地草稿'),
              ),
            ],
          ),
    );
    if (keepLocal != null && mounted) {
      if (!owner.sameScope(scope)) return;
      if (before != _cloudDigest(owner.syncWorkspace)) {
        account._setStatus('工作区已变化，请重新核对冲突', canRetry: true);
        return;
      }
      String? group;
      final projectId = draft.localPayload?['project_id'];
      final fields = draft.localPayload?['fields'];
      if (keepLocal &&
          draft.kind == SyncRecordKind.scheduleItem &&
          projectId is String &&
          fields is Map &&
          (fields['task'] == true || fields['d'] == null)) {
        final rec = account._incremental?.engine.record(
          SyncRecordKind.scheduleProject,
          projectId,
        );
        if (rec?.payload?['group_schema'] == 2) {
          final groups = rec!.payload!['groups'] as List;
          final suggested = draft.localPayload?['group_id'];
          group = await _workspaceDialog<String>(
            context: context,
            owner: owner,
            builder:
                (ctx) => AlertDialog(
                  scrollable: true,
                  title: const Text('核对本地草稿的目标分组'),
                  content: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text('请选择当前分组。原标识已不存在时请手动指定。'),
                      for (var i = 0; i < groups.length; i++)
                        ListTile(
                          title: Text('${i + 1} · ${groups[i]['name']}'),
                          subtitle:
                              groups[i]['id'] == suggested
                                  ? const Text('与原分组标识一致')
                                  : null,
                          onTap:
                              () =>
                                  Navigator.pop(ctx, groups[i]['id'] as String),
                        ),
                    ],
                  ),
                  actions: [
                    TextButton(
                      onPressed: () => Navigator.pop(ctx),
                      child: const Text('暂不处理'),
                    ),
                  ],
                ),
          );
          if (!mounted ||
              group == null ||
              !owner.sameScope(scope) ||
              account._incremental?.engine
                      .record(SyncRecordKind.scheduleProject, projectId)
                      ?.version !=
                  rec.version ||
              before != _cloudDigest(owner.syncWorkspace))
            return;
        }
      }
      await account.resolveScheduleConflict(
        draft,
        keepLocal: keepLocal,
        selectedGroupId: group,
      );
    }
  }

  @override
  Widget build(BuildContext context) => ListenableBuilder(
    listenable: account,
    builder: (context, _) {
      final session = account.client;
      final busy = account.busy;
      final conflict = account.conflict;
      final draft = account.scheduleConflicts.values.firstOrNull;
      final owner = account.owner;
      final scope = owner.activeScope;
      final source = owner.cloudBinding?['username'];
      // The panel outlives a session. A delayed action must neither open an
      // old prompt nor pick up a different conflict from the next session.
      VoidCallback? decision(VoidCallback open) {
        if (busy || session == null) return null;
        return () {
          if (!mounted ||
              !owner.mounted ||
              !owner.sameScope(scope) ||
              account.client != session ||
              account.busy ||
              ModalRoute.of(context)?.isCurrent != true) {
            return;
          }
          open();
        };
      }

      return PopScope(
        canPop: !busy || session != null,
        child: AlertDialog(
          title: const Text('步调账号'),
          content: SingleChildScrollView(
            child: SizedBox(
              width: 375,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (session == null) ...[
                    Text(
                      source == null
                          ? '在其他设备登录同一账号，即可同步日程。'
                          : '此设备保留着 $source 的内容。切换账号后，各自的内容仍分开保存。',
                    ),
                    TextField(
                      controller: username,
                      enabled: !busy,
                      decoration: const InputDecoration(labelText: '账号'),
                      autocorrect: false,
                      enableSuggestions: false,
                    ),
                    TextField(
                      controller: password,
                      enabled: !busy,
                      obscureText: true,
                      decoration: const InputDecoration(labelText: '密码'),
                      enableSuggestions: false,
                      autocorrect: false,
                      onSubmitted: busy ? null : (_) => login(),
                    ),
                    if (advanced || server.text.isEmpty)
                      TextField(
                        controller: server,
                        enabled: !busy,
                        decoration: const InputDecoration(
                          labelText: 'HTTPS 服务器地址',
                        ),
                        keyboardType: TextInputType.url,
                        autocorrect: false,
                      ),
                    Align(
                      alignment: Alignment.centerLeft,
                      child: TextButton(
                        onPressed: busy ? null : register,
                        child: const Text('注册账号'),
                      ),
                    ),
                    if (server.text.isNotEmpty || advanced)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton(
                          onPressed:
                              busy
                                  ? null
                                  : () => setState(() => advanced = !advanced),
                          child: Text(advanced ? '收起高级设置' : '高级设置'),
                        ),
                      ),
                    if (_cloudTestCertificate.isNotEmpty)
                      const Text('本机联调构建，请使用合成测试数据和专用账号。'),
                  ] else ...[
                    Text(
                      session.username,
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 8),
                    Text(
                      account.scheduleCutoverActive
                          ? '日程、任务、项目、倒数日、账号笔记和已完成的专注记录会自动同步。'
                          : '日程、任务、项目和倒数日会自动同步；支持的服务也会同步新建笔记和已完成的专注记录。',
                    ),
                    Text(
                      account._incremental?.engine.assistantHistory == true &&
                              account.owner.widget.assistant
                                  is AssistantHistoryClient
                          ? '新对话、已确认的操作记录和记忆也会在同账号设备间同步。旧笔记、旧对话、未确认预览与模型设置保存在本机。'
                          : '当前服务尚未启用助手同步。旧笔记、助手对话与模型设置保存在本机。',
                    ),
                    if (!account._incrementalUnsupported &&
                        account.legacyNotes > 0 &&
                        !account._legacyReview &&
                        !account._recoveryReview)
                      TextButton(
                        onPressed: decision(() => _confirmLegacyNotes(session)),
                        child: const Text('将本机旧笔记加入账号'),
                      ),
                    if (Platform.isAndroid || _appleHost) ...[
                      const SizedBox(height: 12),
                      FilledButton.icon(
                        onPressed: decision(
                          () => Navigator.pop(context, (
                            scope: scope,
                            session: session,
                          )),
                        ),
                        icon: const Icon(Icons.event_available_outlined),
                        label: Text(_appleHost ? '连接系统日历' : '连接手机日历'),
                      ),
                    ],
                    if (account.canMigrateSchedule &&
                        !account.canInitializeEmptySchedule)
                      Align(
                        alignment: Alignment.centerLeft,
                        child: TextButton(
                          onPressed: decision(
                            () => _confirmBoundary(recover: false),
                          ),
                          child: const Text('升级旧日历数据'),
                        ),
                      ),
                  ],
                  const SizedBox(height: 12),
                  Text(
                    error ?? account.status,
                    key: const ValueKey('cloud-status'),
                  ),
                  if (busy) const LinearProgressIndicator(),
                  if (conflict != null)
                    TextButton(
                      onPressed: decision(() {
                        if (account.conflict == conflict) review(conflict);
                      }),
                      child: const Text('查看冲突'),
                    ),
                  if (account._legacyReview || account._recoveryReview)
                    TextButton(
                      onPressed: decision(
                        () => _confirmBoundary(recover: true),
                      ),
                      child: const Text('核对本机副本'),
                    ),
                  if (draft != null)
                    TextButton(
                      onPressed: decision(() {
                        if (identical(
                          account.scheduleConflicts.values.firstOrNull,
                          draft,
                        )) {
                          reviewScheduleConflict(draft);
                        }
                      }),
                      child: const Text('查看日程冲突'),
                    ),
                  if (session == null && account._profile != _localProfile)
                    TextButton(
                      onPressed: busy ? null : account.openLocal,
                      child: const Text('打开本机工作区'),
                    ),
                ],
              ),
            ),
          ),
          actions: [
            TextButton(
              onPressed:
                  busy && session == null ? null : () => Navigator.pop(context),
              child: const Text('关闭'),
            ),
            if (session != null)
              TextButton(
                onPressed:
                    account.canSignOut ? () => account.signOut(session) : null,
                child: const Text('退出登录'),
              ),
            if (session == null)
              FilledButton(
                onPressed: busy ? null : login,
                child: const Text('登录'),
              ),
            if (account.canRetry && conflict == null)
              FilledButton(
                onPressed: busy ? null : account.retry,
                child: const Text('重试'),
              ),
          ],
        ),
      );
    },
  );
}
