import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;
import 'package:pdfium_dart/pdfium_dart.dart' as pdfium;
import 'package:pdfrx/pdfrx.dart';
import 'package:venera/foundation/log.dart';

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
    prewarmMirror: false,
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
    bool prewarmMirror = true,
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
    // A single cached session keeps the pdfium document and its downloaded
    // blocks alive between page turns, so turning a page only fetches the bytes
    // the new page needs instead of re-parsing the whole document.
    final key = '$sourceName:$size';
    if (!_localOnly.contains(key) && await _prefersLocalFile(operation)) {
      _localOnly.add(key);
    }
    if (_localOnly.contains(key)) {
      return _withLocalDocument(
        operation: operation,
        sourceName: sourceName,
        cancelToken: cancelToken,
        action: action,
      );
    }
    // Idle sessions are closed in the background, and a session that closes
    // while another page is queued must not surface as a failed page: the
    // reader would show a retry button for something one attempt fixes.
    _PdfSession? session;
    Future<T> open() {
      session = _PdfSessionPool.acquire(
        key,
        () => PdfrxEntryFunctions.instance.compute(_createNativePdf, size),
      );
      return session!.run((id) async {
        operation.throwIfCancelled();
        final document = _NativePdfDocument.attach(
          id,
          size,
          operation.readRange,
          cancelToken,
        );
        await document.open();
        operation.throwIfCancelled();
        if (document.isEncrypted) {
          throw const FormatException('Encrypted PDF files are not supported');
        }
        if (document.pageCount <= 0) {
          throw const FormatException('PDF contains no pages');
        }
        // The progressive reader gives up on some big scans halfway through the
        // document. Mirroring in the background while the first pages are read
        // means that fallback is a switch, not a download the reader waits for.
        if (prewarmMirror && size > _pdfLocalPreferSize) {
          unawaited(
            _PdfLocalFiles.prewarm(
              sourceName: sourceName,
              size: size,
              read: operation.readRange,
            ),
          );
        }
        return await action(document);
      });
    }

    try {
      return await _retryClosedSession(open);
    } on _PdfLocalFileRequired {
      _localOnly.add(key);
      Log.info("PDF", "改用本地镜像解析：$sourceName（$size 字节）");
      await session?.close();
      return _withLocalDocument(
        operation: operation,
        sourceName: sourceName,
        cancelToken: cancelToken,
        action: action,
      );
    } on PdfPasswordException {
      throw const FormatException('PDF document is unreadable or encrypted');
    }
  }

  /// Documents already known to need a local mirror; skipping the streaming
  /// attempt keeps page turns from repeating a failed parse.
  static final _localOnly = <String>{};

  /// Large PDFs that are not linearized cannot be read progressively without
  /// PDFium eventually asking for the whole file anyway: incremental updates
  /// chain their cross-reference sections through `/Prev`, and single-page
  /// scans run into pages whose objects sit behind data the parser still has to
  /// request. Mirroring those up front turns a mid-document stall into a wait
  /// before the first page, and every later page turn stays local.
  static Future<bool> _prefersLocalFile(_PdfOperation operation) async {
    final size = operation.size;
    if (size <= _pdfLocalPreferSize) return false;
    final headLength = math.min(size, 1024);
    final head = await operation.readRange(0, headLength);
    return !_containsAscii(head, '/Linearized');
  }

  static bool _containsAscii(Uint8List bytes, String needle) {
    final pattern = needle.codeUnits;
    outer:
    for (var i = 0; i + pattern.length <= bytes.length; i++) {
      for (var j = 0; j < pattern.length; j++) {
        if (bytes[i + j] != pattern[j]) continue outer;
      }
      return true;
    }
    return false;
  }

  /// Mirrors the whole file into the temporary directory once, then lets
  /// PDFium parse it from disk: incremental or damaged indexes that defeat the
  /// progressive reader open instantly afterwards, and page turns stay local.
  static Future<T> _withLocalDocument<T>({
    required _PdfOperation operation,
    required String sourceName,
    required CancelToken? cancelToken,
    required Future<T> Function(RemotePdfDocument document) action,
  }) async {
    final size = operation.size;
    final mirrorKey = 'local:$sourceName:$size';
    if (_unreadable.contains(mirrorKey)) {
      // Mirroring this file again would only download the same bytes that
      // already failed to parse.
      throw const FormatException('PDF data is incomplete or corrupted');
    }
    // Every page of a volume shares one mirror download, so it must not be
    // cancelled along with a single caller: a cancelled preload would fail the
    // page currently on screen and make the user press retry for nothing.
    final file = await _unlessCancelled(
      _PdfLocalFiles.ensure(
        sourceName: sourceName,
        size: size,
        read: operation.readRange,
      ),
      cancelToken,
    );
    Future<T> open() {
      final session = _PdfSessionPool.acquire(
        mirrorKey,
        () => PdfrxEntryFunctions.instance.compute(_createLocalPdf, (
          file.path,
          size,
        )),
      );
      return session.run((id) async {
        operation.throwIfCancelled();
        final document = _NativePdfDocument.attach(
          id,
          size,
          operation.readRange,
          cancelToken,
          isLocal: true,
        );
        await document.open();
        operation.throwIfCancelled();
        if (document.isEncrypted) {
          throw const FormatException('Encrypted PDF files are not supported');
        }
        if (document.pageCount <= 0) {
          throw const FormatException('PDF contains no pages');
        }
        return action(document);
      });
    }

    try {
      return await _retryClosedSession(open);
    } on PdfPasswordException {
      throw const FormatException('PDF document is unreadable or encrypted');
    } catch (error) {
      // A cancelled read says nothing about the file, so keep the mirror.
      if (cancelToken?.cancelError != null) rethrow;
      // A mirror that cannot be parsed must not be reused on the next attempt.
      Log.error("PDF", "PDF 解析失败：$sourceName（$size 字节）");
      _unreadable.add(mirrorKey);
      await _PdfLocalFiles.discard(file);
      rethrow;
    }
  }

  /// Mirrors that already failed to parse; see [_withLocalDocument].
  static final _unreadable = <String>{};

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

/// Keeps at most one native PDF document alive, mirroring how a reader keeps a
/// document open while the user turns pages.
class _PdfSessionPool {
  static final _sessions = <String, _PdfSession>{};

  static _PdfSession acquire(String key, Future<int> Function() open) {
    for (final entry in _sessions.entries.toList()) {
      if (entry.key == key) continue;
      _sessions.remove(entry.key);
      unawaited(entry.value.close());
    }
    // A session that closed itself while idle stays in the map, and handing it
    // back would fail the next page turn with "PDF session is closed" — the
    // user sees a retry button for something a new session fixes immediately.
    final existing = _sessions[key];
    if (existing != null && existing.isClosed) {
      _sessions.remove(key);
      unawaited(existing.close());
    }
    return _sessions.putIfAbsent(key, () => _PdfSession(key, open));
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
  _PdfSession(this.key, this._open);

  final String key;
  final Future<int> Function() _open;
  Future<void> _tail = Future.value();
  int? _documentId;
  Timer? _idleTimer;
  bool _closed = false;

  bool get isClosed => _closed;

  Future<T> run<T>(Future<T> Function(int id) action) {
    final completer = Completer<T>();
    _tail = _tail.then((_) async {
      if (_closed) {
        completer.completeError(StateError('PDF session is closed'));
        return;
      }
      try {
        var id = _documentId;
        if (id == null) {
          final opened = await _open();
          id = opened;
          _documentId = opened;
        }
        final value = await action(id);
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
    final id = _documentId;
    _documentId = null;
    if (id == null) return;
    try {
      await PdfrxEntryFunctions.instance.compute(_disposeNativePdf, id);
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

/// Waits for [future] but fails as soon as [token] is cancelled. The work
/// behind [future] keeps running: a page that is no longer wanted must not
/// throw away a download the visible page is still waiting for.
Future<T> _unlessCancelled<T>(Future<T> future, CancelToken? token) {
  if (token == null) return future;
  final completer = Completer<T>();
  token.whenCancel.then((_) {
    if (completer.isCompleted) return;
    final error = token.cancelError;
    if (error != null) {
      completer.completeError(error, error.stackTrace);
    } else {
      completer.completeError(StateError('PDF request was cancelled'));
    }
  }, onError: (Object _) {});
  future.then((value) {
    if (!completer.isCompleted) completer.complete(value);
  }, onError: (Object error, StackTrace stack) {
    if (!completer.isCompleted) completer.completeError(error, stack);
  });
  return completer.future;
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

/// Downloads a PDF into the temporary directory so PDFium can parse it from
/// disk. Files are keyed by name and size, and the oldest mirrors are removed
/// once the cache grows past [_pdfLocalCacheBytes].
class _PdfLocalFiles {
  static Directory? _directory;
  static Future<void> _tail = Future.value();
  static final _mirroring = <String, Future<File>>{};

  static Directory get directory => _directory ??= Directory(
    '${Directory.systemTemp.path}${Platform.pathSeparator}venera_pdf',
  );

  /// Starts mirroring in the background, so a document that the progressive
  /// reader later gives up on only has to switch to the local file instead of
  /// downloading it while the reader waits.
  static Future<void> prewarm({
    required String sourceName,
    required int size,
    required ZipRangeRead read,
  }) async {
    try {
      await ensure(sourceName: sourceName, size: size, read: read);
    } catch (error) {
      Log.error("PDF", '后台镜像失败：$sourceName（$size 字节）：$error');
    }
  }

  static Future<File> ensure({
    required String sourceName,
    required int size,
    required ZipRangeRead read,
  }) {
    final key = _key(sourceName, size);
    final running = _mirroring[key];
    if (running != null) return running;
    final completer = Completer<File>();
    _mirroring[key] = completer.future;
    final previous = _tail;
    _tail = previous.then((_) async {
      try {
        final file = await _ensure(sourceName, size, read);
        if (!completer.isCompleted) completer.complete(file);
      } catch (error, stack) {
        if (!completer.isCompleted) completer.completeError(error, stack);
      } finally {
        _mirroring.remove(key);
      }
    });
    return completer.future;
  }

  static Future<File> _ensure(
    String sourceName,
    int size,
    ZipRangeRead read,
  ) async {
    final key = _key(sourceName, size);
    final directory = _PdfLocalFiles.directory;
    final file = File('${directory.path}${Platform.pathSeparator}$key.pdf');
    if (await file.exists() && await file.length() == size) {
      await file.setLastModified(DateTime.now());
      return file;
    }
    await directory.create(recursive: true);
    final partial = File('${file.path}.part');
    final handle = await partial.open(mode: FileMode.write);
    try {
      var offset = 0;
      while (offset < size) {
        final length = math.min(_pdfLocalChunk, size - offset);
        final bytes = await _readChunk(read, offset, length);
        await handle.writeFrom(bytes);
        offset += length;
      }
    } catch (error) {
      await handle.close();
      await discard(partial);
      rethrow;
    }
    await handle.close();
    await partial.rename(file.path);
    await _trim(file);
    return file;
  }

  /// A single clipped response would leave a mirror that PDFium cannot parse,
  /// so a short read is retried once before the download is given up.
  static Future<Uint8List> _readChunk(
    ZipRangeRead read,
    int offset,
    int length,
  ) async {
    for (var attempt = 0; attempt < 2; attempt++) {
      final bytes = await read(offset, length);
      if (bytes.length == length) return bytes;
      Log.error(
        "PDF",
        '镜像分块长度不符（offset=$offset 期望 $length 实际 ${bytes.length}），'
        '${attempt == 0 ? '重试一次' : '放弃'}',
      );
    }
    throw const FormatException('PDF download returned an unexpected length');
  }

  /// Removes a mirror that could not be parsed, so a later attempt downloads a
  /// fresh copy instead of trusting a file PDFium already rejected.
  static Future<void> discard(File file) async {
    try {
      if (await file.exists()) await file.delete();
    } catch (_) {
      // A mirror still held open elsewhere is cleaned up by the next trim.
    }
  }

  /// FNV-1a over the source name keeps the file name stable across runs.
  static String _key(String sourceName, int size) {
    var hash = 0xcbf29ce484222325;
    for (final unit in '$sourceName:$size'.codeUnits) {
      hash ^= unit;
      hash = (hash * 0x100000001b3) & 0xffffffffffffffff;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }

  static Future<void> _trim(File keep) async {
    final directory = _PdfLocalFiles.directory;
    if (!await directory.exists()) return;
    final files = <FileSystemEntity>[];
    await for (final entry in directory.list()) {
      if (entry is File && entry.path.endsWith('.pdf')) files.add(entry);
    }
    final stats = <(File, DateTime, int)>[];
    var total = 0;
    for (final entry in files) {
      final file = entry as File;
      final stat = await file.stat();
      total += stat.size;
      stats.add((file, stat.modified, stat.size));
    }
    if (total <= _pdfLocalCacheBytes) return;
    stats.sort((a, b) => a.$2.compareTo(b.$2));
    for (final (file, _, size) in stats) {
      if (total <= _pdfLocalCacheBytes) break;
      if (file.path == keep.path) continue;
      try {
        await file.delete();
        total -= size;
      } catch (_) {
        // A mirror that is still open elsewhere stays until the next trim.
      }
    }
  }
}

/// Small blocks keep the first page reachable from a handful of range reads,
/// and the read-ahead window turns those into one or two round trips.
const _pdfWindow = 64 * 1024;
const _pdfReadAheadBlocks = 16;
const _pdfMaxRead = 2 * 1024 * 1024;
const _pdfMaxConcurrentReads = 4;
const _pdfCacheBytes = 48 * 1024 * 1024;

/// PDFs whose cross-reference table cannot be read progressively (incremental
/// updates that chain through `/Prev`, damaged indexes) make PDFium ask for the
/// whole file. Streaming those costs far more than a plain download, so once a
/// document needs more than this many bytes it is mirrored to a temporary file
/// and parsed locally instead.
const _pdfStreamingBudget = 32 * 1024 * 1024;
const _pdfLocalPreferSize = 64 * 1024 * 1024;
const _pdfLocalChunk = 8 * 1024 * 1024;
const _pdfLocalCacheBytes = 2 * 1024 * 1024 * 1024;
typedef _PdfRange = (int offset, int length);
typedef _PdfStep<T> = ({T? value, List<_PdfRange> missing});

/// Thrown when streaming would fetch more than [_pdfStreamingBudget] bytes.
class _PdfLocalFileRequired implements Exception {
  const _PdfLocalFileRequired();
}

class _NativePdfDocument implements RemotePdfDocument {  _NativePdfDocument.attach(
    this.id,
    this.size,
    this.read,
    this.cancelToken, {
    this.isLocal = false,
  });

  final int id;
  final int size;
  final ZipRangeRead read;
  final CancelToken? cancelToken;
  final bool isLocal;
  int _pageCount = 0;
  bool _isEncrypted = false;
  int _fetched = 0;

  @override
  int get pageCount => _pageCount;

  @override
  bool get isEncrypted => _isEncrypted;

  /// Attaches to the document owned by [_PdfSession] and re-reads its header
  /// (served from the session's block cache on every call after the first).
  Future<void> open() async {
    await pdfrxFlutterInitialize();
    _throwIfCancelled(cancelToken);
    final info = await _untilReady(_openNativePdf, id);
    _pageCount = info.$1;
    _isEncrypted = info.$2;
  }

  /// The session owns the native handle; releasing it here would defeat reuse.
  @override
  Future<void> dispose() async {}

  Future<T> _untilReady<P, T>(_PdfStep<T> Function(P) action, P params) async {
    while (true) {
      _throwIfCancelled(cancelToken);
      final step = await PdfrxEntryFunctions.instance.compute(action, params);
      _throwIfCancelled(cancelToken);
      if (step.value != null) return step.value as T;
      if (step.missing.isEmpty) {
        // PDFium needs more data but asked for nothing: the progressive reader
        // cannot follow this document (incremental updates, object streams that
        // are only reachable through the last cross-reference section). The same
        // bytes parse fine from a complete local file, so mirror it once instead
        // of failing the page.
        if (!isLocal) throw const _PdfLocalFileRequired();
        throw const FormatException('PDF data is incomplete or corrupted');
      }
      if (!isLocal) {
        var needed = 0;
        for (final range in step.missing) {
          needed += range.$2;
        }
        // A progressive parse of a regular PDF never reads megabytes just to
        // reach the first page; budget the streaming path so documents that
        // need their whole index read fall back to a local mirror instead.
        if (size > _pdfStreamingBudget &&
            _fetched + needed > _pdfStreamingBudget) {
          throw const _PdfLocalFileRequired();
        }
      }
      for (
        var start = 0;
        start < step.missing.length;
        start += _pdfMaxConcurrentReads
      ) {
        // Wait for every read and native call before a failure can dispose us.
        await Future.wait([
          for (
            var i = start;
            i < math.min(start + _pdfMaxConcurrentReads, step.missing.length);
            i++
          )
            _readMissingRange(step.missing[i]),
        ]);
      }
    }
  }

  Future<void> _readMissingRange(_PdfRange range) async {
    _throwIfCancelled(cancelToken);
    final (offset, length) = range;
    final bytes = await read(offset, length);
    _fetched += bytes.length;
    _throwIfCancelled(cancelToken);
    await PdfrxEntryFunctions.instance.compute(_storeNativePdfRange, (
      id,
      offset,
      bytes,
    ));
  }

  @override
  Future<List<PdfOutlineNode>> loadOutline() =>
      _untilReady(_outlineNativePdf, id);

  @override
  Future<Uint8List> renderPage(int pageNumber) async {
    final dimensions = await _untilReady(_loadNativePdfPage, (id, pageNumber));
    final size = calculatePdfRenderSize(dimensions.$1, dimensions.$2);
    final pixels = malloc<Uint8>(size.width * size.height * 4);
    try {
      _throwIfCancelled(cancelToken);
      await _untilReady(_renderNativePdfPage, (
        id: id,
        buffer: pixels.address,
        width: size.width,
        height: size.height,
      ));
      _throwIfCancelled(cancelToken);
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

int _createNativePdf(int size) {
  final state = _NativePdfState(size);
  final id = state.availability.address;
  _nativePdfs[id] = state;
  return id;
}

/// Opens a PDF that was mirrored to disk; PDFium reads it through the same
/// [_pdfWindow] block callback, but every byte is already available locally.
int _createLocalPdf((String, int) params) {
  final (path, size) = params;
  final state = _NativePdfState.local(size, File(path).openSync());
  final id = state.access.address;
  _nativePdfs[id] = state;
  return id;
}

void _disposeNativePdf(int id) => _nativePdfs.remove(id)?.dispose();

void _storeNativePdfRange((int, int, Uint8List) params) {
  final (id, offset, bytes) = params;
  final state = _nativePdfs[id]!;
  for (var at = 0; at < bytes.length; at += _pdfWindow) {
    state.blocks[(offset + at) ~/ _pdfWindow] = Uint8List.sublistView(
      bytes,
      at,
      math.min(at + _pdfWindow, bytes.length),
    );
  }
  state.evict();
}

_PdfStep<(int, bool)> _openNativePdf(int id) {
  final state = _nativePdfs[id]!;
  final api = state.api;
  if (state.isLocal) {
    if (state.document == nullptr) {
      state.document = api.FPDF_LoadCustomDocument(state.access, nullptr);
    }
    if (state.document == nullptr) {
      throw const FormatException('PDF document is unreadable or encrypted');
    }
    return state.step((
      api.FPDF_GetPageCount(state.document),
      api.FPDF_GetSecurityHandlerRevision(state.document) >= 0,
    ));
  }
  if (state.document == nullptr) {
    final status = api.FPDFAvail_IsDocAvail(state.availability, state.hints);
    if (status == pdfium.PDF_DATA_ERROR) {
      throw const FormatException('PDF document data is corrupted');
    }
    if (status != pdfium.PDF_DATA_AVAIL) return state.step(null);
    state.document = api.FPDFAvail_GetDocument(state.availability, nullptr);
    if (state.document == nullptr) {
      if (state.pending.isNotEmpty) return state.step(null);
      throw const FormatException('PDF document is unreadable or encrypted');
    }
  }
  return state.step((
    api.FPDF_GetPageCount(state.document),
    api.FPDF_GetSecurityHandlerRevision(state.document) >= 0,
  ));
}

_PdfStep<List<PdfOutlineNode>> _outlineNativePdf(int id) {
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
  // Bookmarks have no IsOutlineAvail API. Unavailable indirect objects are
  // retried after fetching the missing ranges; partial outlines are discarded.
  return state.step(outline);
}

_PdfStep<(double, double)> _loadNativePdfPage((int, int) params) {
  final (id, number) = params;
  final state = _nativePdfs[id]!;
  final api = state.api;
  if (!state.isLocal) {
    // Re-drive the document-level parser first: after new ranges arrive it has
    // to continue parsing before page objects can be answered, and that pass is
    // what reports the next ranges it needs. Without it PDFium keeps replying
    // "not available" while asking for nothing.
    final docStatus = api.FPDFAvail_IsDocAvail(
      state.availability,
      state.hints,
    );
    if (docStatus == pdfium.PDF_DATA_ERROR) {
      throw const FormatException('PDF document data is corrupted');
    }
    if (docStatus != pdfium.PDF_DATA_AVAIL) {
      return state.step(null);
    }
    final formStatus = api.FPDFAvail_IsFormAvail(
      state.availability,
      state.hints,
    );
    if (formStatus == pdfium.PDF_FORM_ERROR) {
      throw const FormatException('PDF form data is corrupted');
    }
    if (formStatus == pdfium.PDF_FORM_NOTAVAIL) {
      return state.step(null);
    }
    final pageStatus = api.FPDFAvail_IsPageAvail(
      state.availability,
      number - 1,
      state.hints,
    );
    if (pageStatus == pdfium.PDF_DATA_ERROR) {
      throw const FormatException('PDF page data is corrupted');
    }
    if (pageStatus != pdfium.PDF_DATA_AVAIL) {
      return state.step(null);
    }
  }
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
  if (state.page == nullptr) {
    if (state.pending.isNotEmpty) return state.step(null);
    throw PdfPageRenderException(number);
  }
  return state.step((
    api.FPDF_GetPageWidthF(state.page),
    api.FPDF_GetPageHeightF(state.page),
  ));
}

_PdfStep<bool> _renderNativePdfPage(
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
    return state.step(true);
  } finally {
    api.FPDFBitmap_Destroy(bitmap);
  }
}

class _NativePdfState {
  _NativePdfState(this.size) : file = null {
    access.ref
      ..m_FileLen = size
      ..m_GetBlock = getBlock.nativeFunction;
    fileAvail.ref
      ..version = 1
      ..IsDataAvail = isDataAvail.nativeFunction;
    hints.ref
      ..version = 1
      ..AddSegment = addSegment.nativeFunction;
    availability = api.FPDFAvail_Create(fileAvail, access);
    if (availability == nullptr) {
      dispose();
      throw const FormatException('PDF availability could not be initialized');
    }
  }

  _NativePdfState.local(this.size, RandomAccessFile this.file) {
    access.ref
      ..m_FileLen = size
      ..m_GetBlock = getBlock.nativeFunction;
  }

  final int size;
  final RandomAccessFile? file;
  final api = _remotePdfium;
  final access = calloc<pdfium.FPDF_FILEACCESS>();
  final fileAvail = calloc<pdfium.FX_FILEAVAIL>();
  final hints = calloc<pdfium.FX_DOWNLOADHINTS>();
  final blocks = <int, Uint8List>{};
  final pending = <int>{};
  bool requiresFullDownload = false;
  pdfium.FPDF_AVAIL availability = nullptr;
  pdfium.FPDF_DOCUMENT document = nullptr;
  pdfium.FPDF_PAGE page = nullptr;
  int? loadedPage;
  pdfium.FPDF_FORMHANDLE form = nullptr;
  Pointer<pdfium.FPDF_FORMFILLINFO>? formInfo;

  /// True when the document is parsed from a local mirror instead of ranges.
  bool get isLocal => file != null;

  late final getBlock =
      NativeCallable<
        Int Function(
          Pointer<Void>,
          UnsignedLong,
          Pointer<UnsignedChar>,
          UnsignedLong,
        )
      >.isolateLocal(_getBlock, exceptionalReturn: 0);
  late final isDataAvail =
      NativeCallable<
        Int Function(Pointer<pdfium.FX_FILEAVAIL>, Size, Size)
      >.isolateLocal(_isDataAvail, exceptionalReturn: 0);
  late final addSegment =
      NativeCallable<
        Void Function(Pointer<pdfium.FX_DOWNLOADHINTS>, Size, Size)
      >.isolateLocal(_addSegment);

  int _isDataAvail(Pointer<pdfium.FX_FILEAVAIL> _, int offset, int length) {
    if (offset < 0 || length < 0 || offset > size || length > size - offset) {
      return 0;
    }
    if (length == 0) return 1;
    if (isLocal) return 1;
    var available = true;
    final end = offset + length;
    for (var block = offset ~/ _pdfWindow; block * _pdfWindow < end; block++) {
      if (!blocks.containsKey(block)) {
        pending.add(block);
        available = false;
      }
    }
    return available ? 1 : 0;
  }

  void _addSegment(Pointer<pdfium.FX_DOWNLOADHINTS> _, int offset, int length) {
    if (isLocal) return;
    // PDFium's damaged-xref repair requests the whole file; remember it so the
    // reader can fetch the file once instead of failing the page outright.
    if (offset == 0 && length >= size && size > _pdfWindow) {
      requiresFullDownload = true;
    }
    _isDataAvail(nullptr, offset, math.min(length, size - offset));
  }

  int _getBlock(
    Pointer<Void> _,
    int offset,
    Pointer<UnsignedChar> buffer,
    int length,
  ) {
    final local = file;
    if (local != null) {
      final output = buffer.cast<Uint8>().asTypedList(length);
      try {
        local.setPositionSync(offset);
        var read = 0;
        while (read < length) {
          final count = local.readIntoSync(Uint8List.sublistView(output, read));
          if (count <= 0) break;
          read += count;
        }
        return read == length ? 1 : 0;
      } catch (_) {
        return 0;
      }
    }
    if (_isDataAvail(nullptr, offset, length) == 0) {
      return 0;
    }
    final output = buffer.cast<Uint8>().asTypedList(length);
    var copied = 0;
    while (copied < length) {
      final at = offset + copied;
      final index = at ~/ _pdfWindow;
      final block = blocks[index];
      // A partially fetched block can leave the tail of a read unfilled.
      if (block == null) return 0;
      _touch(index);
      final start = at % _pdfWindow;
      final count = math.min(length - copied, block.length - start);
      output.setRange(copied, copied + count, block, start);
      copied += count;
    }
    return 1;
  }

  void _touch(int index) {
    final block = blocks.remove(index);
    if (block != null) blocks[index] = block;
  }

  /// Drops the least recently used blocks once the cache exceeds its budget.
  void evict() {
    if (requiresFullDownload) return;
    while (blocks.length * _pdfWindow > _pdfCacheBytes && blocks.isNotEmpty) {
      blocks.remove(blocks.keys.first);
    }
  }

  _PdfStep<T> step<T>(T? value) {
    // A local mirror always answers synchronously from disk.
    if (isLocal) return (value: value, missing: const []);
    if (requiresFullDownload) {
      final whole = _wholeFileRanges();
      if (whole.isNotEmpty) return (value: null, missing: whole);
      // The whole file is cached now; pdfium can finish parsing it.
      requiresFullDownload = false;
    }
    final requested = pending.toList()..sort();
    pending.clear();
    final missing = <_PdfRange>[];
    for (final block in requested) {
      if (blocks.containsKey(block)) continue;
      final start = block * _pdfWindow;
      final end = math.min(size, start + _pdfWindow * _pdfReadAheadBlocks);
      if (missing.isNotEmpty) {
        final previous = missing.last;
        final covered = previous.$1 + previous.$2;
        if (start < covered) continue;
        if (start == covered && end - previous.$1 <= _pdfMaxRead) {
          missing.removeLast();
          missing.add((previous.$1, end - previous.$1));
          continue;
        }
      }
      missing.add((start, end - start));
    }
    evict();
    return (value: missing.isEmpty ? value : null, missing: missing);
  }

  List<_PdfRange> _wholeFileRanges() {
    final missing = <_PdfRange>[];
    for (var offset = 0; offset < size; offset += _pdfMaxRead) {
      final length = math.min(_pdfMaxRead, size - offset);
      if (_rangeCached(offset, length)) continue;
      missing.add((offset, length));
    }
    return missing;
  }

  bool _rangeCached(int offset, int length) {
    final end = offset + length;
    for (var block = offset ~/ _pdfWindow; block * _pdfWindow < end; block++) {
      if (!blocks.containsKey(block)) return false;
    }
    return true;
  }

  void dispose() {
    if (page != nullptr) api.FPDF_ClosePage(page);
    if (form != nullptr) api.FPDFDOC_ExitFormFillEnvironment(form);
    if (document != nullptr) api.FPDF_CloseDocument(document);
    if (availability != nullptr) api.FPDFAvail_Destroy(availability);
    getBlock.close();
    isDataAvail.close();
    addSegment.close();
    if (formInfo != null) calloc.free(formInfo!);
    calloc.free(access);
    calloc.free(fileAvail);
    calloc.free(hints);
    blocks.clear();
    try {
      file?.closeSync();
    } catch (_) {
      // The mirror handle is already gone; the file stays on disk for reuse.
    }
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
