# 4.33.1 — 实测定位：真正的问题是纹理在页可见后才就绪

## 这轮的测量结果（不再靠猜）

4.33.0 带了两台记录仪：`ReaderMotion`（逐帧位移）和 `ReaderKind`（页内容换 kind
的时刻 + 当时是否在屏幕内）。用户滑了两遍，一遍 `even=on`、一遍 `even=off`。

### 位移这条线：基本干净，而且 carry 没起作用

| 配置 | 帧数 | dtAvg | longGaps（dt>12ms） | `d=0` 帧占比 |
|---|---|---|---|---|
| `even=on`（carry 开） | 1218 / 1095 / 1378 / 440 / 476 / 295 / 186 / 23 | 6.97~7.14 ms | 6/1218、6/1095、7/1378 | **4.3 %** |
| `even=off`（carry 关） | 57 | 7.06 ms | 1/57 | **3.5 %** |

* `dtAvg = 6.97 ms` = 144 Hz 满帧，`dtMax` 偶发 13.9 / 20.8 / 48.6 ms；
* **`even=off` 之后 `X → 0 → 3X` 的形状照旧出现**：
  `23.0 → 23.0 → 17.6 → 0.0 → 29.7 → 29.5 → 29.0`
* 4 个 break 窗口里 4 个含 `d=0`，`even=on` 是 27/32。

**结论一：carry 重分配不是 `d=0` 的原因，也没有带来可测的收益。**
`d=0` 是触摸采样与 144 Hz 帧不对齐时必然出现的一帧空档（240 Hz 报点 / 144 Hz
帧 = 每帧 1.67 个），这个量级的东西用户描述不成「每次页进出视窗都抖」。

（`even` 默认值这轮**没有动**，仍是 on。它没有收益但有约 17 ms 跟随距离，等抖动
主线收完再决定去留。）

### 内容这条线：一次不落地命中

`ReaderKind` 记录了 91 次内容切换，其中 17 次发生在页**已经可见**的时候。按类型：

| 事件 | 次数 | 其中 `onScreen=true` |
|---|---|---|
| `prev`（900 px 预览就绪） | 36 | 2 |
| `tex`（全分辨率纹理就绪） | 35 | **15** |
| `lost`（纹理被池回收） | 20 | 0 |

形状非常清楚：

* 预览**在屏幕外**就准备好了（`onScreen=false`）—— 因为 `RawPageImage` 在
  `didChangeDependencies` 就无条件解预览；
* 纹理却**要等到页已经在屏幕上**才就绪 —— 一次不落，15 次全中。

第二次测试（新章节，`even=off`）复现了同样的形状：6 次 `tex` 全部
`onScreen=true`。

## 为什么会这样

`RawPageImage._prepare()` 的第一句是：

```dart
if (... || !_pool.isProtected(widget.provider.key)) return;
```

而保护集上限是 `poolSizeLimit - 2 = 4` 页。视窗内通常就占 2~3 页，剩下 1~2 页
给「阅读线前方」，所以**任何一页拿到纹理的最早时刻，是它已经被保护的时候，
也就是它已经在屏幕上（或紧贴屏幕边缘）的时候**。

池有 6 个槽，留了 2 个空槽给「构建超前」，但**没有任何 Dart 侧代码会去用这 2 个
槽** —— `_prepare` 的门槛是 `isProtected`，而那 2 个槽对应的页永远不是
protected。于是这 2 个槽白白空着，每一页都必然经历一次
「900 px 预览 → 1840 px 纹理」的可见替换。

这个替换：
* 页面框一动都不动 → `geom / INROW / SIZE / CONTENT / PIXEL / VIEW` 六个探针
  全部读 0（这就是前六轮空转的原因）；
* 但画面在变化 → 用户看到的就是「页进出视窗那一下抖」；
* 而且发生在页接缝附近时最明显，因为那里是整屏最长的强对比边。

## 修法（4.33.1）

### 1. 把「想要」和「保护」拆开

`ReaderRawTexturePool` 新增 `_wantedKeys`（`setWantedKeys` / `isWanted`）：

* **protected** —— 不可回收，保证手指底下的页永不掉回预览；
* **wanted** —— 可以随时被回收，含义只有「现在就开始上传，等它滚进来时已经是
  清晰的」。

`RawPageImage._prepare()` / `_onPoolChanged()` 的门槛从 `isProtected` 改成
`isWanted`。保护集仍然是 4 页，**多出来的 2 个 wanted 页正好占用那 2 个原本空着
的槽**，纹理池总量不变（不会多占显存）。

### 2. 预取按滚动方向加权

`_protectRawTexturesAround` 的候选页从「可见 + 阅读线前后各 1」扩展为
「可见 + **前进方向 3 页** + 后退方向 1 页」，排序：

1. 屏幕上的一律优先；
2. 其次是**阅读线前进方向**的页（手指要去的地方）；
3. 最后才是身后的页。

方向来自 `_scrollDirection`（`onScroll` 里按 >0.5 逻辑 px 的位移更新，带 `reverse`
换算）。方向也进了脏检查，所以掉头时会立刻重算。

效果：一页在**进入视窗前 2~3 页**就开始上传纹理，等它滚到屏幕边缘时纹理已经在池
里，`preview → texture` 的替换发生在视窗之外，不可见。

## 怎么验证这次修好了

同一个记录仪，装 4.33.1 后正常滑几次，然后看：

```
adb shell "grep -A1 'ReaderKind' /sdcard/Android/data/io.github.kyosee.venera/files/logs.txt" | grep -c 'onScreen=true'
```

* **`tex ... onScreen=true` 应该降到接近 0**（剩下的可能是快速甩动时确实追不上）；
* `prev ... onScreen=true` 也可能升至接近 0（预览也在屏外就绪）；
* `ReaderMotion` 的 `d=0` 占比不应变化（它本来就不是这条线）。

## 若修完还抖

那就是「纹理已经就绪、页面框也没动、但画面仍在变」的第三种情况。下一步查：

* `Texture` 的 `textureId` 在滚动中是否被重新分配（同 key 换 id = 同一页换了一张
  纹理，内容可能不同）；
* `lost → tex` 的快速往返（池回收又重建），看 `ReaderKind` 里同一个 pageKey 的
  事件序列；
* `AspectRatio(texW/texH)` 在行高被 `snapToPhysicalPixels` 取整后，两页的左右
  letterbox 相位是否不同（差异会让页内容在框内左右移动，但 `INROW` 只测了纵向）。

## 清理清单

* `ReaderMotionTrace` + `_traceMotion` / `_scheduleMotionTrace`。
* `_noteKind` / `_isOnScreen`（`raw_page_image.dart`）。
* `ReaderJitterProbe` 全文件、`jitter_flags.txt` 读取、`snapMoving` / `even` / `kind` / `motion` 开关。
* **保留**：`_settleOnPixelGrid`、`setWantedKeys` / `isWanted`、方向加权排序、纹理池 6 槽。
