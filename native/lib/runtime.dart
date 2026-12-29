part of 'main.dart';

abstract interface class AssistantClient {
  Future<Obj> request(String op, Obj body);
}

/// An optional transport capability, not a model-authored "thinking" stream.
/// Progress is finite, app-defined tool states with no personal data.
abstract interface class AgentProgressClient implements AssistantClient {
  Future<Obj> requestWithProgress(
    String op,
    Obj body,
    void Function(String phase, int step) onProgress,
  );
}

abstract interface class StoppableAgentClient implements AgentProgressClient {
  Future<void> stopAgent();
}

abstract interface class ScopedAssistantClient implements AssistantClient {
  Future<void> switchScope(String scope, int epoch);
}

/// Only helpers with an account-scoped projection can join cloud history.
abstract interface class AssistantHistoryClient
    implements ScopedAssistantClient {
  bool canSyncHistory(String scope);
}

class LocalAssistantClient
    implements AssistantHistoryClient, StoppableAgentClient {
  LocalAssistantClient(
    this.folder, {
    this.executable,
    this.baseArguments = const [],
    this.workingDirectory,
    @visibleForTesting MethodChannel? platformChannel,
  }) : _platform = platformChannel ?? (Platform.isAndroid ? channel : null);
  final String folder;
  final String? executable;
  final List<String> baseArguments;
  final String? workingDirectory;
  static const channel = MethodChannel('pace/assistant');
  final MethodChannel? _platform;
  bool _scopeReady = false;
  Process? _process;
  StreamIterator<String>? _output;
  Future<void> _tail = Future.value();
  Future<void> _providerTail = Future.value();
  final Map<String,Future<Obj>> _providerReads = {};
  Future<void>? _scopeActivation;
  String _scope = _localProfile;
  int _epoch = 0;
  bool _closed = false;
  int _requests = 0;
  static int _nextRunId = 0;
  final _stoppedRuns = <int>{};
  ({int id, String scope, int epoch, void Function(String, int) emit})?
  _agentRun;

  static const _progressPhases = {
    'thinking',
    'reading',
    'reading_workspace',
    'planning',
    'validating',
    'retrying',
  };

  void _deliverProgress(dynamic raw, String scope, int epoch) {
    final active = _agentRun;
    if (_closed ||
        active == null ||
        raw is! Map ||
        active.scope != scope ||
        active.epoch != epoch ||
        scope != _scope ||
        epoch != _epoch ||
        raw['runId'] != active.id ||
        !_progressPhases.contains(raw['phase']) ||
        raw['step'] is! int ||
        raw['step'] < 1 ||
        raw['step'] > 5)
      return;
    active.emit(raw['phase'] as String, raw['step'] as int);
  }

  Future<dynamic> _nativeProgress(MethodCall call) async {
    if (call.method != 'agent_progress') return null;
    final raw = call.arguments;
    if (raw is Map && raw['scope'] is String && raw['epoch'] is int) {
      _deliverProgress(raw, raw['scope'] as String, raw['epoch'] as int);
    }
    return null;
  }

  @override
  Future<void> stopAgent() async {
    final active = _agentRun;
    if (_closed || active == null || active.scope != _scope || active.epoch != _epoch) return;
    // Invalidate before asking the native worker. A late result cannot
    // reanimate progress, expose a preview or be accepted as a receipt.
    _stoppedRuns.add(active.id);
    _agentRun = null;
    _platform?.setMethodCallHandler(null);
    final prior = _tail;
    final onlyActive = _requests == 1;
    if (_platform != null) {
      final cancellation = () async {
        var accepted = false;
        try {
          accepted = await _platform.invokeMethod<bool>('cancel_agent', {
            'runId': active.id, 'scope': active.scope, 'epoch': active.epoch,
          }).timeout(const Duration(seconds: 3)) == true;
        } catch (_) {
          // Still stop waiting in the UI; if a native worker cannot
          // acknowledge cancellation, keep its queue serial.
        }
        if (!accepted) await prior;
      }();
      if (onlyActive) _tail = cancellation;
      return;
    }

    final process = _process;
    if (process == null) return;
    final output = _output;
    _process = null;
    _output = null;
    final cancellation = () async {
      try {
        if (!process.kill()) {
          await prior;
          return;
        }
        await process.exitCode.timeout(const Duration(seconds: 4));
      } catch (_) {
        await prior;
      } finally {
        if (output != null) unawaited(output.cancel());
      }
    }();
    if (onlyActive) _tail = cancellation;
  }

  void _checkRun(int? runId) {
    if (_stoppedRuns.contains(runId)) throw const FormatException('已停止等待本轮助手。');
  }

  @override
  bool canSyncHistory(String scope) =>
      !_closed && _requests == 0 && _scope != _localProfile && _scope == scope;

  @override
  Future<void> switchScope(String scope, int epoch) async {
    if (_closed) return;
    if (scope == _scope &&
        epoch == _epoch &&
        (_platform == null || _scopeReady))
      return;
    if (scope != _scope || epoch != _epoch) _requests = 0;
    _agentRun = null;
    _scope = scope;
    _epoch = epoch;
    // Do not wait for another account's pending model request. The native
    // channel must acknowledge the new identity before receiving any body.
    _tail = Future.value();
    _providerTail = Future.value();
    _providerReads.clear();
    if (_platform != null) {
      _scopeReady = false;
      final pending = _activate(scope, epoch);
      _scopeActivation = pending;
      _tail = pending;
      await pending;
      return;
    }
    final process = _process;
    final output = _output;
    _process = null;
    _output = null;
    if (process != null) {
      try {
        process.kill();
      } catch (_) {}
    }
    if (output != null) unawaited(output.cancel());
  }

  Future<void> _activate(String scope, int epoch) async {
    try {
      final accepted = await _platform!.invokeMethod<bool>('set_scope', {
        'scope': scope,
        'epoch': epoch,
      });
      if (!_closed && scope == _scope && epoch == _epoch) {
        _scopeReady = accepted == true;
      }
    } on Exception {
      // An unawaited switch (e.g. during start-up) cannot leak a channel
      // exception. Requests below retry the handshake and fail closed.
      if (scope == _scope && epoch == _epoch) _scopeReady = false;
    }
  }

  @override
  Future<Obj> request(String op, Obj body) {
    if (_platform != null && op.startsWith('provider_')) {
      final scope = _scope, epoch = _epoch;
      final read = op == 'provider_get' || op == 'provider_models';
      // Provider metadata cannot block the native device-level configure lane.
      // Keep one native read per kind across dialog closes and scope switches.
      if (read) {
        if (_providerReads.containsKey(op)) {
          return Future.error(const FormatException('订阅仍在刷新，可切换服务或稍后重试。'));
        }
        late Future<Obj> next;
        next = _performProvider(op, body, scope, epoch).timeout(const Duration(seconds: 45)).whenComplete(() {
          if (identical(_providerReads[op], next)) _providerReads.remove(op);
        });
        _providerReads[op] = next;
        return next;
      }
      final next = _providerTail.then((_) => _performProvider(op, body, scope, epoch));
      _providerTail = next.then<void>((_) {}, onError: (Object _) {});
      return next;
    }
    return _enqueue(op, body, null);
  }

  Future<Obj> _performProvider(String op, Obj body, String scope, int epoch) async {
    await _scopeActivation;
    _checkScope(scope, epoch);
    return _perform(op, body, scope, epoch, null);
  }

  @override
  Future<Obj> requestWithProgress(
    String op,
    Obj body,
    void Function(String phase, int step) onProgress,
  ) {
    if (op != 'assistant_preview' && op != 'workspace_agent_continue' && op != 'workspace_note_continue') return request(op, body);
    return _enqueue(op, body, onProgress);
  }

  Future<Obj> _enqueue(String op, Obj body, void Function(String, int)? emit) {
    final reqScope = _scope;
    final reqEpoch = _epoch;
    _requests++;
    final next = _tail
        .then((_) async {
          _checkScope(reqScope, reqEpoch);
          final runId = emit == null ? null : ++_nextRunId;
          if (runId != null) {
            _agentRun = (
              id: runId,
              scope: reqScope,
              epoch: reqEpoch,
              emit: emit!,
            );
            _platform?.setMethodCallHandler(_nativeProgress);
          }
          try {
            return await _perform(op, body, reqScope, reqEpoch, runId);
          } finally {
            if (runId != null) _stoppedRuns.remove(runId);
            if (runId != null && _agentRun?.id == runId) {
              _agentRun = null;
              _platform?.setMethodCallHandler(null);
            }
          }
        })
        .whenComplete(() {
          if (reqScope == _scope && reqEpoch == _epoch) _requests--;
        });
    _tail = next.then<void>((_) {}, onError: (Object _) {});
    return next;
  }

  void _checkScope(String reqScope, int reqEpoch) {
    if (_closed) throw const FormatException('助手已关闭。');
    if (reqScope != _scope || reqEpoch != _epoch) {
      throw const FormatException('账号或工作区已切换，旧请求已取消。');
    }
  }

  Future<Obj> _perform(
    String op,
    Obj body,
    String reqScope,
    int reqEpoch,
    int? runId,
  ) async {
    _checkScope(reqScope, reqEpoch);
    _checkRun(runId);
    final data = {'op': op, 'body': body, if (runId != null) 'runId': runId};
    final Obj result;
    if (_platform != null) {
      if (!_scopeReady) await _activate(reqScope, reqEpoch);
      _checkScope(reqScope, reqEpoch);
      if (!_scopeReady) throw const FormatException('助手工作区未核实，请重试。');
      final response = await _platform.invokeMethod<dynamic>('request', {
        ...data,
        'scope': reqScope,
        'epoch': reqEpoch,
      });
      _checkScope(reqScope, reqEpoch);
      _checkRun(runId);
      result = jsonDecode(jsonEncode(response));
    } else {
      Process? process;
      try {
        if (_process == null) {
          final exe =
              executable ??
              '${File(Platform.resolvedExecutable).parent.path}/assistant/pace-assistant.exe';
          final started = await Process.start(exe, [
            ...baseArguments,
            '--folder',
            folder,
            '--scope',
            reqScope,
          ], workingDirectory: workingDirectory ?? File(exe).parent.path);
          if (_closed || reqScope != _scope || reqEpoch != _epoch) {
            started.kill();
            throw const FormatException('账号或工作区已切换，旧请求已取消。');
          }
          unawaited(started.stderr.drain<void>());
          _process = started;
          _output = StreamIterator(
            started.stdout
                .transform(utf8.decoder)
                .transform(const LineSplitter()),
          );
          unawaited(
            started.exitCode.then((_) {
              if (identical(_process, started)) _process = null;
            }),
          );
        }
        process = _process!;
        final output = _output!;
        process.stdin.add(utf8.encode('${jsonEncode(data)}\n'));
        await process.stdin.flush();
        final clock = Stopwatch()..start();
        final limit = op == "provider_get" ? const Duration(seconds: 10) : const Duration(minutes: 5);
        Obj? finalResult;
        var frames = 0;
        while (finalResult == null) {
          final remaining = limit - clock.elapsed;
          if (remaining <= Duration.zero ||
              !await output.moveNext().timeout(remaining)) {
            throw const ProcessException('pace-assistant', []);
          }
          _checkScope(reqScope, reqEpoch);
          _checkRun(runId);
          final decoded = jsonDecode(output.current) as Obj;
          if (runId != null && decoded.containsKey('agentProgress')) {
            if (++frames > 40)
              throw const ProcessException('pace-assistant', []);
            _deliverProgress(decoded['agentProgress'], reqScope, reqEpoch);
          } else {
            finalResult = decoded;
          }
        }
        result = finalResult;
      } on FormatException {
        rethrow;
      } catch (_) {
        if (identical(_process, process)) {
          _process?.kill();
          _process = null;
        }
        _checkScope(reqScope, reqEpoch);
        _checkRun(runId);
        throw const FormatException('内置助手没有响应，请重试。若持续出现，请检查安装文件。');
      }
    }
    if (result['error'] != null)
      throw FormatException(result['error'].toString());
    return result;
  }

  Future<void> close() async {
    _closed = true;
    _agentRun = null;
    _platform?.setMethodCallHandler(null);
    await _tail;
    final process = _process;
    if (process != null) {
      await process.stdin.close();
      await process.exitCode.timeout(
        const Duration(seconds: 4),
        onTimeout: () {
          process.kill();
          return -1;
        },
      );
    }
    await _output?.cancel();
  }
}
