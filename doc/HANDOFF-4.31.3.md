# 交接日志：连续阅读模式「边界线进出画面时抖动」

> 日期：2026-11-23（第二轮）
> 版本：工作树 `4.31.3+748`，**未提交、未推送**
> 上一轮已提交：`5d2b63c5`（`4.29.6`）
> 状态：**仍未修复。** 本轮把"能测的都测了"，逐项排除了
> 布局、绘制、内容类型、PhotoView 变换、外部纹理、像素相位六个方向，
> 全部为 0 或与症状无关。下一轮**不要重复这一轮的任何探针**。

---

## 0. 这一轮最重要的一句话

**在抖动发生的每一帧里，Flutter 侧所有可测量的量都完全正常。**

用户复现时的两次长会话（1408 帧 / 1787 帧，反复上下滑让页缝进出视口）：

| 指标 | 含义 | 实测 |
|---|---|---|
| `geom` | 行框位移 ≠ 滚动量 | **0** |
| `inRow` | 内容在自己框内移动 | **0** |
| `size` | 内容尺寸变化 | 5 次，最大 **0.33px** |
| `kindVisible` | 屏上的页切换纹理/位图/预览 | **0** |
| `viewMoves` | PhotoView 整幅变换 | **0** |
| 帧耗时 | — | p50=2ms, janky=0, missed≈0 |

同时用户实测确认（这一轮新增的 A/B）：

| A/B | 结果 |
|---|---|
| 强制**纯位图路径**（`texture=off`，`raw-texture` 日志 0 条、`source=disk` 28 条） | **抖动一样** |
| 滚动偏移**吸附物理像素**（`frac` 84%→0%） | **抖动一样** |
| 完全**去掉 PhotoView**（`zoom=off`，整条不经过它的 `Transform`） | **抖动一样** |

所以：**抖动不在 Flutter 的布局、绘制指令、图层变换里，也不在外部纹理路径里。**
所有"几何/位移/重采样"方向的解释都已被数据否掉。

---

## 1. 本轮新增的工具（`lib/foundation/reader_jitter_probe.dart`）

一个临时探针文件，**交付前必须连同所有调用点一起删除**。它由
`App.dataPath`/`externalStoragePath` 下的 `jitter_flags.txt` 开关控制，
一行一个 `name=on|off`：

| 开关 | 作用 |
|---|---|
| `pixel=on` | 每帧光栅化一条横带，做亚像素互相关，测"画面实际位移 vs 滚动量" |
| `content=on` | 小窗口回读，补偿滚动后比较内容是否一致 |
| `texture=on\|off` | `off` 强制所有页面走 `ComicImage` 位图路径 |
| `zoom=on\|off` | `off` 把 `PhotoView` 从树里去掉 |
| `snap=on\|off` | `off` 关闭滚动偏移的物理像素吸附 |
| `preview=on\|off` | `off` 不加载低分辨率预览 |
| `previewFull=on` | 预览按物理宽度解码而不是 55% |

**坑（本轮踩过，务必记住）**：
- Android 上 `App.dataPath` 是**内部**私有目录，`adb shell echo > ...` 写不进去。
  必须读 `App.externalStoragePath`（`.../Android/data/<pkg>/files`）。
  第一版开关一直没生效，白跑了好几轮构建。
- `RenderRepaintBoundary.layer` 是 `@protected`，外部拿不到。
  要按自定义 bounds 光栅化，只能写 `RenderRepaintBoundary` 子类（见文件里的
  `_ProbeRepaintBoundary`）。
- 像素回读很慢（全宽 420 逻辑 px × dpr ≈ 7 MB/帧），远跟不上 144 Hz。
  跨帧比较时必须用**两次采样各自的滚动位置**做补偿，不能用"一帧的 delta"。
- 互相关的位移符号：`b = prev[y + s]` 才是对的（内容上移 ⇒ 正 s）。
  写成 `y - s` 会得到恒定的 2 倍误差，看起来像重大发现。

---

## 2. 本轮排除的方向（**不要再试**）

| 方向 | 排除依据 |
|---|---|
| 外部纹理 / SurfaceProducer 合成 | `texture=off` 强制纯位图，抖动一样 |
| 纹理池保护集 churn | 同上；且位图路径根本没有这个池 |
| 滚动偏移的亚像素相位 | 吸附后 `frac` 从 84% 降到 0%，抖动一样 |
| PhotoView 的 Transform 重采样 | `zoom=off` 整条不经过它，抖动一样 |
| 可见页切换内容类型（纹理↔位图↔预览） | `kindVisible=0`（1408+1787 帧） |
| 页面在框内移动 / 内容尺寸变化 | `inRow=0`、`size≤0.33px` |
| 行框重排 | `geom=0`；唯一的例外是开章那一次（见第 3 节） |
| 掉帧 / 卡顿 | p50=2ms，janky=0，missed≈1/140 |

---

## 3. 唯一真实存在、但**不是**本症状的现象：开章重排

日志里唯一一次 `geom` 非零：

```
GEOM 227:41 d=71.83 row=0.0,1258.9 ... scroll=0.0
GEOM 227:38 d=76.13 row=0.0,1263.2 ... scroll=0.0
```

行高从兜底 `1.5 × 791.4 = 1187.1` 变成真实 `~1259`，位移 72~76px。
这是 `resolveLayout` 的 `fromFallback` 逃逸导致的**一次性**重排，
发生在 `scroll=0.0`（开章第一屏），之后不再触发。

**它和用户描述的"滑动时页缝进出视口就抖"不是同一件事。**
不要再试图修它，也不要把它的数值当成抖动幅度。

---

## 4. 已实施但**无效**的改动（去留由下一轮决定）

### 4.1 滚动偏移吸附物理像素（`_PixelSnappedScrollController`）

`continuous_mode.dart` 里的 `ScrollController` 换成了自定义子类，
`setPixels` 时把 `pixels * dpr` 四舍五入到整数。

**测量是真实的**：吸附前 84% 的帧落在非整数物理像素（平均 0.225px，
最大 0.43px），吸附后 0%。这确实消除了整幅画面的亚像素重采样。

**但它没有改善用户的症状。** 所以它不是根因。
保留的理由：它把"滚动偏移落在整数物理像素"这个不变量固定下来了，
下一轮排查时不必再怀疑它；代价最多 0.2 逻辑像素。
**如果下一轮发现它有害（例如影响惯性手感），可以直接删掉。**

> 交接日志 4.29.0 那节里 `snapToPhysicalPixels` 的注释早就预言了
> "as the scroll offset's fractional part changes, each seam's sampling phase
> changes with it"，但当时只把**行高**吸附了，漏了**滚动偏移本身**。
> 这一轮补上了，然后证明它不是原因。

### 4.2 `_photoViewHost` 抽出

`PhotoView.customChild` 被抽成 `_photoViewHost()`，由 `zoom` 开关决定是否
真的挂载。这是为了做 A/B；**正式交付前应把开关去掉**，只留 `PhotoView` 分支。

---

## 5. 历史结论仍然有效（不要推翻）

- 4.29.0 的 `snapToPhysicalPixels`（行高吸附）、纹理与预览同填充、
  去掉每页 `RepaintBoundary` —— 都保留，数据确实变好。
- `_lockTolerance`（8%，对数空间）存在的意义是**不因 1~2% 的逐页差异重排**。
  4.29.0 让锁无条件让位，实测制造了 `+7.74px / -27.96px` 的滚动中跳变。
  这一条**绝对不能拆**。
- `fromFallback` 逃逸只在锁值**恰好等于**兜底 1.5 时放行，不冲突。

---

## 6. 下一轮的建议（按性价比排序）

### 6.1 先做这个：把"抖"直接录下来

本轮所有探针都是**在 Flutter 内部测量**的，全部为 0。这本身就是一个强结论：
**症状在 Flutter 的输出之后，或者在 Flutter 看不见的输入里。**

两条路：

1. **录屏 + 逐帧差分**。不要用 `screenrecord`（这台设备上 7.35~82fps 不可信，
   见第 7 节）。改用 `adb exec-out screencap` 连续抓（实测约 1.4 秒/张，
   太慢），或者用 `scrcpy --record` 录原始帧，再离线做逐帧光流/差分。
   有像素级数据后，就能直接看到"抖的是哪一块、抖多少像素、朝哪个方向"，
   不用再靠推理。

2. **换一台设备验证**。如果另一台 Android 设备上不抖，那就是这台
   （Lenovo TB371FC / 144Hz 面板）的合成或显示链路问题；
   如果都抖，才是代码问题。这一步**成本最低、信息量最大**。

### 6.2 用户描述里还没被利用的一条

> "你不要定死是整屏一起动，也有可能是单张图片抖动，
> 也有可能是**图片中一截**在抖动"

本轮的分带互相关（8 带）测过，但因为回读太慢导致数据不可信。
**如果能解决采样速度问题（6.1），这一条是最值得测的**：
它指向"单页内部的局部变形"，而不是整体位移——那是完全不同的机制
（例如某页的纹理/位图在渲染时用了不同的采样区域）。

### 6.3 值得怀疑但本轮没验证的

- **硬件叠加层（HWC / overlay）**：外部纹理走的是 `SurfaceProducer`，
  它可能被合成器提升为独立 overlay plane。`texture=off` 时虽然不走这条，
  但 `TextureView`/`SurfaceView` 的 Surface 仍在（见 `ReaderRawTextures.kt`）。
  **建议**：临时把 `_kUseRawPageTextures = false` **并且**确认没有残留
  `SurfaceProducer`，再测一次。本轮只改了 `_canUseRawPageTexture` 的返回值，
  没有阻止已有的 Surface 存在。
- **144Hz 面板的帧节奏**：`dumpsys SurfaceFlinger` 显示 144Hz，
  但 Flutter 的 `vsyncGap` 偶有 250~370ms 的空档。若某些帧被合成器
  以不同节奏呈现，观感上就是"一顿一顿"。可以用
  `adb shell dumpsys SurfaceFlinger --latency <layer>` 看实际 present 时间。
- **Impeller**：交接日志记录过"强制 `EnableImpeller=false` 后一致"，
  但那是上一轮的事，本轮改动后值得**重测**一次。

### 6.4 不要再做的

- 任何形式的"位置/尺寸/比例"探针——已经全部为 0。
- 任何形式的"重采样相位"修复——已经验证无效。
- 试图用 `SliverVariedExtentList` / `super_sliver_list` 解决——
  它们针对的是 `scrollOffsetCorrection`，而本项目实测 2280 帧 `corr=0`。

---

## 7. 环境与约定

- 平板：Lenovo TB371FC，物理 1840×2944，**dpr = 2.325000047683716**，144Hz，`HA1ZW5E1`
- Flutter SDK：`D:\flutter_sdk\flutter`（用 `flutter.bat` 全路径）
- 构建：`flutter build apk --release --no-pub --target-platform android-arm64`
- 测试漫画：`魔都精兵的奴隶` 第 12 卷（history 里点"继续"进入）
- 日志：`/storage/emulated/0/Android/data/io.github.kyosee.venera/files/logs.txt`
- 探针开关：同目录下 `jitter_flags.txt`

```bash
ADB=/c/Users/saber/AppData/Local/Android/Sdk/platform-tools/adb.exe
# 开关（注意 MSYS2 会改写以 / 开头的参数）
MSYS2_ARG_CONV_EXCL='*' $ADB shell "printf 'texture=on\nsnap=on\n' > /storage/emulated/0/Android/data/io.github.kyosee.venera/files/jitter_flags.txt"
# 取日志
MSYS2_ARG_CONV_EXCL='*' $ADB shell "/product/bin/su -c 'cp /storage/emulated/0/Android/data/io.github.kyosee.venera/files/logs.txt /data/local/tmp/l.txt && chmod 644 /data/local/tmp/l.txt'"
MSYS2_ARG_CONV_EXCL='*' $ADB pull //data/local/tmp/l.txt 'G:/tmp/logs.txt'
```

### 操作坑

- **点击坐标要按截图缩放换算**。截图 1250 宽 → 实际 1840 宽，**×1.47**。
  本轮曾直接点截图坐标，点到了封面而不是"继续"，浪费了一轮。
  "继续"按钮实际在 `(1360, 1430)`。
- 打开流程：首页点历史漫画 → `(198, 588)`；然后点"继续" `(1360, 1430)`。
- `input swipe x1 y1 x2 y2 700` 比默认快扫更接近慢速拖动；
  更慢的拖动用 `input motionevent DOWN/MOVE/UP` 循环（约 33 events/s）。
- 日志有 5 秒批量落盘（`Log._flushInterval`），拖完等 4 秒再拉。

---

## 8. 工作树状态（下一轮接手时）

```
M doc/HANDOFF-4.29.6.md
M lib/pages/reader/comic_image.dart      ← 探针 noteKind 调用
M lib/pages/reader/continuous_mode.dart  ← 像素吸附 + PhotoView 开关 + 探针
M lib/pages/reader/raw_page_image.dart   ← 探针 + preview 开关
M lib/pages/reader/reader.dart           ← 探针 import
M pubspec.yaml                            ← 4.31.3+748
?? lib/foundation/reader_jitter_probe.dart  ← 整个探针文件，交付前删除
```

**未提交、未推送。** 按用户约定：`git commit` 与 `git push` 都要等用户发话。

### 交付前清理清单

1. 删除 `lib/foundation/reader_jitter_probe.dart`
2. 删除 `reader.dart` 的 import
3. 删除 `comic_image.dart` / `raw_page_image.dart` 里的 `noteKind` 调用
4. 删除 `raw_page_image.dart` 里的 `preview` / `previewFull` 开关
5. `continuous_mode.dart`：删除 `_sampleJitter` / `_trackJitterScrollDelta` /
   `_jitterScrollDelta` / `flush` 调用 / `ProbeRepaintBoundary` 挂载 /
   `texture` 开关；`_photoViewHost` 只保留 `PhotoView` 分支
6. 决定 `_PixelSnappedScrollController` 的去留（见 4.1）
7. `flutter analyze --no-pub lib/`（基线：24 条既有告警，reader 相关 0 条新增）
