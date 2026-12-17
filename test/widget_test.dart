import 'package:flutter_test/flutter_test.dart';
import 'package:juzhou/main.dart';

void main() {
  test('shell domains include primary and fallbacks', () {
    expect(kShellDomains.first, 'https://zhaoju5.ai');
    expect(kShellDomains.length, greaterThanOrEqualTo(2));
    for (final d in kShellDomains) {
      final u = Uri.parse(d);
      expect(u.scheme, 'https');
      expect(u.host, isNotEmpty);
    }
  });
}
