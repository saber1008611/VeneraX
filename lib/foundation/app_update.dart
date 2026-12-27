import 'package:venera/foundation/guide_document.dart';

/// Android builds ship arm64 only. Prefer a matching release APK regardless
/// of asset order. Older releases also used universal or unqualified names.
String? selectAndroidUpdateApk(Iterable<String> names) {
  String? universal;
  String? generic;
  for (final name in names) {
    final lower = name.toLowerCase();
    if (!lower.endsWith('.apk') ||
        lower.contains('debug') ||
        lower.contains('profile') ||
        lower.contains('unsigned')) {
      continue;
    }
    if (lower.contains('arm64') || lower.contains('aarch64')) return name;
    if (lower.contains('universal')) {
      universal ??= name;
    } else if (!lower.contains('x86') &&
        !lower.contains('armeabi') &&
        !lower.contains('armv7') &&
        !lower.contains('arm32')) {
      generic ??= name;
    }
  }
  return universal ?? generic;
}

/// Keeps release-note sections and their order using the existing Markdown parser.
List<GuideBlock> parseAppChangelog(String markdown) {
  final blocks = parseGuideMarkdown(markdown);
  const documentTitles = {"what's changed", '更新内容', '更新內容'};
  if (blocks.isNotEmpty &&
      isChangelogHeading(blocks.first) &&
      documentTitles.contains(blocks.first.text.toLowerCase())) {
    blocks.removeAt(0);
  }
  // The dialog provides its own release-page link, outside the authored notes.
  blocks.removeWhere(
    (block) =>
        block.type == GuideBlockType.paragraph &&
        RegExp(
          r'^(Full Changelog|完整更新日志|完整更新日誌)\s*[:：]\s*https://',
          caseSensitive: false,
        ).hasMatch(block.text),
  );
  return blocks;
}

bool isChangelogHeading(GuideBlock block) => switch (block.type) {
  GuideBlockType.heading1 ||
  GuideBlockType.heading2 ||
  GuideBlockType.heading3 => true,
  _ => false,
};
