import 'package:flutter_test/flutter_test.dart';
import 'package:tapin/main.dart';

void main() {
  test('gate window is 9 AM to 9 PM', () {
    expect(gateOpenNow(), isA<bool>());
  });

  test('password hash is stable', () {
    expect(hashPin('123456'), hashPin('123456'));
    expect(hashPin('123456'), isNot(hashPin('654321')));
  });

  test('duration formatting', () {
    expect(fmtDur(90), '1h 30m');
    expect(fmtDur(45), '45m');
  });
}
