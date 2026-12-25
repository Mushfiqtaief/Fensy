import 'package:flutter_test/flutter_test.dart';
import 'package:fensy/catalog/media_badge_formatter.dart';

void main() {
  group('MediaBadgeFormatter', () {
    test('strips noisy 1080P/WEB-BL/Hin+Chi scene tags from posterStamp while normalizing Watch details', () {
      final info = MediaBadgeFormatter.parse('1080P, WEB-BL Hin+Chi');
      expect(info.resolution, equals('HD'));
      expect(info.isHdr, isFalse);
      expect(info.posterStamp, isNull);
      expect(info.heroPill, equals('HD'));
      expect(info.sourceFormat, equals('BluRay'));
      expect(info.languages, equals(['Hindi', 'Chinese']));
      expect(info.audioSummary, equals('Hindi · Chinese'));
      expect(info.formatSummary, equals('HD · BluRay'));
    });

    test('surfaces 4K only on posterStamp and preserves 4K HDR on heroPill', () {
      final hdr4k = MediaBadgeFormatter.parse('2160p 4K HDR10 WEB-DL Dual Audio');
      expect(hdr4k.resolution, equals('4K'));
      expect(hdr4k.isHdr, isTrue);
      expect(hdr4k.posterStamp, equals('4K'));
      expect(hdr4k.heroPill, equals('4K HDR'));
      expect(hdr4k.sourceFormat, equals('WEB-DL'));
      expect(hdr4k.audioSummary, equals('Dual Audio'));

      final plain4kHdr = MediaBadgeFormatter.parse('4K HDR');
      expect(plain4kHdr.posterStamp, equals('4K'));
      expect(plain4kHdr.heroPill, equals('4K HDR'));

      final empty = MediaBadgeFormatter.parse(null);
      expect(empty.posterStamp, isNull);
      expect(empty.heroPill, isNull);
      expect(empty.audioSummary, isNull);
    });
  });
}
