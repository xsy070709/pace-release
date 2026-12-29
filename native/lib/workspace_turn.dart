part of 'main.dart';

extension _WorkspaceTurn on _AssistantState {
  int? _version(Obj state) =>
      state['workspaceTools'] == 1 && state['workspaceVersion'] is int
          ? state['workspaceVersion'] as int
          : null;

  Future<bool?> _approveAgentMetadata(String text, {String? selectedNote}) => _workspaceDialog<bool>(
    context: context,
    builder:
        (ctx) => AlertDialog(
          title: const Text('允许助手按需查询资料？'),
          content: SingleChildScrollView(
            child: Text(
              '本次问题：$text\n\n'
              '${selectedNote == null ? '' : '已选择参考笔记：$selectedNote。其他笔记标题不会发送。\n'}'
              '此轮助手可在当前账号查询日程，以及匹配的笔记、项目和倒数日标题、编号和倒数日期。'
              '匹配结果会发送给你选择的模型；每次最多发送十个匹配项，不发送笔记正文、项目说明、附件或完整工作区快照。'
              '模型的回答可能保存在助手历史中。任何变更仍需单独核对确认。确认项目变更后可向模型发送已核实的操作类别、动作及数量，供本轮总结。',
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(ctx),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () => Navigator.pop(ctx, false),
              child: const Text('仅使用日程'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(ctx, true),
              child: const Text('允许本次查询'),
            ),
          ],
        ),
  );

  String _agentWorkspaceRevision() => jsonEncode([
    app.today, app.seq, app.data, app.projects, app.notes, app.countdowns,
  ]);

  /// One project operation only, using the exact same local validator,
  /// explicit confirmation dialog and read-back callback as workspace CRUD.
  Future<void> _confirmAgentProject(String text, Obj proposal, String token,
      String originalRevision, int draftRevision, String originalThread, _AgentMetrics? metrics) async {
    final api = client!;
    final version = workspaceVersion;
    final age = Stopwatch()..start();
    final header = {'thread': originalThread, 'version': version, 'token': token};
    bool localCurrent() => _current && widget.active && thread == originalThread &&
        _draftRevision == draftRevision && workspaceVersion == version &&
        originalRevision == _agentWorkspaceRevision() && age.elapsed < const Duration(minutes: 4);
    Future<void> cancel() async {
      if (!_current) return;
      try { await api.request('workspace_agent_cancel', {'token': token}); } catch (_) {}
    }
    Future<bool> check() async {
      if (!localCurrent() || version == null) return false;
      try {
        final state = await api.request('assistant_state', {});
        if (!localCurrent() || state['current'] != originalThread || _version(state) != version) return false;
        final valid = await api.request('workspace_agent_check', header);
        return localCurrent() && valid['valid'] == true;
      } catch (_) { return false; }
    }
    if (!localCurrent() || version == null || proposal['entity'] != 'project' ||
        !const {'create','edit'}.contains(proposal['action'])) {
      await cancel();
      if (_current) error = '项目预览已失效，未写入。';
      return;
    }
    final action = app.workspaceProposal(text, {'proposal': proposal, 'previous': null});
    messages.add({'role':'user','text':text});
    if (action.commit == null) {
      messages.add({'role':'assistant','text':action.message, if (metrics != null) '_agentMetrics': metrics});
      await cancel();
      return;
    }
    beginWorkspaceReview();
    Obj? verified;
    String reply;
    try {
      reply = await action.resolve(context, check: check, verified: (value) => verified = value);
    } catch (_) {
      if (_current) {
        setState(() => reviewing = false);
        await cancel();
      }
      rethrow;
    }
    if (!_current) return;
    setState(() {
      reviewing = false;
      messages.add({'role':'assistant','text':reply, if (metrics != null) '_agentMetrics': metrics});
    });
    if (verified == null) {
      await cancel();
      return;
    }
    // The local write was verified; never replay it, even if cloud/history or
    // summary fail. Persist the typed receipt separately before model I/O.
    Obj receipt;
    final receiptClock = Stopwatch()..start();
    try {
      _setAgentPhase('saving');
      receipt = await api.request('workspace_agent_receipt', {...header, ...verified!});
      if (!_current) return;
      final next = receipt['version'];
      if (next is! int || next <= version || receipt['receipt'] is! String) throw const FormatException();
      workspaceVersion = next;
      workspaceReference = (thread: originalThread, version: next, operation: verified!);
    } catch (_) {
      if (_current) error = '本机变更已保存，助手回执未核实。请重开核对，勿重复提交。';
      return;
    }
    final summaryToken = receipt['continue_token'];
    if (summaryToken is! String || summaryToken.isEmpty || !_current) return;
    if (!widget.active || _draftRevision != draftRevision || thread != originalThread) {
      try { await api.request('workspace_agent_cancel', {'token': summaryToken}); } catch (_) {}
      return;
    }
    final budget = receipt['continue_budget_ms'];
    final remaining = budget is int ? budget - receiptClock.elapsedMilliseconds : 0;
    if (remaining < 3000) {
      try { await api.request('workspace_agent_cancel', {'token': summaryToken}); } catch (_) {}
      return;
    }
    final deadline = Stopwatch()..start();
    final generation = _agentGeneration;
    final stop = Completer<void>();
    _stopSignal = stop;
    _setAgentPhase('planning');
    final timer = Timer(Duration(milliseconds: remaining), () {
      if (!_current || stop.isCompleted || generation != _agentGeneration) return;
      _agentGeneration++;
      if (api is StoppableAgentClient) unawaited((api as StoppableAgentClient).stopAgent());
      stop.complete();
    });
    try {
      final request = {'token': summaryToken, 'thread': originalThread, 'version': workspaceVersion};
      final future = api is AgentProgressClient
          ? (api as AgentProgressClient).requestWithProgress('workspace_agent_continue', request, (phase, step) {
              if (_current && generation == _agentGeneration) {
                _stopEnabled = true;
                _setAgentPhase(phase, step);
              }
            })
          : api.request('workspace_agent_continue', request);
      final result = await Future.any<Obj?>([future, stop.future.then<Obj?>((_) => null)]);
      if (!_current) return;
      if (result == null || deadline.elapsedMilliseconds >= remaining) {
        error = '项目已保存并记录回执。已停止等待模型总结；远程请求可能仍在处理。';
        return;
      }
      final summary = result['summary'];
      if (generation == _agentGeneration && _draftRevision == draftRevision &&
          summary is String && summary.trim().isNotEmpty) {
        messages.add({'role':'assistant','text':'模型建议（仅上方本机回执表示已保存）：\n$summary',
          if (_AgentMetrics.parse(result['agent_metrics']) case final metrics?) '_agentMetrics': metrics});
      } else if (_current && generation == _agentGeneration && result['continued'] != true) {
        error = '项目已保存并记录回执，未取得模型总结。';
      }
    } catch (_) {
      if (_current) error = '项目已保存并记录回执，模型总结暂不可用。';
    } finally {
      timer.cancel();
      _stopSignal = null;
      _stopEnabled = false;
    }
  }

  /// Explicit second-stage authorization. The only bytes crossing IPC are
  /// the reviewed excerpt, never the notebook or other documents.
  Future<void> _confirmAgentNote(String text, Obj proposal, String token, Obj provider,
      int budget, Stopwatch budgetClock, String originalRevision, int draftRevision,
      String originalThread, _AgentMetrics? metrics, {String? displayText}) async {
    final api=client!;
    final version=workspaceVersion;
    final header={'token':token,'thread':originalThread,'version':version};
    int remaining()=>budget-budgetClock.elapsedMilliseconds;
    bool current()=>_current && widget.active && thread==originalThread && _draftRevision==draftRevision &&
        workspaceVersion==version && originalRevision==_agentWorkspaceRevision() && remaining()>0;
    Future<void> cancel() async {
      if (_current) { try { await api.request('workspace_agent_cancel',{'token':token}); } catch (_) {} }
    }
    Future<void> reject(String message) async {
      if (!_current) return;
      messages.add({'role':'assistant','text':message, if (metrics!=null) '_agentMetrics':metrics});
      await cancel();
    }
    messages.add({'role':'user','text':displayText ?? text});
    if (!current() || version==null || proposal.keys.toSet().difference({'entity','action','id','target','title'}).isNotEmpty ||
        proposal.length!=5 || proposal['entity']!='note' || proposal['action']!='read' ||
        proposal['target'] is! String || !_agentNoteNamed(text,proposal['target']) ||
        provider.keys.toSet().difference({'provider','model','host','protocol'}).isNotEmpty ||
        provider.length!=4 || provider.values.any((v)=>v is! String || v.length>240)) {
      await reject('笔记读取未唯一核对或申请已失效。请使用“选择参考笔记”，一次选择一篇。正文未发送。');
      return;
    }
    final record=_agentNoteRecord(app.notes,proposal);
    if (record==null) { await reject('这篇笔记已变化或有同名对象，请重新明确。正文未发送。'); return; }
    final revision=jsonEncode(record);
    Future<bool> diskCurrent() async {
      if (!current()) return false;
      try {
        final raw=await app.widget.store!.readAsString();
        final disk=jsonDecode(raw) as Obj;
        final notes=disk['notes'];
        final live=_agentNoteRecord(app.notes,proposal);
        final saved=notes is Obj ? _agentNoteRecord(notes,proposal) : null;
        return current() && live!=null && saved!=null && jsonEncode(live)==revision &&
          jsonEncode(saved)==revision && jsonEncode(disk['cloud'])==jsonEncode(app.workspace['cloud']);
      } catch (_) { return false; }
    }
    if (!await diskCurrent()) { await reject('笔记尚未完成本机保存或内容已变化，正文未发送。'); return; }
    ({String text,bool truncated}) excerpt;
    try { excerpt=_agentNoteExcerpt(record); }
    on FormatException catch (e) { await reject(e.message); return; }
    if (!current() || remaining()<3000) { await reject('笔记读取申请已失效，正文未发送。'); return; }
    beginWorkspaceReview();
    BuildContext? approvalContext;
    final timer=Timer(Duration(milliseconds:remaining()),(){
      final ctx=approvalContext;
      if (ctx!=null && ctx.mounted && ModalRoute.of(ctx)?.isCurrent==true) Navigator.pop(ctx,false);
    });
    bool? allowed;
    try {
      allowed=await _workspaceDialog<bool>(context:context,builder:(ctx) {
        approvalContext=ctx;
        return AlertDialog(
          title:const Text('单独授权发送笔记片段？'),
          content:SingleChildScrollView(child:Column(mainAxisSize:MainAxisSize.min,
            crossAxisAlignment:CrossAxisAlignment.start,children:[
              Text(displayText == null ? '笔记：${record["title"]}（#${record["id"]}）' :
                '笔记：${record["title"]} · ${const ['工作','生活','随手记'][(record['f'] is int ? record['f'] as int : 0).clamp(0,2)]}'),
              Text('当前模型：${provider["model"]} · ${provider["protocol"]} · ${provider["host"]}'),
              Text('仅将下方 ${utf8.encode(excerpt.text).length} 字节文本发送给该模型。正文视为不可信资料，仅供分析。'
                '${excerpt.truncated?"此片段有省略，附件或超出限制内容不发送。":""}'),
              const SizedBox(height:12),
              SelectableText(excerpt.text),
              const SizedBox(height:8),
              const Text('不会写入任何资料，不会自动将这段正文带入后续对话。请确认不含你不愿提供的敏感内容。'),
            ])),
          actions:[
            TextButton(onPressed:()=>Navigator.pop(ctx,false),child:const Text('拒绝读取')),
            FilledButton(onPressed:()=>Navigator.pop(ctx,true),child:const Text('允许发送此片段')),
          ],
        );
      });
    } finally {
      timer.cancel();
      if (_current) setState(()=>reviewing=false);
    }
    if (!_current) return;
    if (allowed!=true) { await reject('已取消或超时，笔记正文未发送。'); return; }
    if (!current()) { await reject('授权期间资料或会话已变化，正文未发送。'); return; }
    try {
      final valid=await api.request('workspace_agent_check',header);
      if (valid['valid']!=true || !current() || !await diskCurrent()) {
        await reject('笔记、模型或授权已变化，正文未发送。');
        return;
      }
    } catch (_) { await reject('无法核对授权，正文未发送。'); return; }
    if (!current() || remaining()<3000) { await reject('本轮阅读预算不足，正文未发送。'); return; }
    // Final check precedes the one-shot local IPC request. The helper
    // rechecks scope, provider snapshot and deadline immediately at dispatch.
    final generation=_agentGeneration;
    final stop=Completer<void>();
    _stopSignal=stop;
    _setAgentPhase('planning');
    final deadlineTimer=Timer(Duration(milliseconds:remaining()),(){
      if (!_current || stop.isCompleted || generation!=_agentGeneration) return;
      _agentGeneration++;
      if (api is StoppableAgentClient) unawaited((api as StoppableAgentClient).stopAgent());
      stop.complete();
    });
    try {
      final body={...header,'note_id':proposal['id'],'excerpt':excerpt.text,'truncated':excerpt.truncated};
      final future=api is AgentProgressClient
        ? (api as AgentProgressClient).requestWithProgress('workspace_note_continue',body,(phase,step){
          if (_current && generation==_agentGeneration) {_stopEnabled=true;_setAgentPhase(phase,step);}
        }) : api.request('workspace_note_continue',body);
      final result=await Future.any<Obj?>([future,stop.future.then<Obj?>((_)=>null)]);
      if (!_current) return;
      if (result==null || remaining()<=0) {
        error='已停止等待笔记分析；已授权的远程请求可能仍在处理。未写入资料。';
        return;
      }
      final summary=result['summary'];
      if (current() && generation==_agentGeneration && summary is String && summary.trim().isNotEmpty) {
        messages.add({'role':'assistant','text':'基于已授权的笔记片段（未写入资料）：\n$summary',
          if (_AgentMetrics.parse(result['agent_metrics']) case final m?) '_agentMetrics':m});
      } else {
        error='未取得有效的笔记分析；没有写入资料。';
      }
    } catch (_) { if (_current) error='笔记分析未完成，未写入资料。'; }
    finally {deadlineTimer.cancel();_stopSignal=null;_stopEnabled=false;}
  }

  Future<void> _askWorkspace() async {
    if (!_current || busy || workspaceVersion == null) return;
    var input = draft.text;
    final text = await _workspaceDialog<String>(
      context: context,
      builder:
          (ctx) => AlertDialog(
            title: const Text('工作区指令'),
            scrollable: true,
            content: SizedBox(
              width: 440,
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text(
                    '仅本次使用当前模型。发送下方文字、今天的日期和本对话最近三次本机操作的类别、动作及编号。已有正文、附件和列表留在本机。请勿输入凭据。',
                  ),
                  const SizedBox(height: 12),
                  TextFormField(
                    autofocus: true,
                    initialValue: input,
                    minLines: 2,
                    maxLines: 5,
                    maxLength: 4000,
                    decoration: const InputDecoration(
                      labelText: '笔记、项目、任务关联或倒数日',
                      hintText: '例如，帮我找出包含“图纸”的笔记',
                      border: OutlineInputBorder(),
                    ),
                    onChanged: (v) => input = v,
                  ),
                  const Text('查询结果只在本机显示。变更需再次确认。同步操作回执时只发送类别、动作和数量，记录编号留在本机。'),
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
                  if (input.trim().isNotEmpty) Navigator.pop(ctx, input.trim());
                },
                child: const Text('发送指令'),
              ),
            ],
          ),
    );
    if (text == null || !_current || busy || !widget.active) {
      workspaceReference = null;
      return;
    }
    await _workspaceTurn(text);
  }

  Future<void> _workspaceTurn(String text, {LocalAction? local}) async {
    if (!_current) return;
    // A query, cancellation, rejected proposal or offline turn consumes the
    // previous reference even if the helper sends back a stale receipt.
    final prior = workspaceReference;
    workspaceReference = null;
    final api = client;
    final version = workspaceVersion;
    final header = {'thread': thread, 'version': version};
    final model = local == null;
    if (model && (api == null || version == null)) return;
    String revision() => jsonEncode([
      app.today,
      app.seq,
      app.data,
      app.projects,
      app.notes,
      app.countdowns,
    ]);
    final baseline = model ? revision() : '';
    Future<bool> current() async {
      if (!_current || !widget.active) return false;
      if (!model) return true;
      final state = await api!.request('assistant_state', {});
      if (!_current || !widget.active) return false;
      if (state['current'] != header['thread'] || _version(state) != version) {
        load(state);
        return false;
      }
      return baseline == revision();
    }

    draft.clear();
    focus.unfocus();
    plan = null;
    selected.clear();
    reviewing = !model;
    await run(() async {
      final LocalAction action;
      if (model) {
        if (!await current() || !_current) {
          if (_current) {
            error = '对话或工作区已变化，请核对后重新发起。';
          }
          return;
        }
        _setAgentPhase('workspace');
        final response = await api!.request('workspace_proposal', {
          ...header,
          'text': text,
          'today': ymd(app.today),
        });
        if (!_current) return;
        _setAgentPhase('validating');
        if (!await current() || !_current) {
          if (_current) {
            error = '对话或工作区已变化，已放弃本次结果。';
          }
          return;
        }
        final last = response['previous'];
        final ids = prior?.operation['ids'];
        final same =
            prior != null &&
            prior.thread == thread &&
            prior.version == version &&
            last is Obj &&
            last['entity'] == prior.operation['entity'] &&
            last['action'] == prior.operation['action'] &&
            ids is List &&
            ids.length == 1 &&
            last['ids'] is List &&
            last['ids'].length == 1 &&
            last['ids'].first == ids.first;
        action = app.workspaceProposal(text, {
          ...response,
          'previous': same ? prior.operation : null,
        });
        if (_current && action.commit != null) {
          beginWorkspaceReview();
        }
      } else {
        action = local;
      }
      if (!_current) return;
      messages.add({'role': 'user', 'text': text});
      Obj? operation;
      final reply = await action.resolve(
        context,
        check: current,
        verified: (value) => operation = value,
      );
      if (!_current) return;
      messages.add({'role': 'assistant', 'text': reply});
      if (operation == null || version == null || api == null) return;
      // The document is already saved. A conversation failure must never
      // replay the mutation or claim that the document write failed.
      try {
        final saved = await api.request('workspace_receipt', {
          ...header,
          ...operation!,
        });
        if (!_current) return;
        if (saved['version'] is! int || saved['version'] <= version) {
          throw const FormatException();
        }
        workspaceVersion = saved['version'];
        workspaceReference = (
          thread: header['thread'] as String,
          version: workspaceVersion!,
          operation: operation!,
        );
      } catch (_) {
        if (_current) {
          error = '本机变更已保存，对话回执未核实。请重开核对，勿重复提交。';
        }
      }
    });
    if (_current) reviewing = false;
  }
}
