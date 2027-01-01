import 'package:venera/pages/filter_choices.dart';
import "package:flutter/material.dart";
import "package:venera/components/components.dart";
import "package:venera/foundation/app.dart";
import "package:venera/foundation/comic_source/comic_source.dart";
import "package:venera/utils/translations.dart";

class CategoryComicsPage extends StatefulWidget {
  const CategoryComicsPage({
    required this.category,
    this.param,
    required this.categoryKey,
    this.options,
    super.key,
  });

  final String category;

  final String? param;

  final String categoryKey;

  final List<String>? options;

  @override
  State<CategoryComicsPage> createState() => _CategoryComicsPageState();
}

class _CategoryComicsPageState extends State<CategoryComicsPage> {
  late final CategoryComicsData data;
  late List<CategoryComicsOptions>? options;
  late final CategoryOptionsLoader? optionsLoader;
  late List<String> optionsValue;
  late String sourceKey;
  String? error;

  void Function()? _enterSelection;
  bool _selecting = false;

  /// Page chip state: the list scrolls continuously and draws its own chip
  /// (bottom left, on the shell bar's row), so only the pagination object is
  /// needed here.
  final ComicListPagination _pagination = ComicListPagination();

  void findData() {
    for (final source in ComicSource.all()) {
      if (source.categoryData?.key == widget.categoryKey) {
        if (source.categoryComicsData == null) {
          throw "The comic source ${source.name} does not support category comics";
        }
        data = source.categoryComicsData!;
        if (data.options != null) {
          options = data.options!.where((element) {
            if (element.notShowWhen.contains(widget.category)) {
              return false;
            } else if (element.showWhen != null) {
              return element.showWhen!.contains(widget.category);
            }
            return true;
          }).toList();
        } else {
          options = null;
        }
        if (data.optionsLoader != null) {
          optionsLoader = data.optionsLoader;
          loadOptions();
        }
        resetOptionsValue();
        sourceKey = source.key;
        return;
      }
    }
    throw "${widget.categoryKey} Not found";
  }

  void resetOptionsValue() {
    if (options == null) return;
    var defaultOptionsValue = options!
        .map((e) => e.options.keys.first)
        .toList();
    if (optionsValue.length != options!.length ||
        List.generate(
          options!.length,
          (i) => i,
        ).any((i) => !options![i].options.containsKey(optionsValue[i]))) {
      var newOptionsValue = List<String>.filled(options!.length, "");
      for (var i = 0; i < options!.length; i++) {
        final previous = optionsValue.elementAtOrNull(i);
        newOptionsValue[i] = options![i].options.containsKey(previous)
            ? previous!
            : defaultOptionsValue[i];
      }
      optionsValue = newOptionsValue;
    }
  }

  void loadOptions() async {
    final res = await optionsLoader!(widget.category, widget.param);
    if (!mounted) return;
    if (res.error) {
      setState(() {
        error = res.errorMessage;
      });
    } else {
      setState(() {
        options = res.data;
        resetOptionsValue();
        error = null;
      });
    }
  }

  @override
  void initState() {
    if (widget.options != null) {
      optionsValue = List.of(widget.options!);
    } else {
      optionsValue = [];
    }
    findData();
    super.initState();
  }

  @override
  Widget build(BuildContext context) {
    var topPadding = context.padding.top + 56.0;

    Widget body;

    if (options == null) {
      body = Center(child: CircularProgressIndicator());
    } else if (error != null) {
      body = NetworkError(
        message: error!,
        retry: () {
          setState(() {
            error = null;
          });
          loadOptions();
        },
      );
    } else {
      body = Stack(
        children: [
          Positioned.fill(
            child: ComicList(
              key: Key(widget.category + optionsValue.toString()),
              enableSelection: true,
              forceContinuous: true,
              showPageSelector: false,
              pagination: _pagination,
              selectionHandlerCallback: (fn) => _enterSelection = fn,
              onSelectionStateChanged: (s) => setState(() => _selecting = s),
              errorLeading: buildOptions().paddingTop(topPadding),
              leadingSliver: buildOptions().paddingTop(topPadding).toSliver(),
              scrollbarTopPadding: topPadding,
              loadPage: (i) =>
                  data.load(widget.category, widget.param, optionsValue, i),
              trailingSliver: NaviPane.maybeOf(context) == null
                  ? const SliverToBoxAdapter(child: SizedBox(height: 68))
                  : null,
            ),
          ),
          NaviPane.pageChip(context, ComicPageChip(pagination: _pagination)),
        ],
      );
    }

    return Scaffold(
      extendBodyBehindAppBar: true,
      // The grid renders its own selection bar; hide this one while selecting.
      appBar: _selecting
          ? null
          : Appbar(
              title: Text(widget.category),
              actions: [
                Tooltip(
                  message: "Multi-Select".tl,
                  child: IconButton(
                    icon: const Icon(Icons.checklist),
                    onPressed: () => _enterSelection?.call(),
                  ),
                ),
              ],
            ),
      body: body,
    );
  }

  Widget buildOptions() {
    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var g = 0; g < options!.length; g++)
            if (options![g].options.length > 1)
              FilterChoices(
                key: ValueKey('$sourceKey/$g/${options![g].label}'),
                label: options![g].label.ts(sourceKey),
                choices: options![g].options.map(
                  (k, v) => MapEntry(k, v.ts(sourceKey)),
                ),
                keepOpen:
                    options![g].keepOpen ??
                    (sourceKey == 'picacomic' ||
                        sourceKey == 'wnacg' ||
                        FilterChoices.isRankingLabel(options![g].label)),
                selected: [optionsValue[g]],
                onPick: (key) {
                  if (optionsValue[g] != key) {
                    setState(() => optionsValue[g] = key);
                  }
                },
              ),
        ],
      ),
    );
  }
}
