part of 'main.dart';

const cloudDefaultOrigin = String.fromEnvironment('PACE_CLOUD_ORIGIN');
const _cloudTestCertificate = String.fromEnvironment('PACE_LOCAL_CLOUD_CERT');
const _cloudPrivateCertificate = String.fromEnvironment(
  'PACE_PRIVATE_CLOUD_CERT',
);
final _cloudUsername = RegExp(r'^[a-z][a-z0-9_-]{2,31}$');
final _cloudKey = RegExp(r'^[A-Za-z0-9_-]{43}$');
final _cloudPassword = RegExp(r'^[!-~]{12,128}$');

Uri cloudOrigin(String value) {
  final uri = Uri.parse(value.trim());
  if (uri.scheme != 'https' ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty ||
      uri.hasQuery ||
      uri.hasFragment ||
      (uri.path.isNotEmpty && uri.path != '/') ||
      (uri.hasPort && (uri.port < 1 || uri.port > 65535))) {
    throw const FormatException('请输入 HTTPS 服务器地址');
  }
  return Uri(
    scheme: 'https',
    host: uri.host.toLowerCase(),
    port: uri.hasPort && uri.port != 443 ? uri.port : null,
  );
}

bool _cloudTestOrigin(Uri origin) =>
    _cloudTestCertificate.isNotEmpty &&
    origin.host == '127.0.0.1' &&
    cloudDefaultOrigin.isNotEmpty &&
    origin == cloudOrigin(cloudDefaultOrigin);

String _cloudCertificateFor(Uri origin) {
  if (_cloudTestOrigin(origin)) return _cloudTestCertificate;
  if (_cloudPrivateCertificate.isNotEmpty &&
      cloudDefaultOrigin.isNotEmpty &&
      origin == cloudOrigin(cloudDefaultOrigin)) {
    return _cloudPrivateCertificate;
  }
  return '';
}

Object? _canonical(Object? value) {
  if (value is Map) {
    final keys = value.keys.cast<String>().toList()..sort();
    return {for (final key in keys) key: _canonical(value[key])};
  }
  if (value is List) return value.map(_canonical).toList();
  return value;
}

String _cloudDigest(Obj data) =>
    sha256.convert(utf8.encode(jsonEncode(_canonical(data)))).toString();

const _cloudFields = {
  // device_uid is a portable random event marker. Android provider IDs,
  // source UIDs and calendar mappings live only in deviceCalendars.
  'data': {
    'id',
    't',
    'd',
    's',
    'e',
    'task',
    'priority',
    'p',
    'group',
    'rem',
    'loc',
    'remark',
    'due',
    'done',
    'short',
    'rep',
    'until',
    'series',
    'seriesDay',
    'all_day',
    'endDay',
    'device_uid',
  },
  'projects': {'idx', 'name', 'c', 'start', 'end', 'groups', 'visible', 'fold'},
  'countdowns': {'id', 'day', 'title'},
};

Obj _cloudWorkspace(Object? value) {
  if (value is! Map || value['seq'] is! int || (value['seq'] as int) < 0) {
    throw const FormatException('云端数据格式无效');
  }
  final result = <String, dynamic>{'seq': value['seq']};
  for (final entry in _cloudFields.entries) {
    final rows = value[entry.key];
    if (rows is! List || rows.any((item) => item is! Map)) {
      throw const FormatException('云端数据格式无效');
    }
    result[entry.key] = <Obj>[
      for (final row in rows)
        {
          for (final key in entry.value)
            if (row.containsKey(key))
              key: row[key] is List ? List<dynamic>.of(row[key]) : row[key],
        },
    ];
  }
  return result;
}

bool _cloudEmpty(Obj value) =>
    _cloudFields.keys.every((key) => (value[key] as List).isEmpty);

Obj _emptyCloud() =>
    _cloudWorkspace({...emptyCalendar(), 'countdowns': <Obj>[]});

Obj _readCloudWorkspace(Object? value) {
  final root = _cloudWorkspace(value);
  Never invalid() => throw const FormatException('云端数据格式无效');
  bool textFields(Obj row, List<String> keys) =>
      keys.every((key) => !row.containsKey(key) || row[key] is String);
  bool integerFields(Obj row, List<String> keys) =>
      keys.every((key) => !row.containsKey(key) || row[key] is int);
  bool boolFields(Obj row, List<String> keys) =>
      keys.every((key) => !row.containsKey(key) || row[key] is bool);
  final ids = <int>{};
  bool id(Object? value) =>
      value is int &&
      value > 0 &&
      value <= (root['seq'] as int) &&
      ids.add(value);
  for (final row in root['data'] as List<Obj>) {
    if (!id(row['id']) ||
        row['t'] is! String ||
        (row['all_day'] == true
            ? (!integerFields(row, ['s', 'e']) ||
                row.containsKey('s') != row.containsKey('e'))
            : (row['s'] is! int || row['e'] is! int)) ||
        !textFields(row, ['loc', 'remark', 'short']) ||
        !integerFields(row, [
          'priority',
          'p',
          'group',
          'rem',
          'due',
          'until',
          'seriesDay',
          'endDay',
        ]) ||
        !boolFields(row, ['task', 'done', 'all_day']) ||
        (row['d'] != null && row['d'] is! int) ||
        (row['series'] != null && row['series'] is! int) ||
        (row['rep'] != null && row['rep'] is! String) ||
        (row['device_uid'] != null &&
            (row['device_uid'] is! String ||
                !RegExp(r'^[0-9a-f]{32}$').hasMatch(row['device_uid']))) ||
        (row['all_day'] == true &&
            (row['d'] is! int ||
                row['endDay'] is! int ||
                (row['endDay'] as int) <= (row['d'] as int))))
      invalid();
  }
  for (final row in root['projects'] as List<Obj>) {
    if (row['idx'] is! int ||
        row['name'] is! String ||
        !textFields(row, ['c']) ||
        !integerFields(row, ['start', 'end']) ||
        !boolFields(row, ['visible', 'fold']) ||
        (row.containsKey('groups') &&
            (row['groups'] is! List ||
                (row['groups'] as List).any((e) => e is! String))))
      invalid();
  }
  final countdownIds = <int>{};
  for (final row in root['countdowns'] as List<Obj>) {
    // Early cloud snapshots stored countdowns without IDs.
    final id = row['id'];
    if (row['day'] is! int ||
        row['title'] is! String ||
        (id != null && (id is! int || id <= 0 || !countdownIds.add(id))))
      invalid();
  }
  return root;
}

class CloudException implements Exception {
  const CloudException(this.message, [this.code, this.reason]);
  final String message;
  final int? code;
  final String? reason;
  @override
  String toString() => message;
}

CloudException parseCloudHttpError(int code, List<int> bodyBytes) {
  String? reason;
  if (bodyBytes.isNotEmpty) {
    try {
      final parsed = jsonDecode(utf8.decode(bodyBytes));
      if (parsed is Map && parsed['error'] is String) {
        reason = parsed['error'] as String;
      }
    } catch (_) {}
  }
  if (code == 401) return CloudException('登录已失效，请重新登录', 401, reason);
  if (code == 409 && reason == 'workspace_migrated') {
    return CloudException('云端日程已升级为记录级同步，请更新客户端后再同步', 409, reason);
  }
  if (code == 409) return CloudException('云端刚刚有更新', 409, reason);
  if (code == 413) return CloudException('同步数据超过 4 MiB', 413, reason);
  return CloudException('服务器返回 $code', code, reason);
}

typedef _CloudVersion = ({int revision, String stamp, Obj? workspace});

class CloudClient {
  CloudClient._(this.origin, this.username, this._token);
  final Uri origin;
  final String username, _token;
  final Set<HttpClient> _active = {};
  String get account => jsonEncode([origin.toString(), username]);
  Obj get _session => {
    'origin': origin.toString(),
    'username': username,
    'token': _token,
  };

  void abort() {
    for (final active in _active.toList()) {
      active.close(force: true);
    }
    _active.clear();
  }

  static Future<String> registrationMode(
    Uri origin, {
    Set<HttpClient>? active,
  }) async {
    try {
      final result = await _exchange(
        origin,
        'GET',
        '/v1/account/register',
        null,
        null,
        active,
      );
      final mode = result['mode'];
      if (mode != 'closed' && mode != 'invitation' && mode != 'self_service') {
        throw const FormatException('服务器注册模式响应无效');
      }
      return mode as String;
    } on CloudException catch (e) {
      if (e.code == 404 || e.code == 405) return 'invitation';
      rethrow;
    }
  }

  static Future<void> registerPassword(
    Uri origin,
    String username,
    String password, {
    Set<HttpClient>? active,
  }) async {
    if (!_cloudUsername.hasMatch(username) ||
        !_cloudPassword.hasMatch(password)) {
      throw const FormatException('账号须为3–32位小写字母、数字、下划线或连字符；密码为12–128位英文可见字符。');
    }
    try {
      final result = await _exchange(
        origin,
        'POST',
        '/v1/account/register',
        null,
        {'username': username, 'password': password},
        active,
      );
      if (result['username'] != username || result['registered'] != true) {
        throw const FormatException('未确认注册结果，请先尝试登录。');
      }
    } on CloudException catch (e) {
      if (e.reason == 'username_unavailable') {
        throw const CloudException('账号名不可用，请换一个，或直接登录已注册的账号。', 409);
      }
      if (e.reason == 'registration_capacity')
        throw const CloudException('当前注册名额已满，请联系管理员。', 403);
      if (e.reason == 'registration_closed')
        throw const CloudException('服务器暂未开放自助注册。', 403);
      if (e.code == 429) throw const CloudException('操作过于频繁，请一分钟后再试。', 429);
      rethrow;
    }
  }

  /// Exchanging an invite creates an account. Never retry an ambiguous
  /// response automatically, and never send an existing device session.
  static Future<String> register(
    Uri origin,
    String username,
    String invitation, {
    Set<HttpClient>? active,
  }) async {
    origin = cloudOrigin(origin.toString());
    if (!_cloudUsername.hasMatch(username)) {
      throw const FormatException('账号以小写英文字母开头，限 3 到 32 位小写字母、数字、下划线或连字符。');
    }
    if (!_cloudKey.hasMatch(invitation)) {
      throw const FormatException('请填写管理员发放的 43 位邀请码。');
    }
    const uncertain = CloudException('未能核实注册结果。请先联系管理员核对账号，必要时重置口令，勿重复注册。');
    try {
      final response = await _exchange(
        origin,
        'POST',
        '/v1/account/register',
        null,
        {'username': username, 'invitation': invitation},
        active,
      );
      final key = response['key'];
      if (response['username'] != username ||
          key is! String ||
          !_cloudKey.hasMatch(key)) {
        throw uncertain;
      }
      return key;
    } on CloudException catch (e) {
      if (e.code == 409 && e.reason == 'username_unavailable') {
        throw const CloudException('账号名不可用，请更换账号名。邀请码仍可使用。', 409);
      }
      if (e.code == 403 && e.reason == 'invalid_invitation') {
        throw const CloudException('邀请码不可用，请向管理员申请新邀请。', 403);
      }
      if (e.code == 400 && e.reason == 'invalid_registration') {
        throw const CloudException('请核对账号和邀请码格式。', 400);
      }
      if (e.code == 404 || e.code == 405) {
        throw const CloudException('此服务器未开放邀请注册，请联系管理员。', 404);
      }
      throw uncertain;
    } catch (_) {
      throw uncertain;
    }
  }

  static Future<CloudClient> signIn(
    Uri origin,
    String username,
    String password,
  ) async {
    origin = cloudOrigin(origin.toString());
    final response = await _exchange(
      origin,
      'POST',
      '/v1/session',
      'Basic ${base64Encode(utf8.encode('$username:$password'))}',
    );
    final token = response['token'];
    if (token is! String || !_cloudKey.hasMatch(token)) {
      throw const FormatException('登录响应格式无效');
    }
    return CloudClient._(origin, username, token);
  }

  String get _bearer => 'Bearer $_token';

  Future<void> revoke() async {
    await _exchange(origin, 'DELETE', '/v1/session', _bearer, null, _active);
  }

  Future<_CloudVersion> request(String method, [Obj? body]) async {
    final decoded = await _exchange(
      origin,
      method,
      '/v1/workspace',
      _bearer,
      body,
      _active,
    );
    final revision = decoded['revision'];
    final stamp = decoded['stamp'];
    if (revision is! int ||
        revision < 0 ||
        stamp is! String ||
        !RegExp(r'^[0-9a-f]{64}$').hasMatch(stamp) ||
        (revision == 0) != (decoded['workspace'] == null)) {
      throw const FormatException('云端响应格式无效');
    }
    return (
      revision: revision,
      stamp: stamp,
      workspace:
          decoded['workspace'] == null
              ? null
              : _readCloudWorkspace(decoded['workspace']),
    );
  }

  static Future<Obj> _exchange(
    Uri origin,
    String method,
    String path,
    String? authorization, [
    Obj? body,
    Set<HttpClient>? active,
  ]) async {
    final pinnedCertificate = _cloudCertificateFor(origin);
    final context =
        pinnedCertificate.isNotEmpty
            ? SecurityContext(withTrustedRoots: false)
            : null;
    final client = HttpClient(context: context)
      ..connectionTimeout = const Duration(seconds: 8);
    active?.add(client);
    try {
      if (context != null) {
        final pem = utf8.decode(base64Decode(pinnedCertificate));
        final match = RegExp(
          r'^\s*-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\s]+)-----END CERTIFICATE-----\s*$',
        ).firstMatch(pem);
        if (match == null) throw const FormatException('联调证书必须是单个 PEM 证书');
        final fingerprint = sha256.convert(
          base64Decode(match[1]!.replaceAll(RegExp(r'\s'), '')),
        );
        client.findProxy = (_) => 'DIRECT';
        configurePrivateCloudRoute(client, origin);
        client.badCertificateCallback = (certificate, host, port) {
          final now = DateTime.now();
          return host.toLowerCase() == origin.host &&
              port == origin.port &&
              !now.isBefore(certificate.startValidity) &&
              !now.isAfter(certificate.endValidity) &&
              sha256.convert(certificate.der) == fingerprint;
        };
      }
      final request = await client
          .openUrl(method, origin.resolve(path))
          .timeout(const Duration(seconds: 10));
      request.followRedirects = false;
      if (authorization != null) {
        request.headers.set(HttpHeaders.authorizationHeader, authorization);
      }
      request.headers.contentType = ContentType.json;
      final bytes =
          body == null ? const <int>[] : utf8.encode(jsonEncode(body));
      if (bytes.length > 4194304)
        throw const CloudException('同步数据超过 4 MiB', 413);
      request.contentLength = bytes.length;
      if (bytes.isNotEmpty) request.add(bytes);
      final response = await request.close().timeout(
        const Duration(seconds: 12),
      );
      final code = response.statusCode;
      final received = BytesBuilder();
      await (() async {
        await for (final part in response) {
          if (received.length + part.length > 8388608) {
            throw const CloudException('云端数据过大');
          }
          received.add(part);
        }
      })().timeout(const Duration(seconds: 12));
      final bodyBytes = received.takeBytes();
      final expected =
          path == '/v1/account/register' && method == 'POST' ? 201 : 200;
      if (code != expected) throw parseCloudHttpError(code, bodyBytes);
      final decoded = jsonDecode(utf8.decode(bodyBytes));
      if (decoded is! Map) throw const FormatException('云端响应格式无效');
      return Obj.from(decoded);
    } finally {
      active?.remove(client);
      client.close(force: true);
    }
  }
}
