part of 'main.dart';

class _CalendarInvalidated implements Exception {
  const _CalendarInvalidated({this.uncertain = false});
  final bool uncertain;
}

class _Assistant extends StatefulWidget {
  // Never reuse a draft, focus node or pending gesture across identities.
  _Assistant({required this.owner, required this.active, required this.scope})
    : super(key: ValueKey((scope.scope, scope.epoch)));
  final bool active;
  final PaceState owner;
  final _WorkspaceScope scope;
  @override
  State<_Assistant> createState() => _AssistantState();
}

class _AssistantState extends State<_Assistant> {
  PaceState get app => widget.owner;
  final draft = TextEditingController();
  final focus = FocusNode();
  final scroll = ScrollController();
  final selected = <int>{};
  final reversals = <int, ({Obj? before, String label})>{};
  String appliedState = '';
  List<Obj> messages = [], memories = [];
  List<String> threads = [];
  String thread = '', error = '', baseline = '';
  Obj? plan;
  Obj? _pickedCancellationPlan;
  _CalendarQueryContext? _calendarQuery;
  _CalendarReview? _calendarReview;
  _WorkspaceScope? _reversalsScope;
  bool busy = false, reviewing = false;
  String _agentPhase = '';
  int _agentStep = 0, _agentGeneration = 0;
  Stopwatch? _agentClock;
  Timer? _agentTicker;
  Completer<void>? _stopSignal;
  bool _stopEnabled = false;
  bool _metadataApprovalPending = false, _metadataApprovalInvalidated = false;
  _AgentNoteChoice? _noteChoice;
  bool _notePickerPending = false, _notePickerInvalidated = false;
  int _draftRevision = 0;
  String _lastDraftText = '';

  void _trackDraft() {
    if (draft.text != _lastDraftText) {
      _lastDraftText = draft.text;
      _draftRevision++;
    }
  }

  void _stopWaiting() {
    final signal = _stopSignal;
    if (!_current ||
        !busy ||
        !_stopEnabled ||
        signal == null ||
        signal.isCompleted)
      return;
    _agentGeneration++;
    setState(() => _stopEnabled = false);
    final api = client;
    if (api is StoppableAgentClient)
      unawaited((api as StoppableAgentClient).stopAgent());
    signal.complete();
  }

  void _setAgentPhase(String phase, [int step = 0]) {
    if (!_current || !busy) return;
    setState(() {
      _agentPhase = phase;
      _agentStep = step;
    });
    if (scroll.hasClients && scroll.position.extentAfter < 80) bottom();
  }

  Widget _agentStatus() {
    final seconds = _agentClock?.elapsed.inSeconds ?? 0;
    final label = switch (_agentPhase) {
      'thinking' => '正在思考…',
      'reading' => '正在查询日程和任务…',
      'reading_workspace' => '正在查询相关资料…',
      'planning' => '正在结合查询结果思考…',
      'validating' => '正在核对操作与日期…',
      'retrying' => '工具未通过核对，正在尝试调整…',
      'refreshing' => '正在整理对话和结果…',
      'saving' => '正在核实保存结果…',
      'workspace' => '正在理解工作区指令…',
      _ => '正在准备助手…',
    };
    final detail = _agentStep == 0 ? '' : ' · 第 $_agentStep 轮';
    final waiting = seconds < 30 ? '' : ' · 已等待 ${seconds}s';
    return Semantics(
      liveRegion: true,
      child: Padding(
        padding: const EdgeInsets.only(left: 30, bottom: 12),
        child: Text.rich(
          TextSpan(
            children: [
              TextSpan(
                text: label,
                style: const TextStyle(fontWeight: FontWeight.w600),
              ),
              TextSpan(text: detail + waiting),
              if (seconds >= 60 &&
                  const {
                    'thinking',
                    'planning',
                    'workspace',
                  }.contains(_agentPhase))
                const TextSpan(text: '\n模型尚未返回，暂未写入任何日程。'),
            ],
          ),
          style: TextStyle(color: _visual.secondary, fontSize: 13, height: 1.4),
        ),
      ),
    );
  }

  int? workspaceVersion;
  bool registryAvailable = false, workspacePreviewAvailable = false, noteReadAvailable = false;
  ({String thread, int version, Obj operation})? workspaceReference;
  String? pendingText;
  String? _pendingDraftText;
  _AgentNoteChoice? _pendingNoteChoice;
  bool legacyAvailable = false, legacyDismissed = false;
  AssistantClient? get client => app.widget.assistant;
  Obj settings = {};
  bool ready = false;
  int _seenHistory = -1;

  // The owner switches the backend immediately. Until the next frame the
  // old controls are still mounted, so check their original identity before
  // reading input, opening a route or accepting an asynchronous result.
  bool get _current =>
      mounted &&
      app.mounted &&
      app.sameScope(widget.scope) &&
      !app._assistantLocked;

  @override
  void initState() {
    super.initState();
    draft.addListener(_trackDraft);
    if (widget.active) scheduleLoad();
  }

  @override
  void didUpdateWidget(_Assistant old) {
    super.didUpdateWidget(old);
    if (!widget.active) {
      _noteChoice = null;
      if (_notePickerPending) _notePickerInvalidated = true;
    }
    if (!widget.active && _metadataApprovalPending) {
      _metadataApprovalInvalidated = true;
    }
    if (widget.active && !old.active && !ready) scheduleLoad();
    if (widget.active &&
        ready &&
        !busy &&
        plan == null &&
        _seenHistory != app._cloud._historyRevision) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _refreshHistory());
    }
  }

  Future<void> _refreshHistory() async {
    if (!mounted || !widget.active || busy || plan != null || client == null)
      return;
    final revision = app._cloud._historyRevision;
    if (_seenHistory == revision) return;
    final scope = app.activeScope;
    final expected = thread;
    try {
      final data = await client!.request('assistant_state', {});
      if (!mounted ||
          !app.mounted ||
          !app.sameScope(scope) ||
          busy ||
          plan != null ||
          app._assistantLocked ||
          expected != thread ||
          data['current'] != thread)
        return;
      // Keep following new messages only if the reader was at the end.
      final follow =
          scroll.hasClients &&
          scroll.position.extentAfter <= 1 &&
          !scroll.position.isScrollingNotifier.value;
      setState(() {
        _seenHistory = revision;
        // A display refresh must never restore controls or replace a draft.
        messages =
            List<Obj>.from(data['messages']).map(_historyMessage).toList();
        memories = List<Obj>.from(data['memories']);
        threads = List<String>.from(data['conversations']);
      });
      if (follow) bottom();
    } on FormatException {
      // Keep the last confirmed display and retry on the next refresh.
    }
  }

  void scheduleLoad() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_current && !ready && widget.active) initialize();
    });
  }

  Future<void> initialize() async {
    final api = client;
    if (api == null || busy) return;
    await run(() async {
      final state = await api.request('assistant_state', {});
      if (!_current) return;
      load(state);
      final provider = await api.request('provider_get', {});
      if (!_current) return;
      settings = provider;
      ready = true;
    });
  }

  Future<void> configure() async {
    if (!_current || busy || client == null) return;
    if (!ready) await initialize();
    if (!ready || !_current) return;
    final value = await showPanel<Obj>(
      context: context,
      isScrollControlled: true,
      builder: (_) => _ModelSettings(client: client!, initial: settings),
    );
    if (_current && value != null)
      setState(() {
        settings = value;
        error = '';
      });
  }

  @override
  void dispose() {
    // Release only this view's pending wait. Its finally block cancels the
    // summary timer. The shared client may already serve another workspace.
    final stop = _stopSignal;
    if (stop != null && !stop.isCompleted) stop.complete();
    _agentTicker?.cancel();
    draft.removeListener(_trackDraft);
    draft.dispose();
    focus.dispose();
    scroll.dispose();
    super.dispose();
  }

  void bottom() {
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted && scroll.hasClients)
        scroll.jumpTo(scroll.position.maxScrollExtent);
    });
  }

  void compose(String value) {
    if (!_current) return;
    draft.value = TextEditingValue(
      text: value,
      selection: TextSelection.collapsed(offset: value.length),
    );
    focus.requestFocus();
  }

  Future<String?> prompt(String title, String label) async {
    var value = '';
    return _workspaceDialog<String>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            backgroundColor: _visual.surface,
            title: Text(
              title,
              style: const TextStyle(fontSize: 19, fontWeight: FontWeight.w600),
            ),
            content: SizedBox(
              width: 340,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextFormField(
                    autofocus: true,

                    maxLength: 60,
                    decoration: InputDecoration(labelText: label),
                    onChanged: (v) => value = v,
                    onFieldSubmitted: (v) {
                      if (v.trim().isNotEmpty) Navigator.pop(ctx, v.trim());
                    },
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () {
                  if (value.trim().isNotEmpty) Navigator.pop(ctx, value.trim());
                },
                child: const Text('新建'),
              ),
            ],
          ),
    );
  }

  void load(Obj data) {
    _calendarQuery = null;
    _calendarReview = null;
    _pickedCancellationPlan = null;
    error = '';
    _seenHistory = app._cloud._historyRevision;
    reversals.clear();
    _reversalsScope = null;
    if (thread != data['current']) _noteChoice = null;
    thread = data['current'];
    threads = List<String>.from(data['conversations']);
    memories = List<Obj>.from(data['memories']);
    messages = List<Obj>.from(data['messages']).map(_historyMessage).toList();
    workspaceVersion = _version(data);
    registryAvailable = data["agentRegistry"] == 1;
    workspacePreviewAvailable = data["workspaceAgentPreview"] == 1;
    noteReadAvailable = data["workspaceNoteRead"] == 1;
    workspaceReference = null;
    plan = null;
    selected.clear();
    legacyAvailable = data['legacyAvailable'] == true;
    if (!legacyAvailable) legacyDismissed = false;
  }

  Future<void> run(Future<void> Function() action) async {
    if (!_current || busy) return;
    setState(() {
      busy = true;
      error = '';
      _agentPhase = 'preparing';
      _agentStep = 0;
      _stopEnabled = false;
      _stopSignal = null;
      _agentGeneration++;
    });
    _agentClock = Stopwatch()..start();
    _agentTicker = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_current && busy && _agentClock!.elapsed.inSeconds >= 30)
        setState(() {});
    });
    try {
      await action();
    } on FormatException catch (e) {
      if (_current) error = e.message;
    } catch (_) {
      if (_current) error = '助手没有响应，请重试。';
    } finally {
      _agentTicker?.cancel();
      _agentTicker = null;
      _agentClock = null;
      _stopEnabled = false;
      _stopSignal = null;
      if (_current) {
        if (pendingText != null && draft.text.isEmpty) {
          draft.text = _pendingDraftText ?? pendingText!;
          if (_pendingNoteChoice case final choice? when _validAgentNoteChoice(choice)) _noteChoice = choice;
        }
        pendingText = null;
        _pendingDraftText = null;
        _pendingNoteChoice = null;
        setState(() => busy = false);
        bottom();
      }
    }
  }

  void dismissLegacy() {
    if (_current && !busy) setState(() => legacyDismissed = true);
  }

  Future<void> migrateLegacy() async {
    if (!_current) return;
    final api = client;
    if (api == null || busy || !legacyAvailable) return;
    final yes = await _workspaceDialog<bool>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            title: const Text('导入本机旧助手历史？'),
            content: const Text(
              '仅将本机旧版对话历史和长期记忆复制到当前步调账号，本机原件仍会保留。取消或失败均不会删除任何数据。',
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.pop(ctx, false),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed: () => Navigator.pop(ctx, true),
                child: const Text('确认导入'),
              ),
            ],
          ),
    );
    if (yes != true || !_current) return;
    await run(() async {
      final migrated = await api.request('assistant_migrate_legacy', {});
      if (!_current) return;
      load(migrated);
      legacyAvailable = false;
      legacyDismissed = true;
    });
  }

  void beginWorkspaceReview() => setState(() => reviewing = true);

  Future<void> send([String? command, bool withWorkspace = false]) async {
    if (!_current || !widget.active || _metadataApprovalPending || _notePickerPending ||
        (withWorkspace && command != null)) return;
    final question = command ?? draft.text.trim();
    final chosen = command == null ? _noteChoice : null;
    var text = question;
    final draftRevision = _draftRevision;
    if (busy || text.isEmpty) return;
    if (chosen != null) {
      if (!_validAgentNoteChoice(chosen)) {
        setState(() { _noteChoice = null; error = '这篇笔记已变化，请重新选择。'; });
        return;
      }
      if (_explicitAgentNote.hasMatch(question)) {
        setState(() => error = '已选择参考笔记，请直接写你的问题，不必再填写笔记编号或带引号的标题。');
        return;
      }
      text = _noteChoiceWireText(question, chosen.id);
      if (!_agentNoteNamed(text, '#${chosen.id}')) {
        setState(() => error = '暂不能安全识别这次笔记阅读请求，请只针对已选的一篇笔记提出问题。');
        return;
      }
      withWorkspace = true;
    }
    final local =
        command == null && !withWorkspace ? app.localAction(text) : null;
    if (local != null) {
      setState(() { _calendarQuery = null; _calendarReview = null; });
      await _workspaceTurn(text, local: local);
      return;
    }
    if (!ready) await initialize();
    if (!ready || !_current || !widget.active || busy || _metadataApprovalPending ||
        (command == null && _draftRevision != draftRevision) ||
        (chosen != null && !_validAgentNoteChoice(chosen))) {
      return;
    }
    if (command == null && !withWorkspace && chosen == null &&
        await _continueCalendarRead(question)) return;
    // A calendar continuation can yield before a second submit or metadata
    // approval. Recheck the same gate before opening any authorization dialog.
    if (!_current || !widget.active || busy || _metadataApprovalPending ||
        _notePickerPending ||
        (command == null && _draftRevision != draftRevision)) return;
    if (withWorkspace && !registryAvailable) {
      setState(() => error = '当前助手组件不支持跨资料查询，请更新应用。');
      return;
    }
    // Preserve the local-only workspace route. Cross-domain metadata goes
    // to the chosen model only after a clear per-turn user decision.
    if (command == null && registryAvailable &&
        (withWorkspace || (RegExp(r'笔记|倒数日|项目').hasMatch(text) &&
          RegExp(r'日程|日历|任务|待办').hasMatch(text)) ||
          (workspacePreviewAvailable && text.contains('项目') &&
           RegExp(r'新建|新增|创建|修改|编辑|改名|更名|重命名|更新').hasMatch(text)) ||
          (noteReadAvailable && _explicitAgentNote.hasMatch(text) &&
           RegExp(r'分析|总结|梳理|结合|参考|根据|阅读|建议|规划').hasMatch(text)))) {
      final approvalThread = thread;
      final approvalGeneration = _agentGeneration;
      bool? allowed;
      _metadataApprovalPending = true;
      _metadataApprovalInvalidated = false;
      try {
        allowed = await _approveAgentMetadata(question, selectedNote: chosen?.title);
      } finally {
        _metadataApprovalPending = false;
      }
      if (!_current || !widget.active || busy || _metadataApprovalInvalidated ||
          _agentGeneration != approvalGeneration || thread != approvalThread ||
          _draftRevision != draftRevision || allowed == null ||
          (chosen != null && (!_validAgentNoteChoice(chosen) || !identical(chosen,_noteChoice)))) return;
      withWorkspace = allowed;
      if (!allowed) text = question;
    }
    workspaceReference = null;
    final api = client!;
    final items = app.exportItems();
    final selectedForRun = withWorkspace ? chosen : null;
    Obj scopedMetadata() {
      final all = app._agentMetadata();
      if (selectedForRun != null) {
        all['note'] = (all['note'] as List).where((row) => row['id'] == selectedForRun.id).toList();
      }
      return all;
    }
    final workspaceMetadata = withWorkspace ? scopedMetadata() : null;
    final canPreviewWorkspace = selectedForRun == null && workspaceMetadata != null && workspacePreviewAvailable && app.widget.store != null;
    final canReadNote = workspaceMetadata != null && noteReadAvailable && app.widget.store != null &&
        _explicitAgentNote.hasMatch(text);
    final workspaceAtRequest = canPreviewWorkspace || canReadNote ? _agentWorkspaceRevision() : null;
    // The wire format omits local ownership, including project and phone links.
    final calendarAtRequest = jsonEncode(app.data);
    if (command == null) {
      _pendingDraftText = question;
      _pendingNoteChoice = selectedForRun;
      pendingText = selectedForRun == null ? question : '$question\n（已选择参考笔记：${selectedForRun.title}）';
      _noteChoice = null;
      draft.clear();
      bottom();
    }
    final sentDraftRevision = _draftRevision;
    await run(() async {
      plan = null;
      _pickedCancellationPlan = null;
      _calendarQuery = null;
      _calendarReview = null;
      selected.clear();
      final before = await api.request('assistant_state', {});
      if (!_current) return;
      if (selectedForRun != null && !_validAgentNoteChoice(selectedForRun)) {
        error = '这篇笔记已变化，请重新选择。正文未发送。';
        return;
      }
      if (before['current'] != thread) {
        load(before);
        error = '电脑端已切换对话，请核对后再发送。';
        return;
      }
      if (workspaceMetadata != null && (before['agentRegistry'] != 1 ||
          (selectedForRun != null && before['workspaceNoteRead'] != 1))) {
        error = '当前助手组件不支持跨资料查询，请更新应用。';
        return;
      }
      final request = {
        'text': text,
        'group': '',
        'events': items,
        'previous': null,
        'range': null,
        if (workspaceMetadata != null) 'workspace': workspaceMetadata,
        if (canPreviewWorkspace && before['workspaceAgentPreview'] == 1) 'workspace_mutations': true,
        if (canReadNote && before['workspaceNoteRead'] == 1) 'workspace_note_read': true,
      };
      _setAgentPhase('thinking');
      final generation = _agentGeneration;
      final stop = Completer<void>();
      _stopSignal = stop;
      final responseFuture =
          api is AgentProgressClient
              ? (api as AgentProgressClient).requestWithProgress(
                'assistant_preview',
                request,
                (phase, step) {
                  if (generation == _agentGeneration && _current) {
                    _stopEnabled = true;
                    _setAgentPhase(phase, step);
                  }
                },
              )
              : api.request('assistant_preview', request);
      final preview = await Future.any<Obj?>([
        responseFuture,
        stop.future.then<Obj?>((_) => null),
      ]);
      if (!_current) return;
      _stopSignal = null;
      _stopEnabled = false;
      if (preview == null) {
        error = '已停止等待。未确认或写入变更，已发出的模型请求仍可能计费。';
        return;
      }
      if (workspaceMetadata != null &&
          jsonEncode(workspaceMetadata) != jsonEncode(scopedMetadata())) {
        error = '资料在查询期间发生变化，请重新查询。未写入变更。';
        return;
      }
      final noteBudgetClock=Stopwatch()..start();
      _setAgentPhase('refreshing');
      pendingText = null;
      final response = (preview['notes'] as String? ?? '').trim();
      if (selectedForRun != null && ((preview['rows'] as List?)?.isNotEmpty == true ||
          preview.containsKey('workspace_proposal'))) {
        if (preview['workspace_token'] case final String token) {
          try { await api.request('workspace_agent_cancel', {'token':token}); } catch (_) {}
        }
        if (_current) error = '参考笔记用于分析，本轮不提供写入预览。若需修改安排，请另发指令。';
        return;
      }
      final oldThread = thread;
      Obj state;
      try {
        state = await api.request('assistant_state', {});
      } catch (_) {
        if (!_current) return;
        if (response.isNotEmpty)
          messages.add(_previewMessage(preview, response, canConfirm: false));
        ready = false;
        error = '对话状态未能刷新，请重新打开助手核对。';
        return;
      }
      if (!_current) return;
      final changed = oldThread != state['current'];
      if (preview.containsKey('note_read_proposal')) {
        final token=preview['workspace_token'];
        if (changed || !canReadNote || workspaceAtRequest==null || token is! String ||
            token.isEmpty || token.length>128 || preview['note_read_proposal'] is! Obj ||
            preview['note_provider'] is! Obj || preview['note_budget_ms'] is! int ||
            preview.containsKey('workspace_proposal') || preview['rows'] is! List ||
            (preview['rows'] as List).isNotEmpty || preview['editable'] is! List ||
            (preview['editable'] as List).isNotEmpty || state['workspaceNoteRead']!=1) {
          if (token is String) { try { await api.request('workspace_agent_cancel',{'token':token}); } catch (_) {} }
          if (_current) error='笔记读取申请已失效，正文未发送。';
          return;
        }
        workspaceVersion=_version(state);
        await _confirmAgentNote(text,preview['note_read_proposal'],token,preview['note_provider'],
          preview['note_budget_ms'],noteBudgetClock,workspaceAtRequest,sentDraftRevision,oldThread,
          _AgentMetrics.parse(preview['agent_metrics']),
          displayText: selectedForRun == null ? null : '$question\n（已选择参考笔记：${selectedForRun.title}）');
        return;
      }
      if (preview.containsKey('workspace_proposal')) {
        final token = preview['workspace_token'];
        if (changed || !canPreviewWorkspace || workspaceAtRequest == null ||
            token is! String || token.isEmpty || token.length > 128 || preview['workspace_proposal'] is! Obj ||
            preview['rows'] is! List || (preview['rows'] as List).isNotEmpty ||
            preview['editable'] is! List || (preview['editable'] as List).isNotEmpty ||
            state['workspaceAgentPreview'] != 1) {
          if (token is String) {
            try { await api.request('workspace_agent_cancel', {'token': token}); } catch (_) {}
          }
          if (_current) error = '项目预览已失效，请重新核对。';
          return;
        }
        workspaceVersion = _version(state);
        await _confirmAgentProject(text, preview['workspace_proposal'], token, workspaceAtRequest,
          sentDraftRevision, oldThread, _AgentMetrics.parse(preview["agent_metrics"]));
        return;
      }
      // Duplicate review can inspect identities but never turn a model's
      // guessed duplicate into a deletion or other writable operation.
      final duplicateReview = !withWorkspace && _calendarDuplicateRequest(question);
      final reply = _previewMessage(
        preview,
        duplicateReview ? '请先核对同名同时段记录的来源。' : response,
        canConfirm: !duplicateReview,
      );
      final reset =
          changed ||
          text.startsWith('清空当前对话') ||
          text.startsWith('确认清空全部记忆') ||
          text.startsWith('忘记') ||
          text.startsWith('请忘记');
      if (reset) {
        load(state);
        if (!changed && response.isNotEmpty) messages.add(reply);
      } else {
        workspaceVersion = _version(state);
        registryAvailable = state["agentRegistry"] == 1;
        workspacePreviewAvailable = state["workspaceAgentPreview"] == 1;
        noteReadAvailable = state["workspaceNoteRead"] == 1;
        memories = List<Obj>.from(state['memories']);
        threads = List<String>.from(state['conversations']);
        legacyAvailable = state['legacyAvailable'] == true;
        if (command == null && !response.contains('这条消息未保存'))
          messages.add({'role': 'user', 'text': selectedForRun == null ? question : '$question\n（已选择参考笔记：${selectedForRun.title}）'});
        messages.add(reply);
      }
      if (!reset && !withWorkspace && (duplicateReview ||
          (preview['rows'] is List && (preview['rows'] as List).isEmpty &&
           preview['editable'] is List && (preview['editable'] as List).isEmpty))) {
        final query = _CalendarQueryContext.fromResponse(preview['calendar_query'], items);
        _calendarQuery = query;
        if (query != null && (preview['calendar_review'] == true ||
            _plainCancellationRequest(question) || _calendarDuplicateRequest(question)) &&
            calendarAtRequest == jsonEncode(app.data)) {
          _calendarReview = _reviewCalendarQuery(query, question, calendarAtRequest);
        }
      }
      final receipt = reply['_receipt'] as _CalendarReceipt;
      if (!changed && !duplicateReview &&
          (preview['rows'] as List).isNotEmpty &&
          receipt.state == 'not_written') {
        // Keep this local object tied to its plan, never to a message index.
        final answer = {
          ...preview,
          '_receipt': receipt,
          if (workspaceMetadata != null)
            '_workspaceBaseline': jsonEncode(workspaceMetadata),
        };
        plan = answer;
        baseline = calendarAtRequest;
      }
    });
  }

  Future<void> saveVerified(Future<void> Function() action) async {
    if (busy) return;
    await run(() async {
      _setAgentPhase('saving');
      try {
        await action();
      } on _CalendarInvalidated catch (e) {
        if (!_current) return;
        plan = null;
        reversals.clear();
        _reversalsScope = null;
        selected.clear();
        error =
            e.uncertain ? '保存后未能核实文件，请重开日历核对，勿重复提交。' : '工作区已变化，本次未保存。请重新预览。';
      }
    });
  }

  VoidCallback? _undoHandler(int id) {
    final original = _reversalsScope;
    final version = appliedState;
    if (original == null || busy) return null;
    return () {
      if (mounted && app.sameScope(original) && version == appliedState) {
        unawaited(undoOne(id));
      }
    };
  }

  Future<void> undoOne(int id) async {
    if (!mounted || busy || !reversals.containsKey(id)) return;
    final expectedScope = _reversalsScope;
    final scopeChanged = expectedScope == null || !app.sameScope(expectedScope);
    if (scopeChanged || appliedState != jsonEncode(app.data)) {
      setState(() {
        reversals.clear();
        _reversalsScope = null;
        error = scopeChanged ? '账号已变化，不能撤回旧操作' : '日历已变化，不能撤回旧操作';
      });
      return;
    }
    final before = reversals[id]!.before;
    final staged = app.data.where((e) => e['id'] != id).toList();
    if (before != null) {
      staged.add(before);
      if (app.overflow(before, staged)) {
        setState(() => error = '该时段已满，请先调整其他安排');
        return;
      }
    }
    await saveVerified(() async {
      await app.saveAssistantCalendar(staged, app.seq);
      if (!_current) return;
      reversals.remove(id);
      appliedState = jsonEncode(staged);
      messages.add({'role': 'assistant', 'text': '已撤回此项并保存。'});
    });
  }

  Future<void> undoBatch(
    List<Obj> prior,
    String expected,
    _WorkspaceScope expectedScope,
  ) async {
    if (!mounted || busy) return;
    final scopeChanged = !app.sameScope(expectedScope);
    if (scopeChanged || expected != jsonEncode(app.data)) {
      setState(
        () => error = scopeChanged ? '账号已变化，不能撤销旧批次。' : '日历已变化，不能撤销旧批次。',
      );
      return;
    }
    await saveVerified(() async {
      await app.saveAssistantCalendar(prior, app.seq);
      if (!_current) return;
      reversals.clear();
      _reversalsScope = null;
      messages.add({'role': 'assistant', 'text': '已撤销本批变更并保存。'});
    });
  }

  Future<void> apply(Obj originalPlan) async {
    if (!_current || busy || !identical(plan, originalPlan) || selected.isEmpty)
      return;
    final scope = widget.scope;
    final rows = List<Obj>.from(
      originalPlan['rows'].where((r) => selected.contains(r['id'])),
    );
    final deletions = rows.where((r) => r['kind'] == 'delete').toList();
    final pickedCancellation = identical(originalPlan, _pickedCancellationPlan);
    if (deletions.isNotEmpty) {
      final yes = await _workspaceDialog<bool>(
        context: context,
        builder:
            (ctx) => AlertDialog(
              title: Text('确认${pickedCancellation ? '取消' : '删除'} ${deletions.length} 项？'),
              content: SingleChildScrollView(
                child: Text(
                  [
                    for (final r in deletions) describeItem(r['before']),
                    if (rows.length > deletions.length)
                      '同时保存另 ${rows.length - deletions.length} 项已选变更。',
                  ].join('\n\n'),
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.pop(ctx, false),
                  child: const Text('返回核对'),
                ),
                FilledButton(
                  onPressed: () => Navigator.pop(ctx, true),
                  child: Text(pickedCancellation ? '确认取消日程' : '确认删除'),
                ),
              ],
            ),
      );
      if (!_current || yes != true || !identical(plan, originalPlan)) {
        return;
      }
    }
    bool metadataCurrent() =>
        originalPlan['_workspaceBaseline'] == null ||
        originalPlan['_workspaceBaseline'] == jsonEncode(app._agentMetadata());
    if (baseline != jsonEncode(app.data) || !metadataCurrent()) {
      setState(() {
        error = metadataCurrent() ? '日历已变化，请重新生成安排。' : '查询资料已变化，请重新生成安排。';
        plan = null;
        selected.clear();
      });
      return;
    }
    final confirmationThread = thread;
    Future<void> confirm() async {
      if (pickedCancellation) {
        final state = await client!.request('assistant_state', {});
        if (!_current || thread != confirmationThread ||
            state['current'] != confirmationThread ||
            !identical(plan, originalPlan) || baseline != jsonEncode(app.data)) {
          throw const _CalendarInvalidated();
        }
      }
      if (!metadataCurrent()) throw const _CalendarInvalidated();
      final old = {for (final e in app.data) e['id'] as int: e};
      await app.applyPreview(
        rows,
        deletionConfirmed: deletions.isNotEmpty,
        pickedLocalCancellation: pickedCancellation,
      );
      if (!_current) return;
      final saved = {for (final e in app.data) e['id'] as int: e};
      setState(() {
        reversals.clear();
        _reversalsScope = scope;
        appliedState = jsonEncode(app.data);
        for (final id in {...old.keys, ...saved.keys}) {
          final prior = old[id], current = saved[id];
          if (!mapEquals(prior, current)) {
            final op =
                prior == null
                    ? '新增'
                    : current == null
                    ? '删除'
                    : '修改';
            reversals[id] = (
              before: prior,
              label: '$op · ${(current ?? prior!)['t']}',
            );
          }
        }
        messages.add({
          'role': 'assistant',
          'text': '个人日历已更新 ${rows.length} 项，其中删除 ${deletions.length} 项。',
        });
        plan = null;
        selected.clear();
        error = '';
      });
      final expected = appliedState;
      app.toast(
        '已保存',
        true,
        () => undoBatch(old.values.toList(), expected, scope),
      );
    }

    await saveVerified(
      () => _recordCalendarWrite(originalPlan, rows.length, scope, confirm),
    );
  }

  Future<void> manage(bool memory) async {
    if (!_current || busy) return;
    if (!ready) await initialize();
    if (!_current || !ready) return;
    final command = await showPanel<String>(
      context: context,
      isScrollControlled: true,
      builder:
          (ctx) => SafeArea(
            child: ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: MediaQuery.sizeOf(ctx).height * .72,
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: [
                  ListTile(
                    title: Text(
                      memory ? '长期记忆' : '历史对话',
                      style: const TextStyle(
                        fontSize: 19,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    trailing: IconButton(
                      icon: const Icon(Icons.close),
                      onPressed: () => Navigator.pop(ctx),
                    ),
                  ),
                  Flexible(
                    child: ListView(
                      shrinkWrap: true,
                      children: [
                        if (memory && memories.isEmpty)
                          const Padding(
                            padding: EdgeInsets.all(20),
                            child: Text('还没有记忆。告诉我你的偏好，下次对话也可以用到。'),
                          ),
                        if (memory)
                          for (final m in memories)
                            ListTile(
                              title: Text(m['key']),
                              subtitle: Text(m['value']),
                              trailing: IconButton(
                                tooltip: '忘记',
                                icon: const Icon(
                                  Icons.delete_outline,
                                  size: 20,
                                ),
                                onPressed: () async {
                                  if (!_current || !ctx.mounted) return;
                                  final yes = await _workspaceDialog<bool>(
                                    owner: app,
                                    context: ctx,
                                    builder:
                                        (c) => AlertDialog(
                                          title: Text('忘记「${m['key']}」？'),
                                          content: const Text(
                                            '这会删除当前值和旧值，并隐藏对话中完全匹配的内容。',
                                          ),
                                          actions: [
                                            TextButton(
                                              onPressed: () => Navigator.pop(c),
                                              child: const Text('取消'),
                                            ),
                                            TextButton(
                                              onPressed:
                                                  () => Navigator.pop(c, true),
                                              child: const Text('确认忘记'),
                                            ),
                                          ],
                                        ),
                                  );
                                  if (yes == true && _current && ctx.mounted)
                                    Navigator.pop(ctx, '忘记 ${m['key']}');
                                },
                              ),
                            )
                        else
                          for (final name in threads)
                            ListTile(
                              leading: const Icon(
                                Icons.chat_bubble_outline,
                                size: 19,
                              ),
                              title: Text(name),
                              selected: name == thread,
                              trailing:
                                  name == thread
                                      ? Icon(Icons.check, color: _visual.blue)
                                      : null,
                              onTap:
                                  () => Navigator.pop(
                                    ctx,
                                    name == thread ? null : '切换对话 $name',
                                  ),
                            ),
                      ],
                    ),
                  ),
                  if (memory)
                    TextButton.icon(
                      onPressed: () => Navigator.pop(ctx, 'draft'),
                      icon: const Icon(Icons.add),
                      label: const Text('添加记忆'),
                    ),
                  const SizedBox(height: 12),
                ],
              ),
            ),
          ),
    );
    if (command == null || !_current) return;
    if (command == 'draft') {
      compose('记住 ');
    } else {
      await send(command);
    }
  }

  Future<void> newThread() async {
    if (!_current || busy) return;
    if (!ready) await initialize();
    if (!_current || !ready) return;
    final name = await prompt('新对话', '对话名称');
    if (_current && name != null) await send('新对话 $name');
  }

  _WorkspacePalette get _visual => _WorkspacePalette(context);

  Widget toolbar() => Container(
    height: 60,
    padding: const EdgeInsets.fromLTRB(16, 0, 8, 0),
    decoration: _visual.chrome(
      edge: Border(bottom: BorderSide(color: _visual.border)),
    ),
    child: Row(
      children: [
        Expanded(
          child: InkWell(
            onTap: busy ? null : () => manage(false),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    thread.isEmpty ? '步调助手' : thread,
                    overflow: TextOverflow.ellipsis,
                    style: _WorkspaceType.section.copyWith(fontSize: 20),
                  ),
                ),
                Icon(
                  Icons.keyboard_arrow_down,
                  size: 18,
                  color: _visual.secondary,
                ),
              ],
            ),
          ),
        ),
        IconButton(
          tooltip: '新对话',
          onPressed: busy ? null : newThread,
          icon: const Icon(Icons.add_comment_outlined, size: 20),
        ),
        IconButton(
          tooltip: '长期记忆',
          onPressed: busy ? null : () => manage(true),
          icon: const Icon(Icons.bookmarks_outlined, size: 20),
        ),
        PopupMenuButton<String>(
          enabled: !busy,
          tooltip: '更多',
          icon: const Icon(Icons.more_horiz),
          onSelected: (v) async {
            if (!_current) return;
            if (v == 'model') await configure();
            if (v == 'workspace') await _askWorkspace();
            if (v == 'choose_note') await _chooseAgentNote();
            if (v == 'agent_metadata') {
              if (draft.text.trim().isEmpty) {
                compose('结合我的项目、倒数日和最近日程，');
                return;
              }
              await send(null, true);
            }
            if (v == 'history') await manage(false);
          },
          itemBuilder:
              (_) => [
                PopupMenuItem(value: 'model', child: const Text('模型设置')),
                if (workspaceVersion != null)
                  const PopupMenuItem(
                    value: 'workspace',
                    child: Text('工作区指令（模型）'),
                  ),
                if (noteReadAvailable && app.widget.store != null)
                  const PopupMenuItem(value: 'choose_note', child: Text('选择参考笔记')),
                if (registryAvailable)
                  const PopupMenuItem(
                    value: 'agent_metadata',
                    child: Text('跨资料分析'),
                  ),
                const PopupMenuItem(value: 'history', child: Text('历史对话')),
              ],
        ),
      ],
    ),
  );

  Widget welcome() {
    final today =
        app
            .events(app.today)
            .where((e) => !app.past(e) && e['done'] != true)
            .toList();
    final hour = app.now ~/ 60;
    final greeting =
        hour < 6
            ? '夜深了'
            : hour < 12
            ? '上午好'
            : hour < 18
            ? '下午好'
            : '晚上好';
    final suggestions = [
      (Icons.schedule_rounded, '找一段空闲时间', '帮我看看今天和明天，哪些时间适合专注工作一小时？'),
      (Icons.playlist_add_check_rounded, '梳理接下来的安排', '按时间列出接下来的日程，提醒我有哪些冲突。'),
      (Icons.hourglass_bottom_rounded, '查看任务倒数日', '查看任务倒数日'),
      (Icons.snippet_folder_outlined, '管理项目和笔记', '项目和笔记帮助'),
      (Icons.bookmark_border_rounded, '记住我的偏好', '记住 会议偏好='),
    ];
    return Padding(
      padding: EdgeInsets.only(top: app.wide ? 38 : 16, bottom: 18),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          CustomPaint(size: const Size(82, 64), painter: _Orbit(_visual)),
          const SizedBox(height: 14),
          Text(
            greeting,
            style: _WorkspaceType.section.copyWith(color: _visual.secondary),
          ),
          const SizedBox(height: 5),
          Text('有什么想一起安排的？', style: _WorkspaceType.display(wide: app.wide)),
          const SizedBox(height: 10),
          Text(
            today.isEmpty
                ? '今天接下来没有日程。'
                : '今天还有 ${today.length} 项安排，${dayStartLabel(today.first, app.today)} ${today.first['t']}。',
            style: _WorkspaceType.body.copyWith(color: _visual.secondary),
          ),
          const SizedBox(height: 24),
          for (final x in suggestions)
            Padding(
              padding: const EdgeInsets.only(bottom: 8),
              child: Material(
                color: _visual.surface,
                borderRadius: BorderRadius.circular(14),
                child: InkWell(
                  borderRadius: BorderRadius.circular(14),
                  onTap: () => compose(x.$3),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 15,
                      vertical: 14,
                    ),
                    child: Row(
                      children: [
                        Icon(x.$1, size: 20, color: _visual.blue),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Text(
                            x.$2,
                            style: const TextStyle(fontWeight: FontWeight.w500),
                          ),
                        ),
                        Icon(
                          Icons.north_west_rounded,
                          color: _visual.secondary,
                          size: 16,
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget message(Obj m) {
    final mine = m['role'] == 'user';
    return Padding(
      padding: const EdgeInsets.only(bottom: 16),
      child: LayoutBuilder(
        builder:
            (context, bounds) => Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisAlignment:
                  mine ? MainAxisAlignment.end : MainAxisAlignment.start,
              children: [
                if (!mine) ...[
                  DecoratedBox(
                    decoration: _visual.panel(
                      tone: _visual.bubble,
                      light: Color.lerp(_visual.bubble, _visual.surface, .56),
                      radius: BorderRadius.circular(11),
                    ),
                    child: Padding(
                      padding: const EdgeInsets.all(7),
                      child: Icon(
                        Icons.auto_awesome_rounded,
                        color: _visual.blue,
                        size: 17,
                      ),
                    ),
                  ),
                  const SizedBox(width: 9),
                ],
                Flexible(
                  child: ConstrainedBox(
                    constraints: BoxConstraints(
                      maxWidth: bounds.maxWidth * (mine ? .84 : .90),
                    ),
                    child: DecoratedBox(
                      decoration: _visual.panel(
                        tone: mine ? _visual.bubble : null,
                        light:
                            mine
                                ? Color.lerp(
                                  _visual.bubble,
                                  _visual.surface,
                                  .48,
                                )
                                : null,
                        radius: BorderRadius.only(
                          topLeft: Radius.circular(mine ? 17 : 5),
                          topRight: Radius.circular(mine ? 5 : 17),
                          bottomLeft: const Radius.circular(17),
                          bottomRight: const Radius.circular(17),
                        ),
                      ),
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 10,
                        ),
                        child: mine
                            ? SelectableText(
                                m['text'],
                                style: _WorkspaceType.conversation.copyWith(color: _visual.text),
                              )
                            : _AssistantReplyText(
                                m['text'],
                                style: _WorkspaceType.conversation.copyWith(color: _visual.text),
                              ),
                      ),
                    ),
                  ),
                ),
              ],
            ),
      ),
    );
  }

  void _editPreview(Obj preview, VoidCallback edit) {
    if (_current && !busy && identical(plan, preview)) setState(edit);
  }

  Widget proposal(Obj preview) => Container(
    key: ObjectKey(preview),
    padding: const EdgeInsets.all(14),
    decoration: _visual.panel(
      tone: _visual.review,
      edge:
          _visual.contrast
              ? _visual.border
              : _visual.blue.withValues(alpha: .42),
      raised: true,
    ),
    child: Material(
      type: MaterialType.transparency,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Icon(Icons.fact_check_outlined, color: _visual.blue, size: 20),
              const SizedBox(width: 8),
              const Expanded(
                child: Text('日程预览', style: _WorkspaceType.section),
              ),
            ],
          ),
          if ((preview['editable'] as List).isNotEmpty) ...[
            const SizedBox(height: 6),
            Text('等待你确认 · 尚未写入', style: TextStyle(color: _visual.secondary)),
          ],
          if ((preview['editable'] as List).isNotEmpty)
            Wrap(
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Text(
                  '已选 ${selected.length} / ${preview['editable'].length}',
                  style: _WorkspaceType.time.copyWith(color: _visual.secondary),
                ),
                TextButton(
                  onPressed:
                      busy
                          ? null
                          : () => _editPreview(preview, () {
                            if (selected.length == preview['editable'].length) {
                              selected.clear();
                            } else {
                              selected.addAll(
                                List<int>.from(preview['editable']),
                              );
                            }
                          }),
                  child: Text(
                    selected.length == preview['editable'].length
                        ? '取消全选'
                        : '全选',
                  ),
                ),
              ],
            ),
          for (final c in preview['conflicts'])
            Text(
              "时间冲突 · ${c['titles'].join(' / ')}，重叠 ${c['minutes']} 分钟",
              style: TextStyle(color: _visual.warning),
            ),
          for (final r in preview['rows'])
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              controlAffinity: ListTileControlAffinity.leading,
              value: selected.contains(r['id']),
              title: Text(
                r['kind'] == 'delete'
                    ? '删除 · ${describeItem(r['before'])}'
                    : describeItem(r['after']),
                style: _WorkspaceType.body.copyWith(
                  fontWeight: FontWeight.w600,
                  color: r['kind'] == 'delete' ? _visual.error : _visual.text,
                ),
              ),
              subtitle: Text(
                r['kind'] == 'delete'
                    ? '仅在再次确认后删除'
                    : r['kind'] == 'same'
                    ? '已记录'
                    : r['before'] != null
                    ? '原安排 · ${describeItem(r['before'])}'
                    : '新增',
              ),
              onChanged:
                  busy || !preview['editable'].contains(r['id'])
                      ? null
                      : (yes) => _editPreview(preview, () {
                        if (yes == true) {
                          selected.add(r['id']);
                        } else {
                          selected.remove(r['id']);
                        }
                      }),
            ),
          Wrap(
            alignment: WrapAlignment.end,
            spacing: 8,
            runSpacing: 4,
            children: [
              TextButton(
                onPressed:
                    busy
                        ? null
                        : () => _editPreview(preview, () {
                          plan = null;
                          selected.clear();
                        }),
                child: const Text('取消'),
              ),
              FilledButton(
                onPressed:
                    selected.isEmpty || busy ? null : () => apply(preview),
                child: Text(
                  (preview['rows'] as List).any(
                        (r) =>
                            r['kind'] == 'delete' && selected.contains(r['id']),
                      )
                      ? '核对删除项'
                      : '确认写入日历',
                ),
              ),
            ],
          ),
        ],
      ),
    ),
  );
  Widget composer(double height) => Column(
    mainAxisSize: MainAxisSize.min,
    children: [
      if (_noteChoice case final choice? when height >= 170)
        Semantics(label: '已选参考笔记 ${choice.title}', child: Row(children: [
          const Icon(Icons.description_outlined, size: 18),
          const SizedBox(width: 6),
          Expanded(child: InkWell(onTap: busy ? null : _chooseAgentNote, child: Text(
            '参考：${choice.title}', maxLines: 1, overflow: TextOverflow.ellipsis, style: _WorkspaceType.annotation))),
          IconButton(tooltip: '移除参考笔记', visualDensity: VisualDensity.compact,
            onPressed: busy ? null : () => setState(() => _noteChoice = null), icon: const Icon(Icons.close, size: 18)),
        ])),
      ListenableBuilder(
        listenable: focus,
        builder:
            (context, child) => _ConversationGlass(
              palette: _visual,
              focused: focus.hasFocus,
              compact: height < 335,
              child: child!,
            ),
        child: Flex(
          direction: height < 170 ? Axis.horizontal : Axis.vertical,
          mainAxisSize: MainAxisSize.min,
          children: [
            Flexible(
              child: Focus(
                onKeyEvent: (_, e) {
                  if (_current &&
                      Platform.isWindows &&
                      e is KeyDownEvent &&
                      e.logicalKey == LogicalKeyboardKey.enter &&
                      !HardwareKeyboard.instance.isShiftPressed &&
                      draft.value.composing.isCollapsed) {
                    send();
                    return KeyEventResult.handled;
                  }
                  return KeyEventResult.ignored;
                },
                child: TextField(
                  controller: draft,
                  readOnly: busy,
                  focusNode: focus,
                  minLines: 1,
                  maxLines: height < 335 ? 2 : 4,
                  style: _WorkspaceType.body,
                  decoration: InputDecoration(
                    border: InputBorder.none,
                    hintText: '说说你的计划，或接着上次聊…',
                    hintStyle: _WorkspaceType.body.copyWith(
                      color: _visual.secondary,
                    ),
                  ),
                ),
              ),
            ),
            Row(
              mainAxisSize: height < 170 ? MainAxisSize.min : MainAxisSize.max,
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Flexible(
                  child: Tooltip(
                    message: '模型设置',
                    child: InkWell(
                      onTap: busy ? null : configure,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 7),
                        child: Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            Icon(
                              Icons.tune_rounded,
                              color: _visual.blue,
                              size: 18,
                            ),
                            const SizedBox(width: 6),
                            if (height >= 170)
                              Flexible(
                                child: Text(
                                  modelLabel(settings),
                                  overflow: TextOverflow.ellipsis,
                                  style: _WorkspaceType.annotation.copyWith(
                                    color: _visual.blue,
                                  ),
                                ),
                              ),
                            Icon(
                              Icons.keyboard_arrow_down_rounded,
                              size: 17,
                              color: _visual.blue,
                            ),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
                if (_noteChoice case final choice? when height < 170)
                  IconButton(tooltip: '移除参考笔记：${choice.title}', visualDensity: VisualDensity.compact,
                    onPressed: busy ? null : () => setState(() => _noteChoice = null),
                    icon: Icon(Icons.description, color: _visual.blue, size: 20)),
                if (noteReadAvailable && app.widget.store != null && height >= 170)
                  IconButton(tooltip: '选择参考笔记', onPressed: busy ? null : _chooseAgentNote,
                    icon: const Icon(Icons.attach_file_rounded, size: 20)),
                const SizedBox(width: 6),
                if (busy && !reviewing && _stopEnabled)
                  IconButton.filled(
                    tooltip: '停止等待',
                    onPressed: _stopWaiting,
                    icon: const Icon(Icons.stop_rounded),
                  )
                else if (busy && !reviewing)
                  Padding(
                    padding: const EdgeInsets.all(9),
                    child: SizedBox.square(
                      dimension: 20,
                      child:
                          MediaQuery.disableAnimationsOf(context) ||
                                  MediaQuery.accessibleNavigationOf(context)
                              ? Icon(
                                Icons.hourglass_top_rounded,
                                size: 18,
                                color: _visual.blue,
                              )
                              : const CircularProgressIndicator(strokeWidth: 2),
                    ),
                  )
                else
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: draft,
                    builder:
                        (_, v, child) => IconButton.filled(
                          tooltip: '发送',
                          onPressed:
                              v.text.trim().isEmpty ? null : () => send(),
                          icon: const Icon(
                            Icons.arrow_upward_rounded,
                            size: 21,
                          ),
                        ),
                  ),
              ],
            ),
          ],
        ),
      ),
      Padding(
        padding: const EdgeInsets.symmetric(vertical: 9),
        child: Text(
          '对话、相关记忆和日程可能发送给所选模型，消耗订阅额度或 API 费用。',
          textAlign: TextAlign.center,
          style: _WorkspaceType.annotation.copyWith(
            color: _visual.secondary,
            fontSize: 11,
          ),
        ),
      ),
    ],
  );
  Widget agenda() {
    final events = app.events(app.today);
    final pending = app.pending();
    return Container(
      width: 260,
      decoration: _visual.chrome(
        edge: Border(left: BorderSide(color: _visual.border)),
      ),
      child: Material(
        type: MaterialType.transparency,
        child: ListView(
          padding: const EdgeInsets.fromLTRB(20, 24, 20, 20),
          children: [
            Wrap(
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              spacing: 8,
              children: [
                const Text('今天', style: _WorkspaceType.section),
                Text(
                  '${md(app.today)}  ${wk(app.today)}',
                  style: _WorkspaceType.time.copyWith(color: _visual.secondary),
                ),
              ],
            ),
            const SizedBox(height: 18),
            if (events.isEmpty)
              Text('还没有日程', style: TextStyle(color: _visual.secondary)),
            for (final e in events)
              Padding(
                padding: const EdgeInsets.only(bottom: 14),
                child: InkWell(
                  key: app._rowKey(e),
                  onTap: app._pageAction(() => app.detail(e), record: e),
                  child: Container(
                    decoration: BoxDecoration(
                      border: Border(
                        left: BorderSide(width: 3, color: app.color(e)),
                      ),
                    ),
                    padding: const EdgeInsets.only(left: 12),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          span(e),
                          style: _WorkspaceType.time.copyWith(
                            color:
                                app.cur(e) ? _visual.blue : _visual.secondary,
                          ),
                        ),
                        const SizedBox(height: 3),
                        Text(
                          e['t'],
                          style: TextStyle(
                            color:
                                app.past(e) ? _visual.secondary : _visual.text,
                            fontWeight: FontWeight.w500,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            TextButton.icon(
              onPressed: app._pageAction(() => app.go(3, app.today)),
              icon: const Icon(Icons.calendar_today_outlined, size: 16),
              label: const Text('打开日历'),
            ),
            Divider(color: _visual.border, height: 32),
            Text('待安排  ${pending.length}', style: _WorkspaceType.section),
            const SizedBox(height: 12),
            if (pending.isEmpty)
              Text('没有待安排的任务', style: TextStyle(color: _visual.secondary)),
            for (final e in pending)
              InkWell(
                key: app._rowKey(e),
                onTap: app._pageAction(
                  () => compose('帮我给「${e['t']}」找个合适的时间。'),
                  record: e,
                ),
                child: Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Row(
                    children: [
                      Icon(
                        Icons.circle_outlined,
                        color: app.color(e),
                        size: 15,
                      ),
                      const SizedBox(width: 9),
                      Expanded(child: Text(e['t'])),
                      Icon(
                        Icons.north_west_rounded,
                        size: 14,
                        color: _visual.secondary,
                      ),
                    ],
                  ),
                ),
              ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (_appleHost && client == null && app.widget.store != null) {
      return const Center(child: Text('当前 Apple 开发版尚未接入助手。'));
    }
    final palette = _visual;
    final base = Theme.of(context);
    return Theme(
      data: palette.theme(base),
      child: Material(
        type: MaterialType.transparency,
        child: LayoutBuilder(builder: (_, box) => conversation(box.maxHeight)),
      ),
    );
  }

  Widget _composerPane(double height) {
    // With the keyboard open, a multiline retry plus a save error can fill
    // the entire pane. Keep the receipt scrollable above the input.
    final line = MediaQuery.textScalerOf(context).scale(14);
    final reserved = math.min(height * .45, math.max(96.0, 5 * line));
    // Short landscape windows still need a tappable input and send button.
    final budget = math.max(math.min(112.0, height), height - reserved);
    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: budget),
      child: SingleChildScrollView(
        primary: false,
        reverse: true,
        child: composer(budget),
      ),
    );
  }

  Widget conversation(double availableHeight) => Column(
    children: [
      if (availableHeight >
          math.max(220, 12 * MediaQuery.textScalerOf(context).scale(14)))
        toolbar(),
      Expanded(
        child: LayoutBuilder(
          builder:
              (ctx, c) => Row(
                children: [
                  Expanded(
                    child: Center(
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 720),
                        child: Padding(
                          padding: EdgeInsets.symmetric(
                            horizontal: app.wide ? 32 : 16,
                          ),
                          child: Column(
                            children: [
                              if (legacyAvailable &&
                                  !legacyDismissed &&
                                  app.assistantScope != _localProfile)
                                Container(
                                  margin: const EdgeInsets.only(
                                    top: 12,
                                    bottom: 6,
                                  ),
                                  padding: const EdgeInsets.all(14),
                                  decoration: BoxDecoration(
                                    color: _visual.surface,
                                    border: Border.all(color: _visual.border),
                                    borderRadius: BorderRadius.circular(14),
                                  ),
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    children: [
                                      const Text(
                                        '检测到本机保留有旧版助手历史与记忆，不会自动归入当前账号。你可以选择导入到当前账号（原件保留在本机），或暂不导入。',
                                        style: TextStyle(
                                          fontSize: 13,
                                          height: 1.5,
                                        ),
                                      ),
                                      const SizedBox(height: 8),
                                      Wrap(
                                        spacing: 8,
                                        children: [
                                          FilledButton(
                                            onPressed:
                                                busy ? null : migrateLegacy,
                                            child: const Text('导入本机旧历史'),
                                          ),
                                          TextButton(
                                            onPressed:
                                                busy ? null : dismissLegacy,
                                            child: const Text('暂不导入'),
                                          ),
                                        ],
                                      ),
                                    ],
                                  ),
                                ),
                              Expanded(
                                child: ListView(
                                  controller: scroll,
                                  padding: const EdgeInsets.only(
                                    top: 18,
                                    bottom: 16,
                                  ),
                                  children: [
                                    if (messages.isEmpty &&
                                        plan == null &&
                                        pendingText == null)
                                      welcome(),
                                    for (final m in messages) _withReceipt(m),
                                    if (pendingText != null) ...[
                                      _ConversationArrival(
                                        key: const ValueKey('outgoing-message'),
                                        child: message({
                                          'role': 'user',
                                          'text': pendingText,
                                        }),
                                      ),
                                    ],
                                    if (busy && !reviewing) _agentStatus(),
                                    if (error.isNotEmpty)
                                      Semantics(
                                        liveRegion: true,
                                        child: message({'role': 'assistant', 'text': error}),
                                      ),
                                    if (_calendarReview case final calendarReview? when plan == null)
                                      _calendarReviewCard(calendarReview),
                                    if (plan != null)
                                      _ConversationArrival(
                                        key: ValueKey(ObjectKey(plan)),
                                        child: proposal(plan!),
                                      ),
                                    if (plan == null && !busy)
                                      for (final entry in reversals.entries)
                                        ListTile(
                                          title: Text(entry.value.label),
                                          trailing: TextButton(
                                            onPressed: _undoHandler(entry.key),
                                            child: const Text('撤回此项'),
                                          ),
                                        ),
                                  ],
                                ),
                              ),
                              _composerPane(c.maxHeight),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                  if (c.maxWidth >= 880) agenda(),
                ],
              ),
        ),
      ),
    ],
  );
}

class _Orbit extends CustomPainter {
  const _Orbit(this.palette);
  final _WorkspacePalette palette;
  @override
  void paint(Canvas canvas, Size size) {
    canvas.drawCircle(
      const Offset(36, 32),
      30,
      Paint()..color = palette.bubble,
    );
    canvas.save();
    canvas.translate(37, 33);
    canvas.rotate(-.38);
    canvas.drawOval(
      Rect.fromCenter(center: Offset.zero, width: 78, height: 30),
      Paint()
        ..style = PaintingStyle.stroke
        ..strokeWidth = 1.5
        ..color = palette.blue.withValues(alpha: .55),
    );
    canvas.restore();
    void star(double x, double y, double r, Color color) {
      final path = Path()..moveTo(x, y - r);
      for (final (a, b) in [(r, 0.0), (0.0, r), (-r, 0.0), (0.0, -r)]) {
        path.quadraticBezierTo(x, y, x + a, y + b);
      }
      canvas.drawPath(path..close(), Paint()..color = color);
    }

    star(35, 33, 23, palette.blue);
    star(62, 11, 9, palette.blue.withValues(alpha: .72));
    canvas.drawCircle(const Offset(9, 50), 3, Paint()..color = palette.blue);
  }

  @override
  bool shouldRepaint(_Orbit oldDelegate) =>
      oldDelegate.palette.appearance != palette.appearance;
}
