import 'package:flutter_test/flutter_test.dart';
import 'package:pace/main.dart';

void main() {
  test('accepts only an HTTPS origin', () {
    expect(
      cloudOrigin('https://EXAMPLE.com:443/').toString(),
      'https://example.com',
    );
    expect(cloudOrigin('https://203.0.113.10').host, '203.0.113.10');
    for (final url in [
      'http://example.com',
      'https://u:p@example.com',
      'https://example.com/path',
      'https://example.com/?x=1',
      'https://example.com/#x',
    ]) {
      expect(() => cloudOrigin(url), throwsFormatException, reason: url);
    }
  });
}
