# VeneraX 4.38.2 — 坐标系修正 + 探针缺陷修复

> 4.38.1 的改动**方向错了两次**，实测数据把它抓了出来。这一版修正，并把
> 「为什么探针之前一直读到空值」一起修掉。

## 1. 4.38.1 实测结果：没有改善，但暴露了两个问题

4.38.1（21300 帧 / 149 窗口 / 150 s，`probe=on`）：

| 指标 | 4.38.0 | 4.38.1 | 判定 |
|---|---|---|---|
| `missed` | 1.33% | **1.35%** | 无变化 |
| `slow` 条数 | 59 | 74 | 无变化（样本更长） |
| `overhead>=10` | 8 | 12 | 无变化 |
| `ReaderResolve` 报警 | — | **1092** | 快路径全部失效 |
| `ReaderStall` 的 `span` | — | **108 次全是 `-`** | 探针读不到现场 |

### 1.1 坑一：`GlobalKey` 解析出的 box 不是 sliver 的 child

`SliverChildBuilderDelegate` 会给每一项包一层 `RepaintBoundary`，而挂 GlobalKey 的
`KeyedSubtree` 在它**里面**。所以 `itemBox.parentData` 是普通 `BoxParentData`，
`is SliverMultiBoxAdaptorParentData` 永远为假。

修法：向上爬到 `parentData is SliverMultiBoxAdaptorParentData` 的那个 render object。

### 1.2 坑二：方向反了（这才是 1092 条报警的原因）

`ReaderResolve` 报警数据极其干净：

```
entry=19: fast=0.0        transform=-1187.1
entry=18: fast=1187.1     transform=-2374.2
entry=15: fast=4748.4     transform=-5935.5
```

`transform = -fast - extent`。量级完全正确、符号完全相反 —— 因为 strip 是
center-keyed 的**双 sliver**，pivot 之前那一个是**向上生长**的（`GrowthDirection.reverse`），
它的 `layoutOffset` 存的是 child 的**尾部**边缘，方向与屏幕 dy 相反。

修法：

```dart
final extent = node.size.height;
final along = parentData.layoutOffset! - sliver.constraints.scrollOffset;
return (
  sliver.constraints.growthDirection == GrowthDirection.forward
      ? along
      : -along - extent,
  extent,
);
```

4.38.1 的交叉校验机制在这里起了作用：虽然快路径全错，但每次都退回 transform 值，
**页码指示器没有错位**，只是性能没收益。校验值 2 px 阈值抓到了 1187 px 的偏差。

### 1.3 坑三：`Timer` 回调不能插入同步代码 —— `span` 永远是空

`uiWatchTimer` 是 `Timer.periodic(4ms)`。Dart 的事件循环不会在一个同步回调中间插入
另一个 Timer 回调：等 watchdog 终于跑起来时，正在执行的 `sync` 段**早已结束**，
`_span` 已经复位成 null。所以 108 条 `ReaderStall` 全是 `span=-`。

这是探针设计错误，不是代码错误。修法：`PerfProbe.sync` 在结束时**无条件**把
`_mark` 写成 `'名字!耗时ms'`，watchdog 报告「刚结束的那个段」而不是「当前段」：

```
ReaderStall ms=13 span=- mark=posSettle!12ms since=1 rss=412
```

`since=1` 表示这个段在 1 ms 前结束 —— 冻结几乎肯定就是它。

另外 `_sampleJitter` 也包进了 `PerfProbe.sync('sampleJitter')`：它只在 `probe=on` 时跑，
但它自己做 `getTransformTo` + 像素互相关，很可能就是 `probe=on` 下的一部分「停一下」。
包起来之后 A/B 就有了数字。

## 2. 这一版的内容

1. `_stripGeometryOf` 按 `growthDirection` 处理反向 sliver（见 1.2）。
2. `PerfProbe.sync` 结束即 mark（见 1.3）。
3. `sampleJitter` 进入 sync 段。
4. 其余（`overhead`/`slow`/`ReaderStall` 的输出格式、交叉校验、mark 点）沿用 4.38.1。

## 3. 这次实测用 `probe=off`

4.38.0 / 4.38.1 的数据都是 `probe=on` 抓的，而 `probe=on` 会额外跑：

- `_sampleJitter`：每帧 `getTransformTo` + `ReaderJitterProbe.sample` + `samplePixels`
  （像素互相关），以及 `ReaderJitter` / `ReaderKind` / `ReaderExtent` 日志；
- 更多 `Log` 行 → 更多 IO。

也就是说**前两版测到的「停一下」有一部分是探针自己造的**，而用户手上是 `probe=off`。
这一版记录时用 `probe=off`：

- `FrameTiming`（`ReaderFrames` 的 `missed`/`slow`/`overhead`）不受影响；
- `uiWatchTimer` / `ReaderStall` 不受影响；
- `_sampleJitter` 整段跳过，最接近真实手感。

## 4. 验收标准

1. `ReaderResolve` 条数 **= 0**（若非 0，日志里 `fast`/`transform` 两个数能直接看出
   是符号、常数还是 padding 的问题）。
2. `ReaderStall` 的 `mark` 不再是 `-` 或只有 `tex.arrive`/`cacheAround`，应出现
   `posSettle!Nms` / `sampleJitter!Nms`。
3. `overhead` 最大值应从 93~150 掉到个位数。
4. `slow` 里 `overhead>=10` 的条数应为 0。
5. `missed` 不会归零（A 类首次构建还在），但 100 ms 级长停顿应消失。

## 5. 待办

- **A 类 `build=9.5~13 ms`**（新页首次构建）依然存在，且 4.38.1 里中位数从 1 升到 9.5，
  说明它是当前 `slow` 的主体。它不在 `cmBuild`、不在 `imgBody`，成本在 sliver layout
  内构建 child + framework element 挂载。方向：减少每页的 InheritedWidget 依赖查找，
  或拆薄每页 widget 树。
- 若 `ReaderStall` 显示冻结发生在所有 sync 段之外且 `rss` 平稳，则它不在应用代码里
  （Dart VM / engine / 系统），需要转 `atrace` 或 SurfaceFlinger 视角。
