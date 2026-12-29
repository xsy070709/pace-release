part of 'main.dart';

extension _GroupChanges on _CloudAccount {
  Future<void> applyGroups({
    required _WorkspaceScope scope,
    required String projectId,
    required int version,
    required String epoch,
    required String before,
    List<String>? ids,
    List<String>? names,
  }) => _runAfterCurrent(() async {
    final session = client;
    final bridge = _incremental;
    if (_disposed ||
        session == null ||
        bridge == null ||
        !owner.sameScope(scope))
      return;
    final engine = bridge.engine;

    void check({bool afterUpgrade = false}) {
      if (_disposed ||
          _paused ||
          client != session ||
          bridge != _incremental ||
          !owner.sameScope(scope) ||
          session.account != _profile ||
          owner._writeBlocked ||
          owner.ghost != null ||
          owner.queue != null ||
          _legacyReview ||
          _recoveryReview ||
          engine.scheduleMode == null ||
          engine.reconcileRequired ||
          engine.epoch != epoch ||
          engine.outbox.isNotEmpty ||
          engine.conflicts.isNotEmpty ||
          conflict != null ||
          owner.cloudBinding?['scheduleNamespace'] !=
              engine.scheduleMode?.namespace ||
          _needsReopen ||
          _pendingSave ||
          owner.cloudBinding == null ||
          _scheduleDirty ||
          _baseDigest(owner.cloudBinding!) != _cloudDigest(_local) ||
          before != jsonEncode(owner.workspace) ||
          !afterUpgrade &&
              engine
                      .record(SyncRecordKind.scheduleProject, projectId)
                      ?.version !=
                  version) {
        throw const CloudException('工作区或项目已变化，请先完成同步并重新核对分组');
      }
    }

    try {
      await owner.saving;
      check();
      await engine.refresh();
      check();
      if (ids == null) {
        final current = engine.record(
          SyncRecordKind.scheduleProject,
          projectId,
        );
        if (current == null ||
            current.deleted ||
            current.payload?['group_schema'] != null) {
          throw const CloudException('请重新核对升级状态');
        }
        final upgraded = await _ensureCutover(session).upgradeGroups(
          projectId: projectId,
          version: version,
          epoch: epoch,
          namespace: engine.scheduleMode!.namespace,
        );
        check();
        await engine.refresh();
        check(afterUpgrade: true);
        final record = engine.record(SyncRecordKind.scheduleProject, projectId);
        if (record == null ||
            record.version < upgraded ||
            record.payload?['group_schema'] != 2) {
          throw const CloudException('分组升级尚未读回，请先同步');
        }
        await _materializeScheduleFromBridge(bridge, allowDialog: false);
      } else {
        final staged = jsonDecode(jsonEncode(owner._activeWorkspace)) as Obj;
        editStableGroups(
          workspace: staged,
          projectId: projectId,
          ids: ids,
          names: names!,
        );
        await _commit(before, staged, incremental: true, allowDialog: false);
        if (_disposed || client != session || !owner.sameScope(scope)) return;
        // Calendar undo snapshots store numeric group positions. Applying a
        // snapshot captured before this reorder could put tasks in other groups.
        owner.undo = null;
        _durable = _cloudDigest(_local);
        _scheduleDirty = true;
        await _sync(manual: true);
        return;
      }
      if (!_disposed && client == session) _done();
    } on IncrementalSyncException catch (error) {
      if (_disposed || client != session) return;
      final message = switch (error.code) {
        'reset_required' => '云端已恢复，请重新登录并核对本机稿',
        'group_upgrade_conflict' => '其他设备已编辑该项目，请先同步后再确认',
        'group_history_quota_exceeded' => '分组历史超出上限，请联系管理员',
        _ =>
          error.statusCode == 404 || error.statusCode == 405
              ? '该服务器未开放分组升级或项目不存在，已保留当前分组'
              : '未能核实升级结果，请先同步检查当前项目',
      };
      _setStatus(message, canRetry: true);
    } catch (error) {
      if (!_disposed && client == session)
        _setStatus(_cloudError(error), canRetry: true);
    } finally {
      if (!_disposed && client == session) _schedule(_cloudPoll);
    }
    if (!_disposed && client == session && owner.mounted) owner.toast(status);
  });
}

extension ProjectGroupActions on PaceState {
  Future<void> manageGroups(Obj project) async {
    final id = project['cloudId'];
    final engine = _cloud._incremental?.engine;
    final epoch = engine?.epoch;
    if (id is! String ||
        epoch == null ||
        engine == null ||
        !mounted ||
        !projects.contains(project))
      return;
    final record = engine.record(SyncRecordKind.scheduleProject, id);
    if (record == null ||
        record.deleted ||
        _cloud.client == null ||
        cloudBinding?['scheduleBase']?['schedule_project:$id']?['version'] !=
            record.version ||
        engine.conflicts.isNotEmpty ||
        engine.outbox.isNotEmpty ||
        project['groups'] is! List ||
        (project['cloudGroupIds'] != null &&
            (project['cloudGroupIds'] as List).length !=
                (project['groups'] as List).length) ||
        (record.payload?['group_schema'] == 2) !=
            (project['cloudGroupIds'] != null)) {
      toast('请先完成同步并处理冲突');
      return;
    }
    final scope = activeScope;
    final before = jsonEncode(workspace);
    final ids = (project['cloudGroupIds'] as List?)?.cast<String>().toList();
    final names = List<String>.from(project['groups'] as List);
    final counts = <String, int>{};
    if (ids != null) {
      for (final item in data) {
        if (item['p'] != project['idx'] ||
            item['task'] != true && item['d'] != null)
          continue;
        final index = item['group'] ?? 0;
        if (index is! int || index < 0 || index >= ids.length) {
          toast('事项缺少可靠的原分组，请先核对');
          return;
        }
        counts.update(ids[index], (v) => v + 1, ifAbsent: () => 1);
      }
    }
    final result = await _workspaceDialog<bool>(
      context: context,
      owner: this,
      builder:
          (ctx) =>
              ids == null
                  ? AlertDialog(
                    title: const Text('升级这个项目的分组？'),
                    scrollable: true,
                    content: Text(
                      '账号 ${_cloud.client?.username} · ${project['name']}\n'
                      '升级后用稳定标识关联待办，重名分组也可区分。旧版客户端不能再编辑本项目分组和关联任务。请先保存各端草稿，确认所有设备均已升级。仅用于合成测试账号。',
                    ),
                    actions: [
                      TextButton(
                        onPressed: () => Navigator.pop(ctx, false),
                        child: const Text('取消'),
                      ),
                      FilledButton(
                        onPressed: () => Navigator.pop(ctx, true),
                        child: const Text('已确认，升级分组'),
                      ),
                    ],
                  )
                  : StatefulBuilder(
                    builder: (ctx, refresh) {
                      void move(int i, int step) => refresh(() {
                        ids.insert(i + step, ids.removeAt(i));
                        names.insert(i + step, names.removeAt(i));
                      });
                      return AlertDialog(
                        scrollable: true,
                        title: Text('管理分组 · ${project['name']}'),
                        content: SizedBox(
                          width: 390,
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            crossAxisAlignment: CrossAxisAlignment.stretch,
                            children: [
                              const Text('改名或移动会保留任务归属。删除前请先移走组内的任务。'),
                              for (var i = 0; i < ids.length; i++) ...[
                                TextFormField(
                                  key: ValueKey('group-name-${ids[i]}'),
                                  initialValue: names[i],
                                  decoration: InputDecoration(
                                    labelText:
                                        '第 ${i + 1} 组 · ${counts[ids[i]] ?? 0} 项',
                                  ),
                                  onChanged:
                                      (text) =>
                                          refresh(() => names[i] = text.trim()),
                                ),
                                Row(
                                  mainAxisAlignment: MainAxisAlignment.end,
                                  children: [
                                    IconButton(
                                      tooltip: '上移',
                                      onPressed:
                                          i > 0 ? () => move(i, -1) : null,
                                      icon: const Icon(Icons.arrow_upward),
                                    ),
                                    IconButton(
                                      tooltip: '下移',
                                      onPressed:
                                          i + 1 < ids.length
                                              ? () => move(i, 1)
                                              : null,
                                      icon: const Icon(Icons.arrow_downward),
                                    ),
                                    IconButton(
                                      tooltip: '移除空组',
                                      onPressed:
                                          ids.length > 1 &&
                                                  (counts[ids[i]] ?? 0) == 0
                                              ? () => refresh(() {
                                                names.removeAt(i);
                                                ids.removeAt(i);
                                              })
                                              : null,
                                      icon: const Icon(
                                        Icons.remove_circle_outline,
                                      ),
                                    ),
                                  ],
                                ),
                              ],
                            ],
                          ),
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(ctx, false),
                            child: const Text('取消'),
                          ),
                          FilledButton(
                            onPressed:
                                ids.isEmpty || names.any((n) => n.isEmpty)
                                    ? null
                                    : () => Navigator.pop(ctx, true),
                            child: const Text('保存分组'),
                          ),
                        ],
                      );
                    },
                  ),
    );
    if (result != true || !mounted || !sameScope(scope)) return;
    await _cloud.applyGroups(
      scope: scope,
      projectId: id,
      version: record.version,
      epoch: epoch,
      before: before,
      ids: ids,
      names: names,
    );
  }
}
