# VeneraX 4.38.5 — 「停一下」的三层归因与实测收敛

> 起点：用户 4.38.0 之后的反馈是「没有规律，随机」「app 现在现状是'停一下'」。
> 这一轮（4.38.1 → 4.38.5）把「停一下」拆成三层，逐层定位，其中两层已修或已量化，
> 第三层确认是 framework 成本，不是代码缺陷。

## 1. 最终结论：三层

| 层 | 现象 | 实测归属 | 状态 |
|---|---|---|---|
| L1 `posSettle` 全量扫描 | `overhead` 10~150 ms | 渲染盒 `localToGlobal` 祖先链矩阵 | **已修**（0 次超 4 ms） |
| L2 帧外 stop-the-world | `overhead` 30~57 ms，约 75 s 一次 | `readAsBytes` 拿到 1 MB 后触发的堆事件（`peak 304 > rss 252`，`img` 缓存只有 20 MB） | 已降到 1~2 次/150 s，未根除 |
| L3 新页首次构建 | `build=9~13 ms`，**每次翻页** | framework 的 element mount / layout / layer 记录 | 确认非代码缺陷，未优化 |

L3 才是用户描述的「上/下一页出现在视界的时候最容易抖动」——它每次都发生（56 个 slow 帧里
23 个 `build>=10`）。

## 2. 数据（全部 `probe=off`，除 4.38.0）

| 版本 | 时长 | frames | missed | slow | build 中位 | overhead max | 长冻结 >20 ms |
|---|---|---|---|---|---|---|---|
| 4.38.0 | 137 s | 19624 | 1.33% | 59 | — | 150 | 4 |
| 4.38.2 | 165 s | 23621 | 1.27% | 51 | 1 | 117 | 3 |
| 4.38.3 | 150 s | 22927 | 1.10% | 58 | 10 | 148 | 4 |
| 4.38.4 | 155 s | 23658 | 1.12% | 57 | 10 | 55 | 1 |
| 4.38.5 | 150 s | 23671 | **1.11%** | 56 | 9 | **51** | 2 |

`missed` 1.33% → 1.11%；`overhead` 峰值 150 → 51 ms。

## 3. 已修：`posSettle` 的渲染盒扫描（L1）

`_onScrollPositionSettled` 每帧在 postFrameCallback 里跑，fallback 会逐页 `localToGlobal`
（祖先链矩阵乘法，注释实测 204 页 114~151 ms）。改成读 layout pass 自己的数字：

```dart
final along = parentData.layoutOffset! - sliver.constraints.scrollOffset;
return (
  sliver.constraints.growthDirection == GrowthDirection.forward
      ? along
      : -along - extent,
  extent,
);
```

两个必须踩过才知道的坑（都踩过）：

1. **GlobalKey 解析出的 box 不是 sliver 的 child** —— delegate 会给每项包
   `RepaintBoundary`，KeyedSubtree 在它里面，`itemBox.parentData` 是普通
   `BoxParentData`。必须向上爬到带 `layoutOffset` 的那个 render object。
2. **center-keyed 的半个 strip 是反向生长** —— 4.38.1 实测 `fast=4748.4` 对
   `transform=-5935.5`，量级对、符号反，1092 次报警。反向 sliver 的 `layoutOffset`
   存的是 child 的**尾部**，故取反并减一个 extent。

校验机制（每次 settle 前 4 次 `extentOf` 用两种方法对比，偏差 >2 px 就用旧值）保住了
正确性：4.38.1 虽然快路径全错，页码指示器没有错位。4.38.2 起 `ReaderResolve` = 0。

## 4. 探针本身的三个缺陷（都修了，否则数据是假的）

1. **`Timer` 不能插入同步代码** —— watchdog 跑起来时 `_span` 早已复位，4.38.1 的
   108 条 `ReaderStall` 全是 `span=-`。修法：`sync` 结束时无条件写入环形缓冲。
2. **只记「最后一个 mark」没用** —— `sampleJitter` 每帧都是最后一个动作，把前面全盖住；
   4.38.2 的三条长冻结都显示 `mark=sampleJitter since≈冻结时长`，看着像答案其实是巧合。
   修法：环形缓冲保留最近 5 个检查点，各带「距今 ms」。
3. **4 ms tick 的 11 ms gap 是噪声** —— 一个 4 ms tick 落在 6.94 ms 帧的两侧就跨 11 ms，
   什么都没阻塞。4.38.2 的 96 条 stall 里 93 条是这种。修法：>20 ms 才输出日志。

## 5. L2 的证据链（未根除）

```
ReaderStall ms=58  recent=io.lookup(65),io.lookup(64),posSettle!0ms(59),
                   sampleJitter!0ms(59),io.read(57)
        rss=253 peak=284 img=20MB/5 phase=idle scheduled=true transient=5
```

- 冻结紧接 `io.read`（`cache.readAsBytes()` 返回 1 MB `Uint8List`）之后开始；
- `peak 284 > rss 253` 而 `img` 缓存只有 20 MB → 堆曾冲高又回落，是堆事件的形状；
- `phase=idle`、`build=1ms` → 冻结不在任何帧阶段内；
- 333 次读图 × 平均 0.86 MB = **285 MB / 165 s** 的临时字节分配。

方向（未做）：网络与磁盘的字节尽量不驻留 Dart 堆 —— 下载直接 `pipe` 到文件，
预览解码改走原生小尺寸纹理。都是几十行的中等改动，需要单独一轮验证。

## 6. L3：9 ms 在 framework 里，不在我们的代码里

四层探针全部 < 4 ms（`cmBuild`、`imgBody`、`entryBuild`、`posSettle`），而
`buildDuration` = 9~13 ms。差额是 `SliverChildBuilderDelegate` 的包装
（RepaintBoundary / IndexedSemantics / KeepAlive）+ element inflate/mount + render
object 创建与 layout + layer 记录。

要降它只能减少每页的 element/render 数量（拆薄 widget 树），属于重构，未做。

## 7. 相关改动清单（4.38.1 → 4.38.5）

- `lib/pages/reader/continuous_mode.dart`
  - `extentOf` 快路径 + `_stripGeometryOf`（按 growthDirection 处理反向 sliver）
  - 交叉校验（前 4 次/每次 settle，偏差 >2 px 记 `ReaderResolve` 并让旧值胜出）
  - `_buildImageEntry` 包 `PerfProbe.sync('entryBuild')`
  - `_sampleJitter` 包 `PerfProbe.sync('sampleJitter')`
  - `_cacheAround` 入口 `PerfProbe.mark('cacheAround')`
- `lib/foundation/perf_probe.dart`：环形缓冲 `_recent`(5) + `nowDoing()`，`sync` 结束无条件入环
- `lib/pages/reader/reader.dart`
  - stall >20 ms 才输出，行内带 `rss/peak/img/phase/scheduled/transient`
  - `slow` 行追加 `doing=`
- `lib/network/images.dart`：`io.lookup` / `io.read` 两个 checkpoint
- `lib/foundation/cache_manager.dart`：`cache.write` checkpoint
- `lib/pages/reader/raw_page_image.dart`：`tex.arrive` checkpoint

## 8. 下一轮可选（按性价比）

1. **L3 拆树**：把每页的 `_PageUpgradeWatcher` / `LayoutBuilder` / 多层 Padding 合并，
   目标把每页 element 数减 30%。收益直接作用在「翻页时最容易抖」这个主诉上。
2. **L2 去堆**：下载流式落盘 + 预览走原生小纹理。能消掉约 75 s 一次的长冻结。
3. 观察 `transientCallbackCount=6~11`：Ticker 数量偏高，可查是否有忘了 dispose 的动画。
