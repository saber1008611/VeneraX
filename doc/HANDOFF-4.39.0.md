# 4.39.0 — 「一翻页轻轻顿一下」：先证明它不在哪里，再修掉其中一处

用户定性：**「一翻页就轻轻顿一下」**（不是「窜一下」，不是长冻结）。
4.38.5 的数据：翻页帧 `build=9~13ms`，而 `cmBuild` / `entryBuild` / `imgBody` /
`posSettle` **四层全部 < 4ms**。差额归属不明，本版就是为它做的。

## 1. 结论先行

| 假设 | 实验 | 结果 |
|---|---|---|
| 页面 widget 树太重（provider、LayoutBuilder、ClipRect、Texture、Semantics） | `lean=on`：每页内容换成裸 `SizedBox`（保留高度） | **无变化**。`buildN6` 100 → 98，`build>=6` 22 → 26。11ms 一点没动 |
| 每页的 scaffold 全量 `setState`（工具栏/时钟/电量/进度） | `noscaf=on`：直接不重建 | **−18%**。`buildN6` 84 → 69，与本次正式修复同值 |
| 这些尖峰只是滚动噪声 | 静止 75s 对照（`phase=on`，不自动滚动） | **不是**。静止 4 次 / 10090 帧，滚动 84 次 / 14914 帧 —— 约 15 倍 |

所以：**不是页面的 widget 树贵，是翻页那一帧里有 ~8ms 不属于任何我们写的函数。**

## 2. 相位探针（失败，但留下结论）

`FrameTiming` 只说 UI 线程一共花了多久，不说花在构建 / 布局 / 绘制哪一段。为此加了
`_PhaseProbe`（`RenderProxyBox`，在 `performLayout` 里打点）＋ transient 回调打帧首、
post-frame 打帧尾。

- **能用的那一半**：Dart 侧墙钟 `uiMax=12ms` vs `FrameTiming` `buildMax=13ms`，
  两者吻合 ⇒ 这 11ms **真的是这个 isolate 花掉的**，不是引擎调度假象。
- **坏掉的那一半**：`maxB` / `maxL` / `maxT` 恒为 `-1`，即 `performLayout` 里的打点
  从未存活到 post-frame（渲染对象在树里、子节点确实布局过，所以只能是打点被帧首重置）。
  **已在代码里删掉并写明原因**，不要照着这个形状重加。

## 3. 本版改了什么（同构建 A/B）

翻页时 `_syncReaderLocation` 调 `_scheduleScaffoldUpdate()` → `readerScaffold.update()`
→ `_ReaderScaffoldState.setState`，把工具栏、时钟、电量、进度滑块、页码文字全部重建一次。
改成页码走 `ValueNotifier`：

- `_ReaderState._pageNotifier`（`late final`，从 `initState` 定下的页码起算），
  `setPage` 里更新；
- `buildPageInfoText()` 用 `ValueListenableBuilder` 只重建那一个叶子；
- `entry.page != reader.page` 分支不再调 `_scheduleScaffoldUpdate()`
  （换章分支保留，一章一次，无所谓）；
- `legacyPageChrome=on` 恢复旧行为，用于同一个 APK 内 A/B。

**4.39.0 同二进制，各 110s，autoscroll=25：**

| | frames | missed | buildN6 (/1000帧) | buildMax |
|---|---|---|---|---|
| 旧（`legacyPageChrome=on`） | 15046 | 179 (1.19%) | **84** (5.58) | 13 |
| 新（页码 notifier） | 15004 | 156 (1.04%) | **69** (4.60) | 25 |

`noscaf`（4.38.9，纯跳过）也是 69 / 4.58‰ —— 两次独立测量同值，**不是噪声**。
截图确认页码仍实时更新（`第12卷 : 64/192`）。

## 4. 还没解决的

11~12ms 的帧仍有 17~26 次 / 110s（先前的 84 已含这部分）。已排除：
页面内容、chrome 重建、`posSettle`、`cmBuild`、`imgBody`。

剩下的可能，按可能性排序：

1. **缩略图/纹理池在翻页时的一次同步交互**（`noprotect=on` 开关已就位，未跑）；
2. **sliver 插入/移除子节点的框架成本**（每页一个 GlobalKey + 一个 RepaintBoundary；
   `repaintBounds=off` 开关已就位，未跑）；
3. **Dart GC**：静止时也会出现（频率低 15 倍），翻页时分配量骤增；所有 span 都看不见它，
   这与「随机、与代码无关、`lean` 也压不掉」完全吻合。要证实得用 profile 构建 +
   Dart timeline，release 下拿不到 VM service。

## 5. 下一轮建议

先跑 `noprotect=on` 和 `repaintBounds=off` 这两个已经存在的开关（无需构建），
再用**同一二进制内 A/B**（像本版 `legacyPageChrome` 那样留开关）确认结论。
若两者都无效果，就走 profile 构建 + `dart:developer` timeline 直接取名，不再猜。

## 6. 探针现状

`probe=off` 默认全关。`PerfProbe.takeUi()` 把 `uiMax / over6 / frames` 打进
`ReaderFrames` 窗口行，`frames` 与 `FrameTiming` 的帧数一致就是采样钩子仍在工作的证明。
