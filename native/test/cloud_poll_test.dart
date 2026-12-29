import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  const normal = Duration(seconds: 12);
  const fast = Duration(milliseconds: 700);
  const requested = bool.fromEnvironment('PACE_DEMO_FAST_SYNC');
  const pin = String.fromEnvironment('PACE_LOCAL_CLOUD_CERT');

  test('the fast option does not follow a change of host or port', () {
    for (final address in [
      'https://pace.invalid',
      'https://localhost:18775',
      'https://127.0.0.2:18775',
    ]) {
      expect(cloudForegroundPoll(cloudOrigin(address)), normal);
    }
    if (cloudDefaultOrigin.isEmpty) return;
    final origin = cloudOrigin(cloudDefaultOrigin);
    final otherPort = origin.port == 18775 ? 18776 : 18775;
    expect(cloudForegroundPoll(origin.replace(port: otherPort)), normal);
  });

  test('only an opted-in pinned loopback build shortens the poll', () {
    final configured = cloudDefaultOrigin.isNotEmpty;
    final origin = cloudOrigin(
      configured ? cloudDefaultOrigin : 'https://127.0.0.1:18775',
    );
    final enabled =
        requested && configured && pin.isNotEmpty && origin.host == '127.0.0.1';
    expect(cloudForegroundPoll(origin), enabled ? fast : normal);
  });
}
