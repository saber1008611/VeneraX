import 'dart:convert';

import 'package:path/path.dart' as p;
import 'package:venera/foundation/download_cbz.dart';
import 'package:venera/foundation/local.dart';
import 'package:venera/network/download_webdav.dart';
import 'package:venera/utils/io.dart';

import 'translation_config.dart';
import 'translation_pipeline.dart';
import 'translation_service.dart';
import 'translation_store.dart';

/// Build a second archive for WebDAV without touching the downloaded file.
/// The caller owns [work] and must keep it until verification finishes.
Future<(File, String)> translatedDownload({
  required LocalComic comic,
  required String chapter,
  required String scope,
  required File original,
  required Directory work,
  required bool Function() allowed,
}) async {
  final config = TranslationConfig.of(
    comic.id,
    comic.sourceKey,
    localOnly: true,
  );
  final eid = comic.hasChapters ? chapter : '0';
  if (scope !=
      ImageTranslationService.chapterScopePrefix(
        comic.sourceKey,
        comic.id,
        eid,
        config: config,
      )) {
    throw const UploadError('Translation incomplete');
  }
  final pages = await DownloadCbz.pages(original, direct: true);
  final paths = <String>[];
  for (var i = 0; i < pages.length; i++) {
    if (!allowed()) throw const UploadError('Upload stopped');
    final key = '${scope}p${i + 1}@';
    final regions = TranslationStore().get(key);
    // Missing results include cancellations and failed OCR. Only an explicit
    // empty result means a page was processed and has no text to replace.
    if (regions == null) throw const UploadError('Translation incomplete');
    final extension = regions.isEmpty ? p.extension(pages[i]) : '.png';
    final page = File(p.join(work.path, '$i$extension'));
    if (regions.isEmpty) {
      await page.writeAsBytes(await DownloadCbz.read(pages[i]));
    } else {
      final cached = await ImageTranslationService.instance.findTranslated(
        key,
        config.mode,
      );
      if (cached != null) {
        await cached.copy(page.path);
      } else {
        final bytes = await PageTranslationPipeline().renderPage(
          await DownloadCbz.read(pages[i]),
          regions,
          mode: config.mode,
        );
        await page.writeAsBytes(bytes);
      }
    }
    paths.add(page.path);
  }
  final title = comic.chapters?[eid] ?? comic.title;
  final order = (comic.chapters?.ids.toList().indexOf(eid) ?? 0) + 1;
  final xml =
      '<ComicInfo><Series>${const HtmlEscape().convert(comic.title)}</Series>'
      '<Title>${const HtmlEscape().convert(title)}</Title><Number>$order</Number>'
      '<PageCount>${pages.length}</PageCount></ComicInfo>';
  final output = File(p.join(work.path, 'translated.cbz'));
  final digest = await DownloadCbz.encodeVerified(paths, output.path, xml);
  return (output, digest);
}
