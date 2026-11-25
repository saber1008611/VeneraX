# 4.38.0 — 「随机抖」= 掉帧，不是位置

> 用户反馈：**「没有规律，随机」**。
> 前 9 轮追的是位置、相位、崩溃、布局，全都是"有规律"的东西。随机的东西只能从
> 帧时序里找，所以这一轮先把设备日志当数据算了一遍。

## 1. 从设备日志算出来的第一个定量事实

`build/app-4370d.txt`（4.37.0，`probe=off,motion=off,autoscroll=25`，本书第 09 卷）：

```
frames=20064  missed=249 (1.24%)  janky=11      窗口 140 个，中位间隔 1.006 s
```

**1.24% 的帧掉 vsync，也就是约 1.8 次/秒，随机分布。** 窗口间隔中位数 1.006 s，
`frames` 中位数 145 —— 没有长冻结（最大间隔 1.11 s，且那一窗仍有 144 帧）。

这就是「没有规律」的来源：不是某处几何在动，是**帧的到达时刻**在动。

而自动滚动是**按时间**驱动的：

```dart
step = speed * seconds        // seconds = 距上一帧的真实时间
```

一帧迟到一个 vsync，`seconds` 就是两倍 → 这一帧走两步。25 档是
`5.6 × 2.325 = 13.02` 物理 px，于是：

| | 画面 |
|---|---|
| 正常帧 | 13 px |
| 迟到一帧 | **26 px，一帧内** |
| `overhead=100 ms` 那种（90 s 里 2 次） | 10 步压成 1 步，~130 px |

位置全部"正确"，所以 `anchor jumps=0`、`pagejump 0/1228`、`phase step=0.0000` 全是零。
**眼睛看到的速度却在一帧内翻倍**——一个 13 px 的瞬移在连续匀速滑动里极其显眼，
而它每秒发生接近两次，随机。

## 2. 第二个定量事实：屏上换图 10 次 / 90 s

同一份日志里 `ReaderKind` 139 条（`tex` 91 / `lost` 30 / `prev` 18），其中
`onScreen=true` 的 **10 条**（前 4 条在开卷第一秒，是冷启动噪声）：

```
17:13:53.053 tex  id=6   onScreen=true
17:13:56.794 tex  id=8   onScreen=true
17:14:03.648 tex  id=12  onScreen=true
17:14:08.962 tex  id=15  onScreen=true
17:14:14.260 tex  id=18  onScreen=true
17:14:18.012 tex  id=20  onScreen=true
```

`lost=30` 意味着 90 秒里 30 个页丢过纹理，其中落在屏上的那几次是：画面在**用户正在
看的那一页**上换了内容，而行框一个像素都没动 —— 所有几何探针都看不见。

而且丢纹理时的退路是 `_fallback = _pool.isProtected(key)`，也就是**退回 ComicImage**：
它有自己的解码器、自己的布局、还有等待时的 spinner。于是屏上的序列是
`清晰 → 空洞/spinner → 位图 → 又清晰`，全程约 100 ms。

## 3. 第三个定量事实：raster 10~17 ms 来自 4.8 MB 的预览上传

`ReaderKind prev size=866x1382` → 1.197 MP × 4 B = **4.8 MB**。
慢帧里 `raster=10,12,13,13,13,17` 且 `build=1,1,1,1,0,0` —— UI 线程闲着，光栅在做
第一次绘制时的 GPU 上传。4.8 MB / 12 ms ≈ 400 MB/s，正是这个量级。

一个只活 ~100 ms 的占位图，用掉了 2.5 帧预算。

## 4. 这一轮改了什么

### 4.1 自动滚动：每帧恒定标称步长，迟到帧不追赶

`_evenFrameSeconds(raw)`：

- 记录最近 8 帧的真实间隔，**取最小值**作为刷新间隔 —— 卡顿只会让间隔变长，不会变短，
  所以最小值就是真实刷新率（144 Hz → 6.94 ms）。自适应当前设备，不写死 144。
- `raw ≤ nominal × 1.5` → 用 `raw`（速度准确）。
- 否则视为迟到帧，**只走 1 个标称帧**。

掉帧于是从「一帧内跳 26 px」变成「停一个 vsync」，总位移少掉的那一点肉眼不可见。
100 ms 级的 `overhead` 同样被压成一次 7 ms 停顿，而不是 130 px 的瞬移。

### 4.2 预览降到 0.22 物理宽（866 → ~405 px）

上传从 4.8 MB 降到约 1 MB，光栅成本约 3 ms 以内。预览的职责只是"不要是个洞"，
它 ~100 ms 后就被外部纹理取代。`previewFull=on` 仍可回到全宽做 A/B。

非 Android 没有纹理可交棒，`scale` 保持 0.55。

### 4.3 丢纹理不再退回 ComicImage

`_onPoolChanged` 里 `_fallback = _pool.isProtected(key)` 改成 `_fallback = false`，
并立刻重解码预览（如果在屏附近）。理由见 §2：ComicImage 那条路的可见变化比预览大得多。
现在"丢纹理"在屏上只剩清晰度变化，矩形不变（两者相差 < 1.5 设备像素）。

永久失败（`path == null`、解码不支持）仍然走 ComicImage，那条路没变。

### 4.4 `_isVisibleImageLoading()` 从自动滚动的每帧路径里拿掉

它曾经是 `_nextAutoScrollPixels` 的守卫，而它：

1. 每个 tick（= 每帧）遍历**所有** image state，对每个未就绪页做
   `findRenderObject` + `getTransformTo` + `transformRect`；
2. 返回 null 不是"暂停"，是**销毁 activity** —— `_onAutoScrollActivityEnded`
   随后 `_scheduleAutoScrollResume()`，默认等 **600 ms** 才重启。

所以一页只显示着预览（`_isPending` 为真）就会让整条滚动条停半秒以上。这就是
"一格一格的顿"。

现在：连续滚动模式不再因加载而停（未就绪的页显示占位图、随后填充，和所有 webtoon
阅读器一样）；只在**启动**一次滚动时用它，且判据换成 `_isBlank`
（`_texture`/`_preview`/已解位图全无 = 真的什么都画不出来）。

### 4.5 新计时器 `cmBuild`

慢帧行现在会带 `cmBuild:Xms/N`，包住 `ContinuousMode.build` 整体。

目的：慢帧集中在 `build=10~12` 且 `entry=1`，而 `imgBody` 从未超过 4 ms。
`cmBuild` 若很小，就说明这 8 ms **不在 widget 阶段**，下一步查 sliver layout /
图层提交 / semantics，而不是继续改页面 widget（前三轮都在改它）。

## 5. 顺带抓到的一次真实崩溃（新发现，与抖动无关但必须修）

第一次在设备上验证本轮改动时，进程在 135 s 处被系统杀掉。logcat：

```
F DEBUG : pid: 18001, tid: 18388, name: ReaderRawDecode
F DEBUG : signal 11 (SIGSEGV), code 1 (SEGV_MAPERR), fault addr 0x0000000000000018
F DEBUG : backtrace:
  #00 SkWebpCodec::MakeFromStream(...)+204          libhwui.so
  #01 SkCodec::MakeFromStream(...)
  #02 native_create(...)
  #03 ImageDecoder_nCreateFd(...)
  #06 android.graphics.ImageDecoder.createFromFile
  #11 ImageDecoder.decodeBitmapImpl
  #14 X0.b.e / l3.u.b / l3.q.run                     ← ReaderRawTextures.decode
```

崩在**系统 Skia 的 WebP 解码器**里，而且是在拿到文件头之后空指针 —— 也就是说它拿到的是
一个**不完整的 WebP**。同一时刻 `ReaderIO source=network ... fetchMs=1737`、在途 3 页，
说明缓存文件正在写。`CacheManager.writeCache` 是 `file.writeAsBytes(data)`：先截断再写，
中间那个窗口里文件比它自己声明的长度短。Dart 侧读它、原生解码它，就崩了。

SIGSEGV 无法被 Dart 捕获，只能两头堵：

1. **`writeCache` 改成 `.part` + rename**（同目录 rename 是原子操作）。读者要么看到旧的
   完整文件，要么看到新的完整文件。
2. **原生 `requireComplete(file)`，在交给 `ImageDecoder` 之前**做容器完整性检查：
   - RIFF/WEBP：字节 4..8 的 LE32 长度 + 8 必须 ≤ 文件长度；
   - PNG：尾部 1 KB 内必须有 `IEND`；
   - JPEG：尾部 1 KB 内必须有 `FFD9`。
   判定为不完整 → 抛 `IncompleteFile` → `result.error("incomplete")` → Dart 当作
   `busy` 一样的**可重试**失败（最多 6 次 × 200 ms），而不是永久退回位图路径。

这条和抖动无关，但它解释了"偶尔就怪一下然后重来"的可能来源之一，也解释了为什么有些
页会一直停在预览上：崩溃前的最后一次解码把槽位和缓存都留在半途。

## 6. A/B

| flag | 默认 | 作用 |
|---|---|---|
| `previewFull=on` | off | 预览回到 0.55 物理宽（旧行为） |
| `pxsnap=off` | on | 关滚动吸附 |
| `texalign=off` | on | 纹理退回 `Center`+`AspectRatio` |
| `repaintBounds=off` | on | 退回视口单图层 |
| `motion=on` | **off** | 逐帧运动探针 |
| `probe=on` | off | 几何/换图探针 |

## 7. 下一轮要看的

1. 新一轮 90 s 日志的 `missed / frames` 是否从 1.24% 下来（掉帧数本身不会归零，
   要看的是"同样的掉帧数下视觉是否还抖"）。
2. `cmBuild` 的数值 —— 决定 `build=10~12` 是前端还是渲染层。
3. `ReaderKind lost` 且 `onScreen=true` 的次数是否降到 0。若仍 > 0，说明保护集
   在页进入视口的那一帧还没生效（Dart→native 一个往返），需要在 native 侧也认
   "当前可见"，或让 `acquireSlot` 永不强占最近 200 ms 内被绘制过的槽。
