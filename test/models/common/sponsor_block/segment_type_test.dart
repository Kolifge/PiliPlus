import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('SegmentType.tryParse resolves known categories by name', () {
    expect(SegmentType.tryParse('sponsor'), SegmentType.sponsor);
    expect(SegmentType.tryParse('music_offtopic'), SegmentType.music_offtopic);
  });

  test('SegmentType.tryParse returns null for unknown categories', () {
    const unknown = [
      'aigc_voiceover',
      'aigc_script',
      'aigc_video',
      'aigc_overall',
      '',
    ];

    for (final category in unknown) {
      expect(SegmentType.tryParse(category), isNull, reason: category);
    }
  });
}
