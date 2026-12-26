part of 'settings_page.dart';

class _RecognitionSettings extends StatelessWidget {
  const _RecognitionSettings({required this.source, required this.onChanged});
  final String source;
  final VoidCallback onChanged;

  @override
  Widget build(BuildContext context) {
    final paths = TranslationModels.workerPaths(source);
    final names = <String, String>{
      'ja': 'Manga OCR',
      'v6': 'PP-OCRv6 Small',
      'en': 'PP-OCRv3 English',
      'zh5': 'PP-OCRv5 中文',
      'zh': 'PP-OCRv4 中文',
      'ko': 'PP-OCR Korean',
    };
    final engines = <String>{
      if (paths.jaEncoder != null && !paths.engines.contains('ja')) 'ja',
      ...paths.engines,
    };
    final active = TranslationModels.isReadyFor(source)
        ? engines.map((e) => names[e] ?? e).join(' · ')
        : 'Models not downloaded'.tl;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        SelectSetting(
          title: 'Text recognizer'.tl,
          settingKey: 'imageTranslationOcr',
          optionTranslation: {
            'balanced':
                (App.isMobile ? 'Automatic on mobile' : 'Automatic on desktop')
                    .tl,
            'manga': 'Manga OCR · 日本語',
            'fast': 'PP-OCRv6 Small',
            'english': names['en']!,
            'zh5': names['zh5']!,
            'zh': names['zh']!,
            'ko': names['ko']!,
            'legacy': 'Original recognition models'.tl,
          },
          onChanged: () {
            TranslationModels.invalidateReadyCache();
            TranslationWorker.instance.release();
            onChanged();
          },
        ),
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
          child: Text(
            '@models available for this language. Re-translate saved pages to apply changes.'
                .tlParams({'models': active}),
            style: Theme.of(context).textTheme.bodySmall,
          ),
        ),
      ],
    );
  }
}

/// Management page for offline translation model files: download (with
/// progress and mirror fallback), delete, and choice of download endpoint.
class TranslationModelsPage extends StatefulWidget {
  const TranslationModelsPage({super.key, this.sourceLang});

  /// Source language whose OCR models are marked "required", or null to use the
  /// global setting. Passed by the reader's per-comic settings so the page marks
  /// the models that comic actually needs, not the ones the global default does.
  final String? sourceLang;

  @override
  State<TranslationModelsPage> createState() => _TranslationModelsPageState();
}

class _TranslationModelsPageState extends State<TranslationModelsPage> {
  @override
  void initState() {
    TranslationModelStore.instance.addListener(_update);
    super.initState();
  }

  @override
  void dispose() {
    TranslationModelStore.instance.removeListener(_update);
    super.dispose();
  }

  void _update() {
    if (mounted) setState(() {});
  }

  static String _componentName(String id) {
    return switch (id) {
      'hy_mt2_q4' => 'Hy-MT2 · 1.8B Q4',
      'ppocr6_small' => 'PP-OCRv6 Small · Japanese / English'.tl,
      'text_detector' => "Text detector".tl,
      'ocr_ja' => 'Manga OCR · 日本語',
      'ocr_zh_v5' => "Chinese OCR (Simplified + Traditional)".tl,
      'ocr_zh' => "Chinese / Latin OCR".tl,
      'ocr_en' => "English OCR".tl,
      'ocr_ko' => "Korean OCR".tl,
      _ => id,
    };
  }

  static String _formatSize(int bytes) {
    if (bytes >= 1 << 30) {
      return "${(bytes / (1 << 30)).toStringAsFixed(2)} GB";
    }
    if (bytes >= 1 << 20) {
      return "${(bytes / (1 << 20)).toStringAsFixed(1)} MB";
    }
    return "${(bytes / (1 << 10)).toStringAsFixed(0)} KB";
  }

  @override
  Widget build(BuildContext context) {
    var requiredIds = TranslationModels.requiredFor(
      widget.sourceLang ?? TranslationConfig.global.sourceLang,
    ).map((c) => c.id).toSet();
    if (TranslationConfig.useOffline) requiredIds.add(TranslationModels.hy.id);
    return Scaffold(
      body: SmoothCustomScrollView(
        scrollbarTopPadding: context.padding.top + 56,
        slivers: [
          SliverAppbar(title: Text("Translation models".tl)),
          SelectSetting(
            title: "Model download source".tl,
            settingKey: "imageTranslationHfEndpoint",
            optionTranslation: const {
              'https://huggingface.co': "HuggingFace",
              'https://hf-mirror.com': "hf-mirror.com",
            },
          ).toSliver(),
          ListTile(
            title: Text("Storage used by models".tl),
            subtitle: Text(
              _formatSize(TranslationModelStore.instance.installedSizeBytes),
            ),
          ).toSliver(),
          if (!TranslationConfig.useOffline && TranslationModels.hy.isInstalled)
            ListTile(
              leading: const Icon(Icons.offline_bolt_outlined),
              title: Text('On-device · Hy-MT2'.tl),
              subtitle: Text('Offline dialogue translation'.tl),
              trailing: TextButton(
                onPressed: () {
                  appdata.settings[TranslationConfig.engineKey] = 'hy';
                  appdata.saveData();
                  ImageTranslationService.instance.clearQueue();
                  setState(() {});
                },
                child: Text("Enable".tl),
              ),
            ).toSliver(),
          _RecognitionSettings(
            source: widget.sourceLang ?? TranslationConfig.global.sourceLang,
            onChanged: () {
              ImageTranslationService.instance.clearQueue();
              setState(() {});
            },
          ).toSliver(),
          _buildSectionHeader(context, 'On-device translation'.tl).toSliver(),
          _buildComponent(
            context,
            TranslationModels.hy,
            requiredIds,
          ).toSliver(),
          _buildSectionHeader(
            context,
            'Detection and recognition'.tl,
          ).toSliver(),
          _buildComponent(
            context,
            TranslationModels.fastOcr,
            requiredIds,
          ).toSliver(),
          _buildSectionHeader(context, "Text detection".tl).toSliver(),
          for (var component in TranslationModels.all)
            if (component.id == 'text_detector')
              _buildComponent(context, component, requiredIds).toSliver(),
          _buildSectionHeader(context, "Text recognition".tl).toSliver(),
          for (var component in TranslationModels.all)
            if (component.id.startsWith('ocr_'))
              _buildComponent(context, component, requiredIds).toSliver(),
          const SliverPadding(padding: EdgeInsets.only(bottom: 16)),
        ],
      ),
    );
  }

  Widget _buildSectionHeader(BuildContext context, String title) {
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 16, 16, 4),
      child: Text(
        title,
        style: Theme.of(
          context,
        ).textTheme.titleSmall?.copyWith(color: context.colorScheme.primary),
      ),
    );
  }

  Widget _buildComponent(
    BuildContext context,
    ModelComponent component,
    Set<String> requiredIds,
  ) {
    var store = TranslationModelStore.instance;
    var state = store.stateOf(component);
    var installed = component.isInstalled;
    Widget trailing;
    if (state.downloading) {
      trailing = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 20,
            height: 20,
            child: CircularProgressIndicator(
              strokeWidth: 2.4,
              value: state.progress <= 0 ? null : state.progress,
            ),
          ),
          const SizedBox(width: 8),
          Text("${(state.progress * 100).toStringAsFixed(0)}%"),
          IconButton(
            icon: const Icon(Icons.close),
            onPressed: () => store.cancelDownload(component),
          ),
        ],
      );
    } else if (installed) {
      trailing = Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.check_circle, color: context.colorScheme.primary),
          IconButton(
            icon: const Icon(Icons.delete_outline),
            onPressed: () {
              showConfirmDialog(
                context: App.rootContext,
                title: "Delete".tl,
                content: "Delete the downloaded model files?".tl,
                btnColor: context.colorScheme.error,
                onConfirm: () {
                  if (component == TranslationModels.hy) {
                    unawaited(
                      TranslationEngine.release().then(
                        (_) => store.delete(component),
                      ),
                    );
                  } else {
                    store.delete(component);
                  }
                },
              );
            },
          ),
        ],
      );
    } else {
      trailing = Button.filled(
        onPressed: () => store.download(component),
        child: Text("Download".tl),
      ).fixHeight(32);
    }
    String subtitle = _formatSize(component.approxSizeBytes);
    if (component == TranslationModels.hy) {
      subtitle += " · ${"Offline dialogue translation".tl}";
    }
    if (component == TranslationModels.fastOcr) {
      subtitle += " · ${"Fast multilingual OCR".tl}";
    }
    if (requiredIds.contains(component.id) && !installed) {
      subtitle += " · ${"Required by current settings".tl}";
    }
    if (state.error != null) {
      subtitle += "\n${"Download failed".tl}: ${state.error}";
    }
    return ListTile(
      title: Text(_componentName(component.id)),
      subtitle: Text(subtitle),
      isThreeLine: state.error != null,
      trailing: trailing,
    );
  }
}
