# VeneraX 4.31.9 — 连续阅读器"整幅画面窜一下"

## 0. 交付状态

- 版本 `4.31.9+754`，arm64 release，已装到测试平板。
- 真机停在第 12 卷 138/192，探针关闭（生产配置），可直接试。
- 代码**未提交、未推送**。

## 1. 先纠正上一轮的测量空白

前几轮所有结论都来自 `4.31.6`，`4.31.7` 从未被测量过。这轮补上，用同一套 `adb input swipe`
（3 组往返，2100px / 1050ms）：

| 4.31.7（probe=on） | 结果 |
|---|---|
| `geom`（内容位移 − 滚动增量） | **0**（1686 帧） |
| `INROW`（图片在行框内移动） | **0** |
| `SIZE`（图片内容矩形变化） | **0** |
| `CONTENT`（像素级：同位是否同图） | `mismatch=0` |
| `frac`（滚动偏移的物理像素小数部分） | `fracWorst=0.000` |
| `janky / p99` | 0 / ≤11 ms |

**结论：Dart 侧的坐标、内容、采样相位全部干净。** 用户描述的"整幅画面上下窜一下"不是布局位移，
所以所有几何探针读 0 是对的，不是探针坏了。

## 2. 唯一还脏的量：每帧位移被量化

逐窗口统计（用户真手指 vs adb 注入，同一份代码）：

| 输入源 | dP50 | dP90 | dMax | `dtP50` | `speedCV` |
|---|---|---|---|---|---|
| **用户手指** | 6.45 | 12.47 | 20.22 | 6.94 ms | **0.3 ~ 0.8** |
| adb 注入 | 6.02 | 6.02 | 7.74 | 6.94 ms | **0.11 ~ 0.13** |

`6.45 / 12.47 / 20.22` 恰好是 **1× / 2× / 3×** 同一个基础步长，而帧间隔稳在 6.94 ms（144 Hz）。

即：**帧是稳的，每帧走的距离是 1/2/3 个"一帧量"的整数倍。**

机制：触摸控制器约 120 Hz 报点，帧 144 Hz。Flutter 在每帧开始把所有已到达的 pointer 事件一次派发，
于是一帧消化 1 个报点、下一帧消化 2 个 —— 位移 6 px 然后 13 px。每一帧都画在完全正确的位置
（所以几何探针全 0），但**速度在两倍之间反复跳**，眼睛读成"被推了一下，然后拖着走"。

## 3. 为什么不用 Flutter 自带的 `resamplingEnabled`

它就是为这个问题写的，但这块屏上用不了：

- `samplingOffset = -38 ms`（硬编码）
- `_samplingInterval = 16667 µs`（硬编码 60 Hz），且重采样跑在自己的定时器上，**不跟帧**

在 144 Hz 屏上它把位置重采到 60 Hz 网格上，帧永远落不到格点。实测（同一 APK，只翻这一个开关）：

| | 采样帧 | `geom` 残差帧 | 最大残差 |
|---|---|---|---|
| `resamplingEnabled = true` | 4602 | **948** | 77.85 px |
| `resamplingEnabled = false` | 6881 | **0** | 0.00 px |

已改为显式 `false`（`continuous_mode.dart` `initState` 附近），并写明原因。

## 4. 修法：`_SmoothScrollShift`

新增组件（`continuous_mode.dart` 文件末尾，顶层类），包在滚动视图外层：

1. **按帧时间积分速度**，而不是按事件批次推进：
   `v += (Δ/dt − v) × 0.35` → `smooth += v·dt + (pixels − smooth) × 0.12`
2. 把 `smooth − pixels` 作为 `Transform.translate` 的绘制偏移 —— 布局、extent、命中测试都不动。
3. 偏移**对齐到整数物理像素**（`(shift·dpr).round()/dpr`）。分数偏移会让整幅画面重采样，
   而重采样正是 `_PixelSnappedScrollPosition` 和 `snapToPhysicalPixels` 存在的理由。
4. 滚动视图改为 `clipBehavior: Clip.none`，在外层 `ClipRect` 裁剪。这样平移几像素露出的是
   reader 本来就在画的背景色，不需要放大 viewport（放大 viewport 会改变可见范围 / 缓存 / 居中位置）。
5. 大跳（>200 px，换章 / 点击翻页 / 边缘吸附）直接跟随，不做缓动。
6. `Ticker` 静止 12 帧后 `muted`，不常驻渲染。

回退开关：`jitter_flags.txt` 里写 `smooth=off` 即可整体绕过（默认 `true`）。

## 5. 需要验证

- 页缝上来回缓滑：还有没有"窜一下"。
- 顶部/底部**不应**出现纯色条带（`Clip.none` + `ClipRect` 的作用，冒烟截图已确认）。
- 快速 fling 时是否有"跟手变慢"（`_velocityGain = 0.35` 的代价，约 1 帧滞后）。
- 若更糟：`smooth=off` 立即回到 4.31.7 行为，用来判定这条链路是否就是真因。

## 6. 清理清单（验收后）

- 删 `_SmoothScrollShift` + `_SmoothScrollShiftState` + `_photoViewHost` 里的包裹
- `CustomScrollView` 的 `clipBehavior: Clip.none` 还原（或保留，需确认不影响其他裁剪）
- `ReaderJitterProbe` 全部调用点 / `perf_probe.dart` / `jitter_flags.txt` 机制
