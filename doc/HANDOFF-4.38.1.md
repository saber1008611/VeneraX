# VeneraX 4.38.1 — 「停一下」的真凶：每帧一次的全量渲染盒扫描

> 4.38.0 之后的现象从「窜一下」变成「停一下」，用户原话：**「没有规律，随机」**、
> **「我说的是 app 现在现状是'停一下'」**。
> 这一版把它归因到 `_onScrollPositionSettled` 的 fallback 全量扫描，并把该扫描从
> O(n × 祖先链矩阵) 降到 O(n × 两次字段读)。

## 1. 先把「停一下」量化为数字

`logs-4380b.txt`（4.38.0，平板实测 137 s，`autoscroll=25`，`probe=on`）：

| 指标 | 值 |
|---|---|
| 帧总数 / 窗口数 | 19624 / 137 |
| `missed`（totalSpan > 6.94 ms） | 261（**1.33%**） |
| 有 missed 的窗口 | **126 / 137**（几乎每秒都有） |
| `slow`（>12 ms）打印条数 | 59（**0.43 次/秒**） |
| `uiStalls`（4 ms tick 检测到 isolate 冻结 ≥11 ms） | **77** |
| `overhead` 最大 | **150 ms** |

`missed` 1.9 次/秒、`uiStalls` 0.56 次/秒、`slow` 0.43 次/秒，三者同量级 —— 这是同一个
现象的三个投影。

## 2. 把慢帧分成两类，各自定性

`slow` 行同时打印了 `build` / `raster` / `overhead` / `idle` / `prevRaster`：

**A 类：`build=10~12`、`overhead=0`、`entry=1,img=1`**
新页首次构建。`PerfProbe.sync('cmBuild')` 包住整个 `ContinuousMode.build()` 全程未超
4 ms，而 `imgBody` 从未超 4 ms —— 成本在 sliver layout 内构建新 child、以及 framework
的 element 挂载，不在页面 widget 本身。

**B 类：`build=0~1`、`raster=1`、`overhead=12~150`、`prevRaster` 全为负**
VSync 准时（`vsyncGap=7`），但 `buildStart - vsyncStart` 是 12~150 ms。也就是说
**帧开始时 UI 线程已经晚了 12~150 ms，而那一帧自身只用了 1 ms**。

`prevRaster` 全负 ⇒ 上一帧的光栅早已完成，**与 GPU/光栅无关**。
`idle=0` ⇒ UI 结束到光栅开始无排队。
CPU 近似空闲 ⇒ **不是 GC**（GC 会烧 CPU），是 isolate 被同步代码占住。

B 类占比虽小（9/59），但 12~150 ms 是肉眼可见的「停一下」；A 类 10 ms 只是轻微。

## 3. 真凶：`_onScrollPositionSettled` 的 fallback 全量扫描

`_schedulePositionResolve()` 每帧在 **postFrameCallback** 里跑
`PerfProbe.sync('posSettle', _onScrollPositionSettled)`。postFrame 跑在帧之后、下一帧
之前 —— 它超时就推迟下一帧的 beginFrame，于是下一帧表现为 `overhead` 大而 `build` 小，
**正好是 B 类的形状**。

该函数用「找跨过阅读线的那一页」来确定当前页码，两条快路径（缓存索引、±6 窗口）覆盖
常规滚动；一旦缓存索引失效就掉进 fallback：

```dart
for (var i = 0; i < _entries.length; i++) {
  final geo = extentOf(i);   // findRenderObject + localToGlobal
  ...
}
```

`extentOf` 原本用 `itemBox.localToGlobal(Offset.zero)`，要为每个祖先乘一次矩阵。
代码注释里已有的实测：**204 页的章节每次 settle 114~151 ms**（约 0.6 ms/页）。
日志里那条 `overhead=150` 就是它；`overhead=12~14` 是同一个扫描在约 20 页上的版本。

它**大约每翻一页触发一次**（缓存索引失效），而 25 档自动滚动约 1~2 秒翻一页 ——
这就是「随机、没规律、停一下」的来源。

## 4. 这一版改了什么

### 4.1 `extentOf` 改读 layout pass 自己的数字（核心）

```dart
static (double, double)? _stripGeometryOf(RenderObject child) {
  RenderObject? node = child;
  while (node != null) {
    final parentData = node.parentData;
    if (parentData is SliverMultiBoxAdaptorParentData &&
        parentData.layoutOffset != null) {
      final sliver = node.parent;
      if (sliver is RenderSliver && node is RenderBox && node.hasSize) {
        return (
          parentData.layoutOffset! - sliver.constraints.scrollOffset,
          node.size.height,
        );
      }
      return null;
    }
    node = node.parent;
  }
  return null;
}
```

`layoutOffset` 是 child 在自己 sliver 内的起点，`constraints.scrollOffset` 是该 sliver
已滑出视口顶端的距离，两者相减 **就是** child 相对视口顶端的偏移 —— 与 `localToGlobal`
的 dy 同一个数，但只需两次字段读 + 几跳 parent 指针。

**两个必须注意的坑**（都会让改动静默失效或算错）：

1. **GlobalKey 解析出的 box 不是 sliver 的 child**。`SliverChildBuilderDelegate` 会给
   每项包一层 `RepaintBoundary`，而 `KeyedSubtree`（挂 GlobalKey 的地方）在它里面，
   所以 `itemBox.parentData` 是普通 `BoxParentData`，直接读会永远 miss。必须向上爬到
   `parentData is SliverMultiBoxAdaptorParentData` 的那个 render object。
2. **不能减 `position.pixels`**：strip 是 center-keyed 的**双 sliver**（pivot 前/后各一个，
   两者都用 center key），每个 sliver 的 layoutOffset 原点是 pivot 而不是 scroll 原点。
   用 `pixels` 会在跨 pivot 时错位。

### 4.2 保留旧路径 + 交叉校验（正确性优先）

- 只在 `vertical` 且 `photoViewController.scale ≈ 1` 时走新路径；横向、缩放时仍走
  `localToGlobal`。
- 每次 settle 的前 4 次 `extentOf` 调用会用两种方法各算一次，偏差 > 2 px 就
  记 `ReaderResolve` 日志并**采用旧方法的结果**。这样即使坐标系假设在某种布局下
  不成立（padding / 第三个 sliver / 缩放），也只会退回旧行为，不会把页码指示器搞错。

### 4.3 补齐「冻结现场」探针

`PerfProbe` 新增：

- `_span`：当前正在执行的 `sync` 段名（嵌套安全）；
- `mark(name)`：一个赋值，记录最近跨过的检查点 + 时刻；
- `nowDoing()`：`span=X mark=Y since=Zms`。

`uiWatchTimer` 的 4 ms tick 一旦发现冻结 ≥11 ms，直接输出：

```
ReaderStall ms=13 span=- mark=tex.arrive since=4 rss=412
```

- `span` 为空 ⇒ 冻结发生在任何被测同步段之外；
- `mark` + `since` 划定「阻塞调用在这两个检查点之间」；
- `rss` 区分堆事件与阻塞 syscall。

已埋的 mark：`cacheAround`（`_cacheAround` 入口）、`tex.arrive`（`RawPageImage._adopt`
的 setState 之后）。`posSettle` 由已有的 `PerfProbe.sync('posSettle', ...)` 覆盖。

## 5. 预期与验收

- `ReaderResolve` 日志 **一条都不应出现**（出现即说明新路径在这个布局下不等价，
  需要按日志里的 `layout/scroll/transform` 三个数调整）。
- `overhead` 的最大值应从不低于 12 掉到个位数；`slow` 里 `overhead>=10` 的条数应为 0。
- `missed` 不会归零（A 类还在），但 `slow 152ms` 那种长停顿应消失。
- 主观：**「停一下」应变成「察觉不到的轻微顿」**。如果还明显，下一步看 `ReaderStall`
  的 `span/mark`。

## 6. 还没做的

- **A 类 10~12 ms**（新页首次构建）未动。它不在 `cmBuild` 也不在 `imgBody` 内，成本在
  sliver layout 内构建 child + element 挂载。可选方向：把每页依赖的 InheritedWidget
  数据在更高层取一次传下去，减少新 element 的 `dependOnInheritedWidgetOfExactType`
  遍历；或缩短每页 widget 树深度。
- 全量扫描仍是 O(n)，只是常数极小（204 页约几十 µs）。真要 O(log n) 需要维护
  prefix-sum 高度索引，等这一版确认无回归后再考虑。
