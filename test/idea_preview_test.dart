import 'package:bandu_reader/ui/idea_preview.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('list preview bounds UTF16 shaping input while leaving the full note intact', () {
    final text = '银狐' * 4000, preview = ideaPreview(text);
    expect(preview.length, 481);
    expect(preview, '${text.substring(0, 480)}…');
    expect(text.length, 8000);
    expect(ideaPreview('短点子'), '短点子');
    expect(() => ideaPreview(text, maxUnits: 0), throwsArgumentError);
  });
  test(
    'preview does not split an emoji, combining mark or a giant grapheme',
    () {
      expect(ideaPreview('甲👩‍💻乙', maxUnits: 3), '甲…');
      expect(ideaPreview('a\u0301b', maxUnits: 1), '…');
      expect(ideaPreview('a${'\u0301' * 700}尾', maxUnits: 480), '…');
    },
  );
}
