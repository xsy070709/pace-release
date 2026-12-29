import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

/// Retain only error types, numeric OS codes and statuses. Neither the
/// request path nor the raw error line belongs in a test failure.
class LoopbackDiagnostics {
  // LocalHandler writes "METHOD /path 401". Older fixtures use the
  // standard WSGI log format with a quoted request and response size.
  static final _http = RegExp(
    r'^\S+ - - \[[^\]]+\] (?:"[A-Z]+ \S+ HTTP/[\d.]+"|[A-Z]+ /\S*) '
    r'([1-5]\d\d)(?: (?:\d+|-))?$',
  );
  static final _error = RegExp(
    r'^(?:ssl\.|sqlite3\.)?[A-Za-z]{1,40}Error\b(?:: \[(?:WinError|Errno) \d{1,6}\])?',
  );
  final _tail = <String>[];
  int _denied = 0;
  int get deniedRequests => _denied;

  void record(String line) {
    final code = _http.firstMatch(line)?.group(1);
    final safe =
        code == null ? _error.firstMatch(line)?.group(0) : 'HTTP $code';
    if (safe == null) return;
    // The exact count is an assertion, independent of the bounded log tail.
    if (code == '401') _denied++;
    if (_tail.length == 20) _tail.removeAt(0);
    _tail.add(safe);
  }

  void clear() {
    _tail.clear();
    _denied = 0;
  }

  @override
  String toString() => _tail.toString();
}

/// One listener per test file on the pinned port. Give each independent
/// scenario distinct names and client stores. Register start with setUpAll.
class LoopbackCloudFixture {
  LoopbackCloudFixture(this.root, this.names);
  final String? root;
  final List<String> names;
  final _cert = Platform.environment['PACE_CLOUD_TEST_CERT_FILE'];
  final _key = Platform.environment['PACE_CLOUD_TEST_KEY_FILE'];
  bool get skip =>
      root == null ||
      _cert == null ||
      _key == null ||
      cloudDefaultOrigin.isEmpty;
  final diagnostics = LoopbackDiagnostics();
  late final String _database;
  late final Map<String, String> _keys;
  String keyFor(String name) => _keys[name]!;

  Future<void> disableAccount(String name) async {
    if (!_keys.containsKey(name)) throw StateError('Unknown fixture account');
    final result =
        await Process.run(Platform.environment['PACE_PYTHON'] ?? 'python', [
          '-c',
          'import sys; from pace.cloud import account; '
              'account(sys.argv[1], "disable", sys.argv[2])',
          _database,
          name,
        ], workingDirectory: root!);
    if (result.exitCode != 0) {
      throw StateError('Fixture account disable failed (${result.exitCode})');
    }
  }

  Future<void> start() async {
    final origin = cloudOrigin(cloudDefaultOrigin);
    if (origin.host != '127.0.0.1') {
      throw StateError('Cloud tests require the loopback HTTPS origin');
    }
    final dir = await Directory.systemTemp.createTemp('pace-loopback-');
    addTearDown(() => dir.delete(recursive: true));
    _database = '${dir.path}/cloud.sqlite3';
    final direct = Platform.environment['PACE_LOOPBACK_EXECUTABLE'];
    final python = Platform.environment['PACE_PYTHON'] ?? 'python';
    final server = await Process.start(
      direct ?? python,
      [
        '-u',
        '-m',
        'native.test.loopback_cloud_server',
        _database,
        '${origin.port}',
        _cert!,
        _key!,
        ...names,
      ],
      workingDirectory: root!,
      environment: {if (direct != null) '__PYVENV_LAUNCHER__': python},
    );
    addTearDown(() async {
      File('${dir.path}/stop').createSync(exclusive: true);
      // Send an explicit byte on normal shutdown. An inherited Windows pipe
      // handle can delay EOF until after the tester itself exits.
      try {
        server.stdin.writeln();
        await server.stdin.flush();
      } on IOException {
        // The startup error may already have closed the pipe.
      } finally {
        try {
          await server.stdin.close();
        } on IOException {
          // Still wait for the exit code below.
        }
      }
      final run = Platform.environment['PACE_LOOPBACK_RUN'];
      await waitForExit(
        server.exitCode,
        closed: () => run != null && File('$run/closed').existsSync(),
        terminate: () => server.kill(),
        delayed: () => File('$run/late-exit').createSync(exclusive: true),
      );
    });
    // Never log the readiness line. It contains the generated login keys.
    final drained = server.stderr
        .transform(const Utf8Decoder(allowMalformed: true))
        .transform(const LineSplitter())
        .forEach(diagnostics.record);
    _keys = await readKeys(server.stdout, drained.then((_) => server.exitCode));
  }

  /// Closing the socket and collecting the Windows process exit code are
  /// different events. Only a close acknowledgement from this run allows
  /// extra time to reap the process. Still require a successful exit.
  Future<void> waitForExit(
    Future<int> exit, {
    required bool Function() closed,
    required void Function() terminate,
    required void Function() delayed,
  }) async {
    Never stop() {
      terminate();
      throw StateError('HTTPS fixture failed to stop');
    }

    final code = await exit.timeout(
      const Duration(seconds: 5),
      onTimeout: () {
        if (!closed()) stop();
        delayed();
        return exit.timeout(const Duration(seconds: 15), onTimeout: stop);
      },
    );
    if (code != 0) {
      throw StateError('HTTPS fixture exited abnormally (exit $code)');
    }
  }

  /// Only the first stdout line can contain the readiness payload. On EOF,
  /// finish reading diagnostics within the same ten-second startup budget.
  Future<Map<String, String>> readKeys(
    Stream<List<int>> output,
    Future<int> exitAfterDrain,
  ) async {
    Future<String> readReady() async {
      try {
        return await output
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .first;
      } on StateError {
        final code = await exitAfterDrain;
        throw StateError(
          'HTTPS fixture exited before readiness (exit $code): $diagnostics',
        );
      }
    }

    try {
      final ready = await readReady().timeout(const Duration(seconds: 10));
      final decoded = jsonDecode(ready);
      if (decoded is! Map ||
          names.any(
            (name) => decoded[name] is! String || decoded[name] == '',
          )) {
        throw const FormatException();
      }
      return {for (final name in names) name: decoded[name] as String};
    } on TimeoutException {
      throw StateError('HTTPS fixture readiness timed out: $diagnostics');
    } on FormatException {
      throw StateError('Invalid HTTPS fixture readiness response');
    }
  }
}
