# 4.37.0 — 采样相位对齐 + 页面进入视窗时的重绘范围

> 用户线索（本轮关键，且从一开始就说过）：
> **「上/下一页出现在视界的时候最容易抖动」**
> 之前 8 个版本有 3 个方向（调度 / 采样 / 崩溃），但都没有围绕「页进入视窗那一帧」做测量。

## 1. 之前漏掉的：探针一直在跑

`ReaderMotionTrace._enabled` 的 flag 默认值是 **`true`**：

```dart
bool get _enabled => ReaderJitterProbe.flag('motion', fallback: true);   // 旧
```

`jitter_flags.txt` 里写 `probe=off` 时，`_flags` 只有 `probe=off` 一行，
`flag('motion', fallback: true)` 找不到 `motion=` → **返回 true → 探针照跑**。

而它每帧做的事是：遍历 `rawImageStates` 里每个已布局页、`findRenderObject()` +
`localToGlobal()`、再建一个 `Map<String,double>`。10~20 个 `RenderBox`、
每帧一次堆分配，跑在 UI 线程上——那正是 144 Hz 下 6.9 ms 预算里最不该有开销的地方。

**4.37.0：`fallback: false`，且 `_scheduleMotionTrace` 在关闭时直接不续期。**
`ReaderKind` 早已受 `probe` 控制；`motion` 是那个漏网的。

影响：过去若干轮「带探针」的帧时间数据全部偏高，不可作为基线。

## 2. 滚动偏移从未对齐物理像素 → 整幅画面 2.9 Hz 呼吸

`_PixelSnappedScrollPosition.setPixels` 在运动中**原样透传**（4.33.0 起）。
注释里的理由是「量化会把连续运动切成 0/1，产生一像素嗡嗡声」。

这个理由只在**慢速**成立。25 档自动滚动是：

```
5.6 逻辑 px/帧 × 2.325 = 13.02 物理 px/帧
```

目标位置的小数部分是 **0.02**，每帧采样相位前进 0.02 圈 → **50 帧走完一圈 = 2.9 Hz**。
GPU 的双线性插值权重就是那个小数部分，于是整幅页面的锐度以 2.9 Hz 在「最清晰 ↔ 轻微模糊」
之间往复。2.9 Hz 正好在人眼最敏感的频段。

15 档：`1.45 × 2.325 = 3.37 物理 px/帧`，小数部分 0.37 → 相位 2.7 帧一圈 = **53 Hz**，
高于闪烁敏感区 → 看起来正常。**这就是「15 档不明显、25 档明显」的定量解释。**

改动：`minSnapPhysical = 1.5`（物理 px/帧）为界。
- 位移 ≥ 1.5 物理 px：吸附到设备像素网格（绝对值取整，不累积误差）。
- 位移 < 1.5：仍然透传，因为此时相位每帧转过半圈以上，混叠后不可见，而吸附会把
  平滑滑动切成台阶。

`autoScrollStep` 同步改为「快时返回整数物理像素 + carry、慢时原样」，
保证恒定速度下每帧步长相等（13 而不是 13/14 交替）。

页间距 `readerPageSpacing` 也 snap：它是任意值，累积进下方每一页的原点。

## 3. 纹理按 `texturePixels / dpr` 绘制，而不是拉伸到行框

4.36.0 已经让 native 解码放大到物理宽度（纹理 1839×2919）。但绘制侧仍是
`Center` + `AspectRatio(pinnedRatio)`：

- `pinnedRatio` 来自 `resolveLayout` 的 8% 容差锁，可能是**邻页**的比例；
- `Center` 的 letterbox 偏移是 `(boxH - contentH)/2`，一个纯小数；
- 行框宽 1840 物理而纹理 1839 → 填满 = 缩放 1.00054。

**缩放不是固定相位**：它让采样坐标随距离线性漂移，13 px/帧 时相位每帧前进
`13 × 0.00054 ≈ 0.007`，**0.9 s 一圈**——比原来的 2.9 Hz 更慢，因此更显眼。

改动：`SizedBox(width: texW, height: texH)`，`texW/H = texture.width/height / dpr`。
设备像素 ↔ texel 恒等映射，滚动就是整数像素平移，采样器原样返回。

保护：`|boxH - texH| × dpr ≥ 1.5` 时退回 letterbox——锁来自邻页时行框会高几个像素，
1:1 绘制会在页上下露出背景条，那就是一条**新的接缝**，而接缝正是用户指的抖动点。

## 4. 每页一个 RepaintBoundary（默认开）

4.31.x 关掉它的理由：raster cache 用**吸附后**的平移画回缓存图，两页原点相差一个
（带小数的）页高 → 吸附到不同偏移 → 接缝相对邻居移动 1 px。

4.37.0 之后行高、页距、滚动偏移、纹理绘制矩形**全部是整数设备像素**，
邻页吸附结果相同，那个理由消失。剩下的收益正对症状：
**新页进入视窗时只重绘它自己，而不是弄脏视口唯一的那个图层、让所有可见页重画。**

`repaintBounds=off` 可 A/B。

## 5. 新探针：逐页残差

`anchor` 只跟一页，且那一页被下一张取代时**比较就断了**——恰好是页到达的那一帧。

新增 `_visiblePageYs()` → `ReaderMotion.onFrame(pages:)`，对每个页独立算
`(y_now - y_prev) + Δoffset`，任何非零都是「布局动了 offset 没动」。

输出：`pagejump frames=<跳的页次>/<样本> max=<px> worst=<px> at=<ms> page=<key>`

## 6. 实测（本书第 09 卷，autoscroll=25，600 帧窗口）

| 指标 | 值 |
|---|---|
| `anchor` 位置跳 | **jumps=0 / 596** |
| `pagetjump` | 600/6322，**假阳性**（过滤 ±4 屏，含 cacheExtent 内未 layout 的页） |
| `ReaderExtent` | 39 次/4 s，全部 `pix X->X`（增量构建，未校正位置） |
| 纹理/预览 | tex 21、prev 5、lost 13；**屏上换图 4 次** |
| 慢帧 | 14/600（**带探针污染**，不可用） |
| 慢帧位置 | `page=71..76`，`build=9~10 ms`，`overhead` 最高 25 ms |

`build=9~10 ms` 集中在**新页首次出现**的页号上，且超标（预算 6.9 ms）——
这与用户「换页瞬间触控能感到一格一格的顿」吻合。但 `overhead=25 ms` 那几条
几乎确定是本轮之前仍在运行的探针日志，需要用干净构建重测。

## 7. 干净构建后的复测（`probe=off`，motion 默认已关）

160 秒，同书同档（autoscroll=25）：

| 指标 | 结果 |
|---|---|
| `phase step` | **0.0000**，`cycleHz=0.00` —— 采样相位恒定，2.9 Hz 呼吸消失 |
| `pagejump` | **0/1228、0/1236…**（每一窗都是 0/约 1220）—— 视口内所有页，含正在进入的页，残差全零 |
| `anchor` | `jumps=0 / 596`，`maxD=11.2px`（= 2 帧合并的正常位移） |
| 帧窗口 | `p50=2 p90=3 p99=8 build90=1 raster90=2 janky=0 missed=2` |
| 慢帧 | 38 / 130 s，全部集中在「新页首次构建」那一帧 |

### 12 ms 的定位（未解决，下一轮）

加了 `PerfProbe.hit('entry'|'img'|'raw')` 与 `PerfProbe.sync('imgBody')`，慢帧行现在会带
`entry=…,img=…,raw=… imgBody:Xms/Y`。

结论出乎意料：

- `entry=1, img=1, raw=1` 也能 `build=12 ms`；
- **`imgBody` 一次都没有出现**（threshold 4 ms）→ `_buildImageEntryBody` 整体 < 4 ms。

所以那 12 ms **不在页面构建里**，剩下的候选只有三处：
`RenderViewport` 因 extent 变化重新布局、layer tree 提交（新页新 layer）、
`Semantics` 节点更新（仅在无障碍启用时才有成本）。

对照：4.36.2 关闭 `addRepaintBoundaries` 时同样是 13 ms，所以 **RepaintBoundary 不是原因**，
这个峰值从 4.33.x 就在。

## 8. 待验证 / 下一步

1. **干净构建重测**：`probe=off`（现在真的是全关），
   用 `ReaderFrames`（它由 timings callback 驱动，开销极低）取慢帧基线。
2. 12 ms 峰值（见上一节）：先做 `probe` 之外的 A/B ——
   `repaintBounds=off` 已排除；下一个是「滚动时临时 `excludeFromSemantics`」，
   前提是确认设备上 `semanticsEnabled == true`。
3. `_rawLayerCache` 上限 64，滚动中 `clear()` 会整批丢弃 → 页重新走
   provider→preview→texture。若日志里出现成批的 `ReaderKind prev`，改 LRU。

### 本轮顺带收窄的一项

`_effectiveBuildScreens` 的上限从 `requested`（默认 4 屏）改为 3 屏。
`SliverList` 在 `cacheExtent` 内一次性布局全部子项，4 屏 ≈ 4.6 页。
这一项只影响 widget 树规模，网络预取与纹理准备由 `_cacheAround` 独立驱动，
不受影响。

## 8. A/B 开关

| flag | 默认 | 作用 |
|---|---|---|
| `pxsnap=off` | on | 关闭滚动偏移吸附（回 4.36.2 的运动透传） |
| `texalign=off` | on | 纹理退回 `Center`+`AspectRatio` 绘制 |
| `repaintBounds=off` | on | 退回视口单图层 |
| `motion=on` | **off** | 逐帧运动探针（本轮起默认关闭） |
| `probe=on` | off | 几何/换图探针 |
