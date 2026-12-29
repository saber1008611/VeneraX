part of 'components.dart';

class ComicCoverFrame extends StatelessWidget {
  const ComicCoverFrame({super.key, required this.title, required this.child});
  final String title;
  final Widget child;

  @override
  Widget build(BuildContext context) => Padding(
    padding: SliverGridDelegateWithComics.padding,
    child: Column(
      children: [
        Expanded(child: SizedBox.expand(child: child)),
        SizedBox(
          height: SliverGridDelegateWithComics.titleHeight,
          child: Center(
            child: Text(
              title.replaceAll('\n', ' '),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(fontWeight: FontWeight.w500),
            ),
          ),
        ),
      ],
    ),
  );
}

class ComicCoverStrip extends StatelessWidget {
  const ComicCoverStrip({
    super.key,
    required this.itemCount,
    required this.itemBuilder,
  });
  final int itemCount;
  final IndexedWidgetBuilder itemBuilder;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final layout = SliverGridDelegateWithComics.of(
        context,
      ).layoutForWidth(constraints.maxWidth);
      return SizedBox(
        height: layout.childMainAxisExtent,
        child: ListView.builder(
          scrollDirection: Axis.horizontal,
          itemExtent: layout.childCrossAxisExtent,
          itemCount: itemCount,
          itemBuilder: itemBuilder,
        ),
      );
    },
  );
}

class SimpleComicTile extends StatelessWidget {
  const SimpleComicTile({
    super.key,
    required this.comic,
    this.onTap,
    this.onMenu,
    this.heroID,
  });
  final Comic comic;
  final VoidCallback? onTap;
  final ValueChanged<Offset>? onMenu;
  final Object? heroID;

  @override
  Widget build(BuildContext context) {
    void menu() {
      final box = context.findRenderObject() as RenderBox;
      onMenu!(box.localToGlobal(box.size.center(Offset.zero)));
    }

    return ComicTile(
      comic: comic,
      heroID: heroID,
      onLongPressed: onMenu == null ? null : menu,
      onSecondaryPressed: onMenu == null ? null : menu,
      onTap:
          onTap ??
          () => context.to(
            () => ComicPage(
              id: comic.id,
              sourceKey: comic.sourceKey,
              cover: comic.cover,
              title: comic.title,
              heroID: heroID,
            ),
          ),
    );
  }
}

/// Use the containing pane for dialog and inline previews. A ListTile's
/// leading/trailing slots cap the height at 56, so lay the image beside it.
class ComicCoverRow extends StatelessWidget {
  const ComicCoverRow({
    super.key,
    required this.cover,
    required this.children,
    this.crossAxisAlignment = CrossAxisAlignment.center,
    this.inset = 0,
  });
  final Widget? cover;
  final List<Widget> children;
  final CrossAxisAlignment crossAxisAlignment;
  final double inset;

  @override
  Widget build(BuildContext context) => LayoutBuilder(
    builder: (context, constraints) {
      final size = SliverGridDelegateWithComics.of(
        context,
      ).coverSize(constraints.maxWidth + inset);
      return Row(
        crossAxisAlignment: crossAxisAlignment,
        children: [
          if (cover != null)
            SizedBox.fromSize(
              size: size,
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: cover,
              ),
            ),
          ...children,
        ],
      );
    },
  );
}

class ComicInfoTile extends StatelessWidget {
  const ComicInfoTile({
    super.key,
    required this.cover,
    required this.title,
    this.subtitle,
    this.trailing,
    this.onTap,
    this.enabled = true,
    this.selected = false,
    this.contentPadding,
  });
  final Widget cover;
  final Widget title;
  final Widget? subtitle;
  final Widget? trailing;
  final VoidCallback? onTap;
  final bool enabled;
  final bool selected;
  final EdgeInsetsGeometry? contentPadding;

  @override
  Widget build(BuildContext context) => InkWell(
    onTap: enabled ? onTap : null,
    child: Padding(
      padding: SliverGridDelegateWithComics.padding,
      child: ComicCoverRow(
        inset: SliverGridDelegateWithComics.padding.horizontal,
        cover: cover,
        children: [
          Expanded(
            child: ListTile(
              title: title,
              subtitle: subtitle,
              trailing: trailing,
              enabled: enabled,
              selected: selected,
              contentPadding: contentPadding,
            ),
          ),
        ],
      ),
    ),
  );
}
