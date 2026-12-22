import 'dart:async';
import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:pdfium_dart/pdfium_dart.dart' as pdfium;
import 'package:pdfrx/pdfrx.dart';
// Reuse the same synchronized FPDF_FILEACCESS bridge as PdfDocument.openCustom.
// The public document API eagerly opens pages during metadata inspection.
// ignore: implementation_imports
import 'package:pdfrx_engine/src/native/pdfium_file_access.dart';

import 'package:venera/network/remote_storage/remote_read_scheduler.dart';

import 'archive_metadata.dart';
import 'comic_file_rules.dart';
import 'pdf_render.dart';
import 'remote_zip.dart';

typedef RemotePdfDocumentOpener =
    Future<RemotePdfDocument> Function({
      required ZipRangeRead read,
      required int size,
      required String sourceName,
      CancelToken? cancelToken,
    });

abstract interface class RemotePdfDocument {
  int get pageCount;
  bool get isEncrypted;
  Future<List<PdfOutlineNode>> loadOutline();
  Future<Uint8List> renderPage(int pageNumber);
  Future<void> dispose();
}

class RemotePdfIndex {
  const RemotePdfIndex({required this.pageCount, this.metadata});
  final int pageCount;

  /// Null without usable chapters: filename fallback must not mask scraping.
  final ComicMetaData? metadata;
}

abstract final class RemotePdfReader {
  @visibleForTesting
  static RemotePdfDocumentOpener? debugOpenDocument;

  static Future<RemotePdfIndex> inspect({
    required int size,
    required ZipRangeRead read,
    required String sourceName,
    String? fallbackTitle,
    CancelToken? cancelToken,
  }) => _withDocument(
    size: size,
    read: read,
    sourceName: sourceName,
    cancelToken: cancelToken,
    action: (document) async {
      final count = document.pageCount;
      final outline = await document.loadOutline();
      final title = fallbackTitle?.trim().isNotEmpty == true
          ? fallbackTitle!
          : comicFileStem(sourceName).isNotEmpty
          ? comicFileStem(sourceName)
          : 'PDF';
      final chapters = _outlineChapters(outline, count, title);
      return RemotePdfIndex(
        pageCount: count,
        metadata: chapters == null
            ? null
            : ComicMetaData(
                title: title,
                author: '',
                tags: const [],
                chapters: chapters,
              ),
      );
    },
  );

  static Future<Uint8List> renderPage({
    required int size,
    required ZipRangeRead read,
    required String sourceName,
    required int pageNumber,
    int? expectedPageCount,
    CancelToken? cancelToken,
  }) {
    if (pageNumber < 1) {
      throw const FormatException('PDF page number must be positive');
    }
    return _withDocument(
      size: size,
      read: read,
      sourceName: sourceName,
      cancelToken: cancelToken,
      action: (document) async {
        if (expectedPageCount != null &&
            document.pageCount != expectedPageCount) {
          throw const FormatException('PDF page count changed');
        }
        if (pageNumber > document.pageCount) {
          throw const FormatException(
            'PDF page number is outside the document',
          );
        }
        return document.renderPage(pageNumber);
      },
    );
  }

  /// Drops every cached native PDF document. The next read opens a fresh one.
  static Future<void> releaseSessions() => _PdfSessionPool.releaseAll();

  static Future<T> _withDocument<T>({
    required int size,
    required ZipRangeRead read,
    required String sourceName,
    required CancelToken? cancelToken,
    required Future<T> Function(RemotePdfDocument document) action,
  }) async {
    // FPDF_FILEACCESS uses unsigned long, which is 32 bits on Windows.
    final maxSize = sizeOf<UnsignedLong>() == 4 ? 0xffffffff : 0x1fffffffffffff;
    if (size <= 0 || size > maxSize) {
      throw const FormatException('Invalid PDF file size');
    }
    final operation = _PdfOperation(size, read, cancelToken);
    operation.throwIfCancelled();
    final opener = debugOpenDocument;
    if (opener != null) {
      return _withDebugDocument(
        opener: opener,
        operation: operation,
        size: size,
        sourceName: sourceName,
        cancelToken: cancelToken,
        action: action,
      );
    }
    await pdfrxFlutterInitialize();
    operation.throwIfCancelled();
    // Reuse native state across page turns. A slow background cover must
    // not close the document currently being read.
    final key = '$sourceName:$size';
    // Idle sessions are closed in the background, and a session that closes
    // while another page is queued must not surface as a failed page: the
    // reader would show a retry button for something one attempt fixes.
    Future<T> open() {
      final priority = RemoteReadContext.current.priority;
      final session = _PdfSessionPool.acquire(
        key,
        cover:
            priority == RemoteReadPriority.cover ||
            priority == RemoteReadPriority.backgroundCover,
      );
      return session.run(operation, (document) async {
        await document.open();
        operation.throwIfCancelled();
        if (document.isEncrypted) {
          throw const FormatException('Encrypted PDF files are not supported');
        }
        if (document.pageCount <= 0) {
          throw const FormatException('PDF contains no pages');
        }
        return await action(document);
      });
    }

    try {
      return await _retryClosedSession(open);
    } on PdfPasswordException {
      throw const FormatException('PDF document is unreadable or encrypted');
    }
  }

  static Future<T> _withDebugDocument<T>({
    required RemotePdfDocumentOpener opener,
    required _PdfOperation operation,
    required int size,
    required String sourceName,
    required CancelToken? cancelToken,
    required Future<T> Function(RemotePdfDocument document) action,
  }) async {
    RemotePdfDocument? document;
    T? result;
    Object? failure;
    StackTrace? failureStack;
    try {
      document = await opener(
        read: operation.readRange,
        size: size,
        sourceName: sourceName,
        cancelToken: cancelToken,
      );
      operation.throwIfCancelled();
      if (document.isEncrypted) {
        throw const FormatException('Encrypted PDF files are not supported');
      }
      if (document.pageCount <= 0) {
        throw const FormatException('PDF contains no pages');
      }
      result = await action(document);
      operation.throwIfCancelled();
    } catch (error, stack) {
      failure = error;
      failureStack = stack;
    } finally {
      // Await every native call before releasing its document and callbacks.
      if (document != null) {
        try {
          await document.dispose();
        } catch (error, stack) {
          if (failure == null) {
            failure = error;
            failureStack = stack;
          }
        }
      }
    }
    if (failure is PdfPasswordException) {
      throw const FormatException('PDF document is unreadable or encrypted');
    }
    if (failure != null) Error.throwWithStackTrace(failure, failureStack!);
    operation.throwIfCancelled();
    return result as T;
  }
}

/// At most one reader and one independent thumbnail session. Promote a
/// preview when the user opens it so its cross-reference data stays hot.
class _PdfSessionPool {
  static final _sessions = <String, _PdfSession>{};

  static _PdfSession acquire(String key, {required bool cover}) {
    final existing = _sessions[key];
    if (existing != null && !existing.isClosed && (cover || !existing.cover)) {
      return existing;
    }
    for (final entry in _sessions.entries.toList()) {
      if (entry.value.isClosed ||
          (entry.key != key && entry.value.cover == cover)) {
        _sessions.remove(entry.key);
        unawaited(entry.value.close());
      }
    }
    final session = _sessions.putIfAbsent(key, () => _PdfSession());
    session.cover = cover;
    return session;
  }

  static Future<void> releaseAll() async {
    final sessions = _sessions.values.toList();
    _sessions.clear();
    for (final session in sessions) {
      await session.close();
    }
  }
}

class _PdfSession {
  bool cover = false;
  Future<void> _tail = Future.value();
  _NativePdfDocument? _document;
  Timer? _idleTimer;
  bool _closed = false;

  bool get isClosed => _closed;

  Future<T> run<T>(
    _PdfOperation operation,
    Future<T> Function(_NativePdfDocument) action,
  ) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      if (_closed) {
        completer.completeError(StateError('PDF session is closed'));
        return;
      }
      try {
        operation.throwIfCancelled();
        _idleTimer?.cancel();
        final doc = _document ??= _NativePdfDocument();
        doc.begin(operation);
        final value = await action(doc);
        operation.throwIfCancelled();
        _touch();
        if (!completer.isCompleted) completer.complete(value);
      } catch (error, stack) {
        await _dropDocument();
        if (!completer.isCompleted) completer.completeError(error, stack);
      }
    });
    return completer.future;
  }

  void _touch() {
    _idleTimer?.cancel();
    _idleTimer = Timer(const Duration(minutes: 2), () {
      unawaited(close());
    });
  }

  Future<void> _dropDocument() async {
    final document = _document;
    _document = null;
    try {
      await document?.dispose();
    } catch (_) {
      // The native document is already gone; nothing left to release.
    }
  }

  Future<void> close() async {
    if (_closed) return;
    _closed = true;
    _idleTimer?.cancel();
    _idleTimer = null;
    await _tail;
    await _dropDocument();
  }
}

class _PdfOperation {
  _PdfOperation(this.size, this.read, this.cancelToken)
    : callerZone = Zone.current;

  final int size;
  final ZipRangeRead read;
  final CancelToken? cancelToken;
  final Zone callerZone;

  void throwIfCancelled() => _throwIfCancelled(cancelToken);

  Future<Uint8List> readRange(int offset, int length) async {
    throwIfCancelled();
    if (offset < 0 || length <= 0 || offset > size || length > size - offset) {
      throw const FormatException('PDF byte range is outside the document');
    }
    final bytes = await callerZone.run(() => read(offset, length));
    throwIfCancelled();
    if (bytes.length != length) {
      throw const FormatException(
        'PDF range response has an unexpected length',
      );
    }
    return bytes;
  }
}

void _throwIfCancelled(CancelToken? token) {
  final error = token?.cancelError;
  if (error != null) Error.throwWithStackTrace(error, error.stackTrace);
}

/// Idle sessions close themselves, so an action queued behind a closing
/// session is retried once on a fresh one instead of failing the page.
Future<T> _retryClosedSession<T>(Future<T> Function() open) async {
  for (var attempt = 0; ; attempt++) {
    try {
      return await open();
    } on StateError catch (error) {
      final closed = error.message.toLowerCase().contains('closed');
      if (!closed || attempt > 0) rethrow;
    }
  }
}

// Incremental PDFs can have one small cross-reference table per page.
// Reading 256 KiB per link exhausted the page budget just opening a volume.
const _pdfWindow = 16 * 1024;
const _pdfReadAheadBlocks = 1024 * 1024 ~/ _pdfWindow;
const _pdfCacheBytes = 48 * 1024 * 1024;
const _pdfStreamingBudget = 32 * 1024 * 1024;

/// PDFium's GetBlock is synchronous. Returning "missing" and replaying
/// FPDF_LoadPage later can abort the process inside a stream decoder. Only
/// the PDF worker waits. The caller serves its ranges asynchronously, without
/// scheduling further PDF worker tasks while the callback is outstanding.
class _NativePdfDocument implements RemotePdfDocument {
  final _blocks = <int, Uint8List>{};
  late _PdfOperation _operation;
  PdfiumFileAccess? _access;
  int _fetched = 0;
  (Object, StackTrace)? _failure;

  @override
  int pageCount = 0;
  @override
  bool isEncrypted = false;

  void begin(_PdfOperation operation) {
    _operation = operation;
    _fetched = 0;
  }

  Future<int> _read(Uint8List output, int offset, int length) async {
    try {
      if (_failure != null) return 0;
      final size = _operation.size;
      if (offset < 0 ||
          length < 0 ||
          offset > size - length ||
          length > _pdfStreamingBudget) {
        throw const FormatException('Invalid PDF block request');
      }
      var copied = 0;
      while (copied < length) {
        final at = offset + copied;
        final index = at ~/ _pdfWindow;
        var block = _blocks.remove(index);
        if (block == null) {
          final start = index * _pdfWindow;
          final count = pageCount == 0 || length <= 4096
              ? 1
              : _pdfReadAheadBlocks;
          var next = index + 1;
          while (next < index + count && !_blocks.containsKey(next)) {
            next++;
          }
          final end = math.min(size, next * _pdfWindow);
          final bytesToRead = end - start;
          if (_fetched + bytesToRead > _pdfStreamingBudget) {
            throw const FormatException(
              'PDF page exceeds the streaming budget',
            );
          }
          final bytes = await _operation.readRange(start, bytesToRead);
          _fetched += bytes.length;
          for (var pos = 0; pos < bytes.length; pos += _pdfWindow) {
            _blocks[index + pos ~/ _pdfWindow] = Uint8List.fromList(
              Uint8List.sublistView(
                bytes,
                pos,
                math.min(pos + _pdfWindow, bytes.length),
              ),
            );
          }
          block = _blocks.remove(index)!;
        }
        _blocks[index] = block;
        while (_blocks.length * _pdfWindow > _pdfCacheBytes) {
          _blocks.remove(_blocks.keys.first);
        }
        final start = at % _pdfWindow;
        final count = math.min(length - copied, block.length - start);
        output.setRange(copied, copied + count, block, start);
        copied += count;
      }
      return 1;
    } catch (error, stack) {
      _failure ??= (error, stack);
      return 0;
    }
  }

  Future<T> _call<P, T>(T Function(P) action, P params) async {
    _operation.throwIfCancelled();
    try {
      return await PdfrxEntryFunctions.instance.compute(action, params);
    } finally {
      final failure = _failure;
      if (failure != null) Error.throwWithStackTrace(failure.$1, failure.$2);
      _operation.throwIfCancelled();
    }
  }

  int get id => _access!.fileAccess;

  Future<void> open() async {
    if (_access != null) return;
    _access = await PdfiumFileAccess.create(_operation.size, _read);
    final info = await _call(_openNativePdf, id);
    pageCount = info.$1;
    isEncrypted = info.$2;
  }

  @override
  Future<void> dispose() async {
    final access = _access;
    if (access == null) return;
    await PdfrxEntryFunctions.instance.compute(
      _disposeNativePdf,
      access.fileAccess,
    );
    access.dispose();
    _access = null;
    _blocks.clear();
  }

  @override
  Future<List<PdfOutlineNode>> loadOutline() => _call(_outlineNativePdf, id);

  @override
  Future<Uint8List> renderPage(int pageNumber) async {
    final dimensions = await _call(_loadNativePdfPage, (id, pageNumber));
    final size = calculatePdfRenderSize(dimensions.$1, dimensions.$2);
    final pixels = malloc<Uint8>(size.width * size.height * 4);
    try {
      await _call(_renderNativePdfPage, (
        id: id,
        buffer: pixels.address,
        width: size.width,
        height: size.height,
      ));
      return await encodePdfPageJpeg(
        pixels: pixels.asTypedList(size.width * size.height * 4),
        width: size.width,
        height: size.height,
      );
    } finally {
      malloc.free(pixels);
    }
  }
}

// These objects live only on pdfrx's existing serialized PDFium worker.
final _nativePdfs = <int, _NativePdfState>{};
final _remotePdfium = pdfium.getPdfium(modulePath: Pdfrx.pdfiumModulePath);

void _disposeNativePdf(int id) => _nativePdfs.remove(id)?.dispose();

(int, bool) _openNativePdf(int id) {
  final api = _remotePdfium;
  final document = api.FPDF_LoadCustomDocument(
    Pointer<pdfium.FPDF_FILEACCESS>.fromAddress(id),
    nullptr,
  );
  if (document == nullptr) {
    throw const FormatException('PDF document is unreadable or encrypted');
  }
  _nativePdfs[id] = _NativePdfState(document);
  return (
    api.FPDF_GetPageCount(document),
    api.FPDF_GetSecurityHandlerRevision(document) >= 0,
  );
}

List<PdfOutlineNode> _outlineNativePdf(int id) {
  final state = _nativePdfs[id]!;
  final api = state.api;
  final seen = <int>{};
  final outline = using((arena) {
    List<PdfOutlineNode> siblings(pdfium.FPDF_BOOKMARK bookmark) {
      final nodes = <PdfOutlineNode>[];
      while (bookmark != nullptr && seen.add(bookmark.address)) {
        final length = api.FPDFBookmark_GetTitle(bookmark, nullptr, 0);
        final buffer = arena<Uint16>(math.max(1, length ~/ 2));
        api.FPDFBookmark_GetTitle(bookmark, buffer.cast(), length);
        final dest = api.FPDFBookmark_GetDest(state.document, bookmark);
        final page = dest == nullptr
            ? -1
            : api.FPDFDest_GetDestPageIndex(state.document, dest);
        nodes.add(
          PdfOutlineNode(
            title: length <= 2 ? '' : buffer.cast<Utf16>().toDartString(),
            dest: page < 0
                ? null
                : PdfDest(page + 1, PdfDestCommand.unknown, null),
            children: siblings(
              api.FPDFBookmark_GetFirstChild(state.document, bookmark),
            ),
          ),
        );
        bookmark = api.FPDFBookmark_GetNextSibling(state.document, bookmark);
      }
      return nodes;
    }

    return siblings(api.FPDFBookmark_GetFirstChild(state.document, nullptr));
  });
  return outline;
}

(double, double) _loadNativePdfPage((int, int) params) {
  final (id, number) = params;
  final state = _nativePdfs[id]!;
  final api = state.api;
  state.formInfo ??= calloc<pdfium.FPDF_FORMFILLINFO>()..ref.version = 1;
  if (state.form == nullptr) {
    state.form = api.FPDFDOC_InitFormFillEnvironment(
      state.document,
      state.formInfo!,
    );
  }
  if (state.page != nullptr && state.loadedPage != number) {
    // The session keeps the document alive across page turns, so the cached
    // page handle must be released before a different page is loaded.
    api.FPDF_ClosePage(state.page);
    state.page = nullptr;
  }
  if (state.page == nullptr) {
    state.page = api.FPDF_LoadPage(state.document, number - 1);
    state.loadedPage = number;
  }
  if (state.page == nullptr) throw PdfPageRenderException(number);
  return (
    api.FPDF_GetPageWidthF(state.page),
    api.FPDF_GetPageHeightF(state.page),
  );
}

void _renderNativePdfPage(
  ({int id, int buffer, int width, int height}) params,
) {
  final state = _nativePdfs[params.id]!;
  final api = state.api;
  final bitmap = api.FPDFBitmap_CreateEx(
    params.width,
    params.height,
    pdfium.FPDFBitmap_BGRA,
    Pointer<Void>.fromAddress(params.buffer),
    params.width * 4,
  );
  if (bitmap == nullptr) {
    throw const PdfException('PDF bitmap could not be created');
  }
  try {
    api.FPDFBitmap_FillRect(
      bitmap,
      0,
      0,
      params.width,
      params.height,
      0xffffffff,
    );
    api.FPDF_RenderPageBitmap(
      bitmap,
      state.page,
      0,
      0,
      params.width,
      params.height,
      0,
      pdfium.FPDF_ANNOT,
    );
    if (state.form != nullptr) {
      api.FPDF_FFLDraw(
        state.form,
        bitmap,
        state.page,
        0,
        0,
        params.width,
        params.height,
        0,
        0,
      );
    }
  } finally {
    api.FPDFBitmap_Destroy(bitmap);
  }
}

class _NativePdfState {
  _NativePdfState(this.document);
  final api = _remotePdfium;
  final pdfium.FPDF_DOCUMENT document;
  pdfium.FPDF_PAGE page = nullptr;
  int? loadedPage;
  pdfium.FPDF_FORMHANDLE form = nullptr;
  Pointer<pdfium.FPDF_FORMFILLINFO>? formInfo;

  void dispose() {
    if (page != nullptr) api.FPDF_ClosePage(page);
    if (form != nullptr) api.FPDFDOC_ExitFormFillEnvironment(form);
    api.FPDF_CloseDocument(document);
    if (formInfo != null) calloc.free(formInfo!);
  }
}

List<ComicChapter>? _outlineChapters(
  List<PdfOutlineNode> outline,
  int count,
  String fallbackTitle,
) {
  final markers = <int, String>{};
  void visit(List<PdfOutlineNode> nodes, String parent) {
    for (final node in nodes) {
      final title = node.title.trim();
      final label = parent.isEmpty
          ? title
          : title.isEmpty
          ? parent
          : '$parent/$title';
      final page = node.dest?.pageNumber;
      if (title.isNotEmpty && page != null && page >= 1 && page <= count) {
        markers.putIfAbsent(page, () => label);
      }
      visit(node.children, label);
    }
  }

  visit(outline, '');
  if (markers.length < 2) return null;
  final starts = markers.keys.toList()..sort();
  final chapters = <ComicChapter>[
    if (starts.first > 1)
      ComicChapter(title: fallbackTitle, start: 1, end: starts.first - 1),
    for (var i = 0; i < starts.length; i++)
      ComicChapter(
        title: markers[starts[i]]!,
        start: starts[i],
        end: i + 1 < starts.length ? starts[i + 1] - 1 : count,
      ),
  ];
  return chapters;
}
