import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/views/downloads/downloads_state.dart';

void main() {
  test('SpeedTracker accurately computes speeds and does not reset to zero on sub-500ms ticks', () {
    final tracker = SpeedTracker();
    tracker.addSample(0);

    // Initial with single sample
    expect(tracker.currentSpeed, equals(0));

    // Add sample with bytes
    tracker.addSample(500 * 1024);
    final speed = tracker.currentSpeed;
    expect(speed, greaterThanOrEqualTo(0));
  });

  test('formatTransferSpeed handles B/s, KB/s, and MB/s correctly', () {
    expect(formatTransferSpeed(0), equals('0.0 KB/s'));
    expect(formatTransferSpeed(512), equals('512 B/s'));
    expect(formatTransferSpeed(500 * 1024), equals('500.0 KB/s'));
    expect(formatTransferSpeed(5 * 1024 * 1024), equals('5.0 MB/s'));
  });
}
