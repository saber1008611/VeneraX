# 4.33.0 — 停止修位置，改为同时测「位移」和「内容」

## 先承认一件事

第 6 轮（4.32.0）的位移数据其实已经近乎完美：

| 指标 | 4.31.9 | 4.32.0 |
|---|---|---|
| `d = 0` 的帧 | 12 / 391 | 3 / 391 |
| 最常见的每帧位移 | 分散 6/8/10/12 物理 px | 306/392 帧完全相同（16 物理 px） |
| 帧耗时 p99 | 6~10 ms | 3 ms |
| missed frame | 1~2 | 0 |

**位移时序已经均匀到这个程度，用户仍然说「还抖」。**

那么前六轮反复测的「滚动位置」就不是用户描述的那件事。位置可以永远正确、
总量永远正确、每帧分配也均匀，画面依然会「抖」——只要**画面内容本身在
可见的时候换了一次**。

页在自己的框里换内容（900 px 预览 → 1840 px 纹理、纹理被池回收退回预览）
时，框架矩形一动不动，所以 `geom / INROW / SIZE / CONTENT / PIXEL / VIEW`
六个探针全部读 0。它们是**结构性看不见**这件事的。这就是六轮空转的原因。

历史记录里其实已经有这条线索，只是当时没被当成主线：

> 24 个页条目里有 9 个在「snap 到纹理」之前表现为 900 px 预览或 spinner

而且它出现的位置正好是「页进出视窗」，因为纹理准备是**跟着保护集走**的，
保护集上限是 `poolSizeLimit - 2 = 4` 页，视窗内通常就占 2~3 页 —— 提前量
只有一页多一点。

## 本轮改动

### 1. `setPixels` 运动中不再量化到整物理像素（次要，但是对的）

`_PixelSnappedScrollPosition.setPixels` 原来**每一次**位置更新都 round 到整
设备像素。144 Hz 下慢速拖动每帧约 0.3 逻辑 px（0.7 物理 px），量化后变成
0 / 1 / 0 / 1，即刷新率级别的 1 px 颤动。它不会让位置出错（反而让像素带
对齐得更好，所以探针很满意），只会让运动变得一顿一顿。

现在：

* 拖动 / 惯性中 —— 浮点位置原样透传；
* `goIdle()` 时 —— `_settleOnPixelGrid()` 对齐一次，位移最多半个物理像素
  （0.2 逻辑 px），肉眼不可见。

对齐本身的目的（页缝共用同一相位、不闪）保住了，量化不再进入运动过程。

开关：`snapMoving=on` 恢复旧行为（运动中也量化），用于 A/B。

### 2. `ReaderMotionTrace` —— 逐帧位移，零探针开销

`lib/foundation/reader_jitter_probe.dart` 末尾新增。它只做一件事：每帧记
`(dt, d, 墙钟时间)`，滑动结束后输出一段摘要 + 四个最差的速度断点。

* 不遍历 render box，不改变它测的帧；
* 用 `addPostFrameCallback` 自续期，不强制出帧（静止时零成本），
  `unmount` 后自断，不会吊住阅读器状态；
* 日志形如：

```
ReaderMotion frames=412 meanAbsD=18.42 dtAvg=6.94ms dtMax=20.8ms still=3 longGaps=11 bursts=9
ReaderMotion break i=184 t=1763953210456 dv=-5120px/s [dt=6.9 d=0.0][dt=6.9 d=0.0][dt=20.8 d=-39.1][dt=6.9 d=-18.0][dt=6.9 d=-20.0]
```

开关：`motion=off`。

### 3. `ReaderKind` —— 页内容换 kind 的时刻 + 是否在屏幕上

`raw_page_image.dart` 在三个地方各写一行（低频，只在真的换的时候）：

| kind | 含义 |
|---|---|
| `prev` | 预览图就绪（带解码尺寸） |
| `tex` | 纹理就绪（带 textureId 与尺寸） |
| `lost` | 纹理被池回收，退回预览/占位 |

每行都带 `onScreen=true/false` 和墙钟毫秒。`onScreen=false` 的切换是免费的；
`onScreen=true` 的切换就是「画面在没动的时候变了一次」。

开关：`kind=off`。

## 怎么判读（拿到日志后照这个判）

```
adb pull /sdcard/Android/data/io.github.kyosee.venera/files/logs.txt
```

1. **`ReaderMotion break` 的 `t` 与某条 `tex/prev/lost ... onScreen=true` 的
   `t` 相差 < 50 ms** → 抖动是**内容替换**造成的。修法在纹理预取（让切换
   发生在视窗外），不在滚动。
2. **break 的 `t` 对不上任何 kind 切换** → 抖动是**时序**造成的，接着看
   `bursts` / `longGaps`：
   * `longGaps` 多 → 有帧真的超时，回到渲染耗时；
   * `still` 多而 `bursts` 也多 → 触摸样本批量投递，`_gain` 继续调（0.3 / 0.5）。
3. **完全没有 break，`meanAbsD` 也正常** → 位移这条线彻底干净，抖动只在
   内容；直接跳 1 的修法。

## 下一步候选（按判读结果选）

* **内容跳变**：把纹理预取与保护集解耦，允许「滚动方向上、视窗外 2~3 页」
  在有空槽时提前 `prepare`（目前 `_prepare()` 第一句就是
  `!_pool.isProtected(key) → return`，这就是提前量只有一页的原因）。
* **内容跳变（快速方案）**：`previewFull=on` 让预览按物理宽解码，切换时只剩
  锐度差、没有尺寸差，先在设备上验证是不是这条线（无需重装）。
* **时序**：`_gain` 0.3 / 0.5 现场 A/B。

## 本轮已验证（构建即生效，无需 flag）

* 静态分析无 issue。
* `snapMoving` 默认 off，`even` 默认 on，`smooth` 默认 off，`probe` 默认 off，
  `motion` / `kind` 默认 on。

## 清理清单（交付前）

- `ReaderMotionTrace` 整段 + `_traceMotion` / `_scheduleMotionTrace` 调用点。
- `_noteKind` / `_isOnScreen` 三处调用。
- `ReaderJitterProbe` 与 `jitter_flags.txt` 读取。
- **保留**：`_settleOnPixelGrid`（静止对齐）、`applyUserOffset` 的 carry 重分配
  （`_gain` 0.4）、`snapToPhysicalPixels`、纹理池 6 槽。
- 关掉全部 flag 后 `logs.txt` 不应再有 `ReaderMotion` / `ReaderKind` 行。
