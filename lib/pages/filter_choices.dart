import 'package:flutter/material.dart';

/// The caller owns the selection. Folding a long list never changes its value.
class FilterChoices extends StatefulWidget {
  const FilterChoices({
    super.key,
    required this.label,
    required this.choices,
    required this.selected,
    required this.onPick,
    this.keepOpen = false,
    this.multiple = false,
    this.shortcuts = false,
    this.trailing,
  });
  final String label;
  final Map<String, String> choices;
  final List<String> selected;
  final ValueChanged<String> onPick;
  final bool keepOpen, multiple, shortcuts;
  final Widget? trailing;

  /// Ranking is a primary action, never a collapsible bank of choices.
  static bool isRankingLabel(String label) =>
      const {"榜单", "榜單", "排行榜", "排行", "Ranking", "Rankings"}.contains(label);

  @override
  State<FilterChoices> createState() => _ChoicesState();
}

class _ChoicesState extends State<FilterChoices> {
  bool expanded = false;
  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    final fold =
        !widget.keepOpen &&
        !widget.shortcuts &&
        !FilterChoices.isRankingLabel(widget.label) &&
        widget.choices.length > 10;
    final open = !fold || expanded;
    final selected = widget.selected
        .map((s) => widget.choices[s])
        .whereType<String>()
        .toList();
    final summary = selected.isEmpty
        ? (widget.shortcuts ? '点击选择' : '不限')
        : selected.length == 1
        ? selected.first
        : '${selected.first} 等 ${selected.length} 项';
    final inline =
        !fold &&
        widget.label.length <= 4 &&
        MediaQuery.textScalerOf(context).scale(14) <= 17.25;
    final heading = Text(
      widget.label,
      style: TextStyle(
        fontSize: 14,
        fontWeight: FontWeight.w600,
        color: c.onSurfaceVariant,
      ),
    );
    final options = Wrap(
      spacing: 5.5,
      runSpacing: 5.5,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        for (final e in widget.choices.entries)
          FilterPill(
            label: e.value,
            active: widget.selected.contains(e.key),
            onTap: () => widget.onPick(e.key),
          ),
        ?widget.trailing,
      ],
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 3.5),
      child: Material(
        color: c.surfaceContainerLow.withValues(alpha: .82),
        borderRadius: BorderRadius.circular(13.5),
        child: inline
            ? Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 9,
                  vertical: 5.5,
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    SizedBox(
                      width: widget.label.length > 2 ? 72 : 45,
                      child: Padding(
                        padding: const EdgeInsets.only(top: 6.75),
                        child: heading,
                      ),
                    ),
                    Expanded(child: options),
                  ],
                ),
              )
            : Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  InkWell(
                    borderRadius: BorderRadius.circular(13.5),
                    onTap: fold
                        ? () => setState(() => expanded = !expanded)
                        : null,
                    child: Padding(
                      padding: EdgeInsets.symmetric(
                        horizontal: 11.25,
                        vertical: fold ? 10 : 6.75,
                      ),
                      child: Row(
                        children: [
                          Expanded(child: heading),
                          if (fold) ...[
                            Flexible(
                              child: Text(
                                summary,
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                                style: TextStyle(
                                  fontSize: 13.5,
                                  color: c.primary,
                                ),
                              ),
                            ),
                            const SizedBox(width: 6.75),
                            Text(
                              '${widget.choices.length}',
                              style: TextStyle(
                                fontSize: 12.5,
                                color: c.onSurfaceVariant,
                              ),
                            ),
                            Icon(
                              open ? Icons.expand_less : Icons.expand_more,
                              size: 20,
                              color: c.onSurfaceVariant,
                            ),
                          ],
                        ],
                      ),
                    ),
                  ),
                  if (open)
                    Padding(
                      padding: const EdgeInsets.fromLTRB(9, 0, 9, 8),
                      child: options,
                    ),
                ],
              ),
      ),
    );
  }
}

class FilterPill extends StatelessWidget {
  const FilterPill({
    super.key,
    required this.label,
    required this.active,
    required this.onTap,
    this.icon,
  });
  final bool active;
  final String label;
  final VoidCallback onTap;
  final IconData? icon;
  @override
  Widget build(BuildContext context) {
    final c = Theme.of(context).colorScheme;
    return Semantics(
      button: true,
      selected: active,
      child: Material(
        color: active ? c.primary : c.surface,
        shape: StadiumBorder(
          side: BorderSide(
            color: active ? c.primary : c.outlineVariant.withValues(alpha: .8),
          ),
        ),
        child: InkWell(
          customBorder: const StadiumBorder(),
          onTap: onTap,
          child: Container(
            constraints: const BoxConstraints(minHeight: 34),
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 4.5),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              mainAxisAlignment: MainAxisAlignment.center,
              children: [
                Flexible(
                  child: Text(
                    label,
                    textAlign: TextAlign.center,
                    style: TextStyle(
                      color: active ? c.onPrimary : c.onSurface,
                      fontWeight: active ? FontWeight.w600 : FontWeight.w400,
                      fontSize: 14,
                    ),
                  ),
                ),
                if (icon != null) ...[
                  const SizedBox(width: 3.5),
                  Icon(icon, size: 16, color: active ? c.onPrimary : c.primary),
                ],
              ],
            ),
          ),
        ),
      ),
    );
  }
}
