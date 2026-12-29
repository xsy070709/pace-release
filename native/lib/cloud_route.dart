import 'dart:async';
import 'dart:io';
import 'dart:convert';
import 'package:crypto/crypto.dart';

const _target = String.fromEnvironment('PACE_PRIVATE_CLOUD_IP');
const _defaultOrigin = String.fromEnvironment('PACE_CLOUD_ORIGIN');
const _privateCertificate = String.fromEnvironment('PACE_PRIVATE_CLOUD_CERT');
DateTime? _routeRetryAfter;

/// Optional TCP route for a pinned private deployment with unreliable DNS.
/// The HTTP URL, TLS SNI, authorization scope, and certificate checks do not
/// change. Only a failed pre-request TCP/TLS connection falls back to normal DNS.
void configurePrivateCloudRoute(HttpClient client, Uri origin) {
  if (_target.isEmpty ||
      _defaultOrigin.isEmpty ||
      _privateCertificate.isEmpty ||
      origin != Uri.parse(_defaultOrigin))
    return;
  final address = InternetAddress.tryParse(_target);
  if (address == null) throw const FormatException('云端固定地址无效');
  final pem = utf8.decode(base64Decode(_privateCertificate));
  final match = RegExp(
    r'^\s*-----BEGIN CERTIFICATE-----([A-Za-z0-9+/=\s]+)-----END CERTIFICATE-----\s*$',
  ).firstMatch(pem);
  if (match == null) throw const FormatException('私有证书格式无效');
  final fingerprint = sha256.convert(
    base64Decode(match[1]!.replaceAll(RegExp(r'\s'), '')),
  );
  final tlsContext = SecurityContext(withTrustedRoots: false);
  client.connectionFactory = (url, proxyHost, proxyPort) async {
    if (url.scheme != 'https' ||
        url.host != origin.host ||
        url.port != origin.port ||
        proxyHost != null) {
      throw const SocketException('云端固定地址仅允许预置 HTTPS 服务');
    }
    ConnectionTask<Socket>? pending;
    Socket? connected;
    bool cancelled = false;
    Future<Socket> connect(Object host, {Duration? timeout}) async {
      pending = await Socket.startConnect(host, url.port);
      if (cancelled) {
        pending!.cancel();
        throw const SocketException('连接已取消');
      }
      final task = pending!;
      connected =
          timeout == null
              ? await task.socket
              : await task.socket.timeout(
                timeout,
                onTimeout: () {
                  task.cancel();
                  throw const SocketException('固定地址连接超时');
                },
              );
      if (cancelled) {
        connected!.destroy();
        throw const SocketException('连接已取消');
      }
      return connected!;
    }

    Future<Socket> secureConnect(Object host, {Duration? timeout}) async {
      final raw = await connect(host, timeout: timeout);
      // A custom HttpClient connectionFactory is responsible for TLS itself.
      // Never give the HTTP client an unencrypted socket for an HTTPS URL.
      try {
        final handshake = SecureSocket.secure(
          raw,
          host: url.host,
          context: tlsContext,
          onBadCertificate: (cert) {
            final now = DateTime.now();
            return !now.isBefore(cert.startValidity) &&
                !now.isAfter(cert.endValidity) &&
                sha256.convert(cert.der) == fingerprint;
          },
        );
        final secure =
            timeout == null
                ? await handshake
                : await handshake.timeout(
                  timeout,
                  onTimeout: () {
                    raw.destroy();
                    throw const SocketException('固定地址TLS连接超时');
                  },
                );
        connected = secure;
        if (cancelled) {
          secure.destroy();
          throw const SocketException('连接已取消');
        }
        return secure;
      } catch (_) {
        raw.destroy();
        rethrow;
      }
    }

    Future<Socket> dial() async {
      if (_routeRetryAfter?.isAfter(DateTime.now()) == true) {
        return secureConnect(url.host);
      }
      try {
        final secure = await secureConnect(
          address,
          timeout: const Duration(seconds: 2),
        );
        _routeRetryAfter = null;
        return secure;
      } catch (error) {
        if (cancelled ||
            (error is! SocketException && error is! HandshakeException))
          rethrow;
        // A failed TCP/TLS connection has sent no application request.
        // The DNS fallback still uses the same host and exact certificate.
        _routeRetryAfter = DateTime.now().add(const Duration(minutes: 1));
        return secureConnect(url.host);
      }
    }

    return ConnectionTask.fromSocket(dial(), () {
      cancelled = true;
      pending?.cancel();
      connected?.destroy();
    });
  };
}
