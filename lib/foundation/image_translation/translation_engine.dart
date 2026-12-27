import 'dart:async';
import 'dart:math' as math;

import 'package:llamadart/llamadart.dart';
import 'package:venera/foundation/appdata.dart';
import 'dialogue_terms.dart';
import 'translation_types.dart';
import 'package:venera/foundation/image_translation/llm_translator.dart';
import 'package:venera/foundation/image_translation/translation_config.dart';
import 'package:venera/foundation/image_translation/translation_models.dart';
import 'package:venera/foundation/image_translation/translation_targets.dart';

/// This is the only dispatch point for the reader, chapter jobs and sample.
/// A missing or broken local model must never send text to an online service.
abstract final class TranslationEngine {
  static bool ready(TranslationConfig config) => config.offline
      ? TranslationModels.offlineReady &&
            TranslationConfig.supportsOffline(
              config.sourceLang,
              config.targetLang,
            )
      : LlmTranslator.isConfigured;

  static Future<LlmTranslationResult> translate(
    List<String> texts,
    TranslationConfig config, {
    required String sourceLang,
    Map<String, String> glossary = const {},
    bool Function()? shouldCancel,
    void Function(int, int)? progress,
  }) async {
    if (shouldCancel?.call() == true) throw const PipelineCanceled();
    if (texts.isEmpty) return const LlmTranslationResult([], {});
    if (!config.isCurrentEngine) {
      throw StateError('Translation engine changed');
    }
    if (!config.offline) {
      return LlmTranslator.translateBatch(
        texts,
        config.targetLang,
        glossary: glossary,
        sourceLang: sourceLang,
        progress: progress,
      );
    }
    if (!ready(config)) {
      throw StateError(
        'Offline translation model unavailable for this language pair',
      );
    }
    final translated = await _local.translate(
      texts,
      config.targetLang,
      glossary,
      progress,
      shouldCancel: shouldCancel,
    );
    return LlmTranslationResult(translated, const {});
  }

  static void cancelStoppedGeneration() => _local.cancelStoppedGeneration();

  static final _local = HyTranslator();
  static Future<void> release() => _local.release();
}

/// A single memory-mapped model and a single decoding context. OCR can overlap
/// a generation, but two pages must never race to fill the same KV cache.
class HyTranslator {
  HyTranslator({this.path});
  final String? path;
  LlamaEngine? _engine;
  Timer? _timer;
  Future<void> _tail = Future.value();
  int _pending = 0;

  // Only the job holding the model can cancel native generation. Other
  // queued jobs check their own token when they reach the head of the queue.
  bool Function()? _activeCancellation;
  void cancelStoppedGeneration() {
    if (_activeCancellation?.call() == true) _engine?.cancelGeneration();
  }

  Future<List<String>> translate(
    List<String> lines,
    String target,
    Map<String, String> glossary,
    void Function(int, int)? progress, {
    bool Function()? shouldCancel,
  }) {
    _timer?.cancel();
    _pending++;
    final job = _tail.then((_) async {
      if (shouldCancel?.call() == true) throw const PipelineCanceled();
      final engine = _engine ??= await LlamaEngine.load(
        LlamaModel(
          ModelSource.path(path ?? TranslationModels.hy.filePath('hy.gguf')),
        ),
        params: const ModelParams(
          contextSize: 2048,
          device: ComputeDevice.cpu,
          numberOfThreads: 4,
          numberOfThreadsBatch: 4,
        ),
      );
      _activeCancellation = shouldCancel;
      try {
        final result = <String>[];
        for (final group in groups(lines)) {
          result.addAll(
            await _translateGroup(
              engine,
              group,
              target,
              glossary,
              (done) => progress?.call(result.length + done, lines.length),
              shouldCancel,
            ),
          );
          progress?.call(result.length, lines.length);
        }
        return result;
      } catch (_) {
        if (shouldCancel?.call() == true) throw const PipelineCanceled();
        rethrow;
      } finally {
        _activeCancellation = null;
      }
    });
    _tail = job
        .then<void>(
          (_) {},
          onError: (Object e) async {
            if (e is! PipelineCanceled) await _dispose();
          },
        )
        .whenComplete(() {
          if (--_pending == 0) {
            _timer = Timer(const Duration(seconds: 75), release);
          }
        });
    return job;
  }

  static Iterable<List<String>> groups(List<String> lines) sync* {
    var group = <String>[];
    var chars = 0;
    for (final raw in lines) {
      final text = raw.replaceAll(RegExp(r'\s+'), ' ').trim();
      if (group.length >= 8 ||
          (group.isNotEmpty && chars + text.length > 360)) {
        yield group;
        group = [];
        chars = 0;
      }
      group.add(text);
      chars += text.length;
    }
    if (group.isNotEmpty) yield group;
  }

  static List<String>? aligned(String output, int expected) {
    final lines = output
        .trim()
        .split(RegExp(r'\r?\n'))
        .map((s) => s.trim())
        .where((s) => s.isNotEmpty)
        .toList();
    if (lines.isEmpty) return null;
    if (expected == 1) return [lines.join(' ')];
    return lines.length == expected ? lines : null;
  }

  Future<List<String>> _translateGroup(
    LlamaEngine engine,
    List<String> lines,
    String target,
    Map<String, String> glossary, [
    void Function(int)? onLine,
    bool Function()? shouldCancel,
  ]) async {
    if (shouldCancel?.call() == true) throw const PipelineCanceled();
    final text = lines.join('\n').replaceAll('’', "'");
    final terms = DialogueTerms.select(
      text,
      target,
      glossary,
      adult: appdata.settings['imageTranslationAdultTerms'] == true,
    );
    final prompt = [
      if (terms.isNotEmpty) ...[
        '参考下面的翻译：',
        for (final term in terms.entries) '"${term.key}" 翻译成 "${term.value}"',
        '',
      ],
      '将以下漫画对白翻译成${TranslationTargets.promptName(target)}，每行是独立的气泡。按原文逐行翻译，口语自然，不串行，不加解释。',
      '',
      text,
    ].join('\n');
    final limit = math.min(1024, math.max(48, text.length * 3 + 20));
    final deltas = engine.create(
      [LlamaChatMessage.fromText(role: LlamaChatRole.user, text: prompt)],
      params: GenerationParams(
        temp: 0.2,
        topP: 0.6,
        topK: 20,
        penalty: 1.05,
        maxTokens: limit,
      ),
    ).textDeltas();
    final reply = StringBuffer();
    var completed = 0;
    await for (final delta in deltas) {
      if (shouldCancel?.call() == true) throw const PipelineCanceled();
      reply.write(delta);
      if (onLine != null && delta.contains('\n')) {
        final parts = reply.toString().split('\n')..removeLast();
        final done = math.min(
          lines.length - 1,
          parts.where((s) => s.trim().isNotEmpty).length,
        );
        if (done > completed) onLine(completed = done);
      }
    }
    if (shouldCancel?.call() == true) throw const PipelineCanceled();
    final parsed = aligned(reply.toString(), lines.length);
    if (parsed != null) return parsed;
    // Avoid shifting every speech bubble when the model merges two lines.
    if (lines.length == 1) throw const FormatException('Empty translation');
    final mid = lines.length ~/ 2;
    return [
      ...await _translateGroup(
        engine,
        lines.sublist(0, mid),
        target,
        glossary,
        null,
        shouldCancel,
      ),
      ...await _translateGroup(
        engine,
        lines.sublist(mid),
        target,
        glossary,
        null,
        shouldCancel,
      ),
    ];
  }

  Future<void> release() {
    _timer?.cancel();
    return _tail = _tail.then((_) => _dispose());
  }

  Future<void> _dispose() async {
    final old = _engine;
    _engine = null;
    try {
      await old?.dispose();
    } catch (_) {
      /* already unloaded */
    }
  }
}
