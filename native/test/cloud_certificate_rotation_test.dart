import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';
import 'package:pace/workspace_incremental_sync.dart';

const _server = r"""
import os, sqlite3, ssl, sys
from contextlib import closing
from wsgiref.simple_server import make_server
from deploy.cloud.local_https import LocalHandler, LocalServer
from pace.cloud import account, create_app, digest
database, port, cert, key = sys.argv[1:]
app = create_app(database)
with closing(sqlite3.connect(database)) as db:
    existing = db.execute("SELECT 1 FROM accounts WHERE username='alice'").fetchone()
if not existing:
    account(database, "create", "alice")
    with closing(sqlite3.connect(database)) as db, db:
        db.execute("UPDATE accounts SET key_digest=? WHERE username='alice'", (digest("A"*43),))
context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
context.load_cert_chain(cert, key)
with make_server("127.0.0.1", int(port), app, LocalServer, LocalHandler) as server:
    server.socket = context.wrap_socket(server.socket, server_side=True)
    print("ready", flush=True)
    server.serve_forever()
""";

class _Network extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context);
}

Future<Process> startServer(
  String certificate,
  String database,
  int port,
) async {
  final server = await Process.start(
    Platform.environment['PACE_ROTATION_PYTHON'] ?? 'python',
    [
      '-u',
      '-c',
      _server,
      database,
      '$port',
      certificate,
      Platform.environment['PACE_ROTATION_KEY']!,
    ],
    workingDirectory: Platform.environment['PACE_ROTATION_REPO']!,
  );
  server.stderr.drain<void>();
  final ready = await server.stdout
      .transform(utf8.decoder)
      .transform(const LineSplitter())
      .first
      .timeout(const Duration(seconds: 15));
  if (ready != 'ready') throw StateError('Synthetic HTTPS server failed');
  return server;
}

Future<void> stopServer(Process server) async {
  server.kill();
  await server.exitCode.timeout(const Duration(seconds: 10));
}

void main() {
  final root = Platform.environment['PACE_ROTATION_REPO'];
  final aPath = Platform.environment['PACE_ROTATION_CERT_A'];
  final bPath = Platform.environment['PACE_ROTATION_CERT_B'];
  final database = Platform.environment['PACE_ROTATION_DATABASE'];
  final tokenFile = Platform.environment['PACE_ROTATION_TOKEN_FILE'];
  final phase = Platform.environment['PACE_ROTATION_PHASE'];
  final ready =
      root != null &&
      aPath != null &&
      bPath != null &&
      database != null &&
      tokenFile != null &&
      phase != null &&
      cloudDefaultOrigin.isNotEmpty;

  test(
    'pinned CloudClient and incremental transport survive an authorized rollout',
    () async {
      final origin = cloudOrigin(cloudDefaultOrigin);
      expect(origin.host, '127.0.0.1');
      await HttpOverrides.runWithHttpOverrides(() async {
        final certA = base64Encode(await File(aPath!).readAsBytes());
        final certB = base64Encode(await File(bPath!).readAsBytes());
        if (phase == 'old') {
          var server = await startServer(aPath, database!, origin.port);
          try {
            final cloud = await CloudClient.signIn(origin, 'alice', 'A' * 43);
            expect(cloud.account, jsonEncode([origin.toString(), 'alice']));
            expect((await cloud.request('GET')).revision, 0);
            final wire = await HttpWorkspaceSyncTransport.signIn(
              origin: origin,
              username: 'alice',
              password: 'A' * 43,
              pinnedCertificateBase64: certA,
            );
            expect((await wire.pullPage()).changes, isEmpty);
            await File(tokenFile!).writeAsString(wire.token);
            await stopServer(server);
            server = await startServer(bPath, database, origin.port);
            await expectLater(
              cloud.request('GET'),
              throwsA(isA<HandshakeException>()),
            );
            await expectLater(
              wire.pullPage(),
              throwsA(isA<HandshakeException>()),
            );
          } finally {
            await stopServer(server);
          }
        } else {
          final server = await startServer(bPath, database!, origin.port);
          try {
            final cloud = await CloudClient.signIn(origin, 'alice', 'A' * 43);
            expect(cloud.account, jsonEncode([origin.toString(), 'alice']));
            expect((await cloud.request('GET')).revision, 0);
            final replacement = HttpWorkspaceSyncTransport(
              origin: origin,
              token: await File(tokenFile!).readAsString(),
              pinnedCertificateBase64: certB,
            );
            expect((await replacement.pullPage()).changes, isEmpty);
          } finally {
            await stopServer(server);
          }
        }
      }, _Network());
    },
    skip: !ready,
  );
}
