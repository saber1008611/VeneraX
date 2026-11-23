# 交接日志：连续阅读模式「边界线进出画面时抖动」

> 日期：2026-11-23
> 版本：`4.29.6`（已提交 `5d2b63c5`，**未推送**）
> ⚠️ **后续进展见 `HANDOFF-4.31.3.md`**：下一轮把所有几何/绘制/
> 纹理/相位方向的探针都跑了一遍，结果全部为 0 或与症状无关。
> 本文件第 9 节的候选清单已被那份日志取代。
> 状态：**两个量化缺陷已定位并修复，但用户验收不通过。
> 现象已确认为：相邻页进入/离开视口的那一刻抖动。第三个因素尚未定位，
> 下一轮从这里继续。**

---

## 0. 这一轮的结论

用户上一轮反馈：**"有效果，没那么抖了，只是还残留一点点的抖"**。
残留抖动对应**两个独立缺陷**，都可以用探针数据坐实：

| # | 缺陷 | 证据 |
|---|---|---|
| 1 | 行高被锁在兜底常量 `1.5`，永不让位给真实测量 | `row=2760x1840` → 比例正好 1.5；真实页面 1.5513–1.5987 |
| 2 | 纹理保护集占满全部 4 个槽，可见页反复掉回位图路径 | `n=4 slots=4`；单页 5 分钟内被原生重渲染 **29 次** |

### ⚠️ 0.1 但验收不通过

这两个缺陷是**真的**，也**真的修好了**（数据见第 3 节）。但用户装上 `4.29.6` 后反馈：

> **"上下拖动页面，在分界线来回滑动，依旧有画面抖动。"**
>
> 随后更正措辞：**"是我的描述问题，原因还是'分界线进出画面才抖'"**，
> 即**"当下一页/上一页出现在视界里就会造成画面的抖动"**。

**所以两个缺陷都不是残留抖动的主因，至少不是全部原因。**
不要把第 1、2 节的结论当成已完结 —— 它们是必要条件，不是充分条件。
`5d2b63c5` 已提交，改动本身没有副作用，**保留**。

### 这条反馈排除了什么

修复后测到的数据是：左右合计留白 **0–0.3 物理像素**，`leftFrac` 最大 0.147，
单页重渲染降到 5 次，`vGap = 0.000`，滚动 p50 = 2 ms。
**几何已经全对，抖动还在。** 这基本排除了"页面位置/尺寸算错"这一整类原因，
下一轮不要再往"行高、留白、锁、保护集"上找。

### 现象的精确定义（用户已澄清，以此为准）

用户本轮原话是"在分界线来回滑动，依旧有画面抖动"，容易被读成"分界线附近来回滑动
本身就会抖"。**用户随后明确更正了这一点**：

> **"是我的描述问题，原因还是'分界线进出画面才抖'。"**
> **"你理解'分界线进出画面才抖'的意思吗，当下一页/上一页出现在视界里就会造成画面的抖动。"**

所以：**触发条件是"相邻页进入/离开视口"，不是"在静止的分界线附近滑动"。**
两条历史表述是同一件事的不同说法，**不存在"扩散了"这回事**。

这条澄清排除了一个此前写进本日志的错误假设（认为 4.29.0 去掉
`addRepaintBoundaries` 把问题扩散到了"附近来回滑动"）——那个假设作废。

排查范围因此收窄到**页面挂载/卸载那一刻发生的所有事情**，而不是布局几何的稳态。

---

## 1. 缺陷一：行高锁在兜底 1.5

### 链条

1. 冷启动开章时 `_continuousChapterImages` 还没有任何测量结果，
   `_placeholderAspectRatioFor` 返回 `ComicImage.defaultAspectRatio`，
   而它此时等于 `unknownPageAspectRatio` = **1.5**。
2. `_buildImageEntryBody` 的 `_rawLayerCache` key 只有 `'$key|split'`，
   **不含占位比例**，于是第一个 build 用 1.5 生成的 widget 被 `putIfAbsent` 永久缓存。
3. `resolveLayout` 把 1.5 写进 `_lockedLayouts`。
4. 真实比例（1.5987）到达时，`|ln(1.5987/1.5)| = 6.4% < 8%` 容差，
   锁**永不改正**。

### 后果

每页左右各留白，且各页留的宽度不同（比例 1.5513 留 61 物理像素，1.5987 留 114）。
相邻页的内容左边缘落在**不同的亚像素相位**上 —— 这正是用户描述的"两张图之间的边界线"：
它不是一条线在抖，是**每一页自己的左边缘在抖**，所以只在页缝可见时才看得出来。

### 修复（3 处）

- `continuous_mode.dart` — `_rawLayerCache` 的 key 加上占位比例
  （`'$key|${_widePageSplit.name}|${placeholderRatio.toStringAsFixed(4)}'`），
  比例变了就重建，不再把第一次的猜测冻死。
- `comic_image.dart` — `resolveLayout` 增加 `fromFallback` 逃逸：
  锁的值**恰好等于** `unknownPageAspectRatio` 时，视为"没有估算"而非"估算是 1.5"，
  第一次真实测量直接覆盖，**不管是否在容差内**。只让位一次。
- `reader_raw_texture.dart` — 新增 `poolSizeLimit` 常量（见缺陷二）。

> 代价：开章第一屏会有一次占位→真实的重排。实测慢帧只出现在 `page=51`（2 次）
> 和 `page=52`（1 次），滚动过程中为 0。此时章节已测完，之后不再触发。

---

## 2. 缺陷二：保护集占满纹理池

原生池 `POOL_SIZE = 4`，`acquireSlot` **只回收未受保护的槽**
（`ReaderRawTextures.kt:183-186`）。保护集填满 4 个槽时，
`render()` 直接返回 `error("busy")`，可见页掉到 bitmap 路径，
几帧后再抢回一个槽 —— 一次**手指底下的重渲染**。

日志证据：`page 53` 在 5 分钟内被原生渲染 **29 次**，`page 54` **23 次**，
每次 60–80 ms。纹理与预览的填充方式不同（纹理拉伸、预览 letterbox），
每次换绑内容就在行框内位移 1–2 px，正好落在页缝上。

### 修复

`_protectRawTexturesAround` 改为：

- 保护范围仍是「可见区间 ∪ 阅读线 ±1」（4.29.0 的结论，保留）；
- 但**按离阅读线的距离排序**，取最近的若干个；
- 上限 `poolSizeLimit - 1 = 3`，**始终留一个槽给预建页**。

> ⚠️ 这里有个容易读反的地方：4.29.0 的结论是"只保护 3 个 key 会被预建页抢走可见页的槽"，
> 于是改成了保护可见全集（4 个）。本轮发现**保护 4 个同样错**，只是错的方向相反 ——
> 池子没有可回收的槽，`render` 只能答 busy。正确答案是**保护 3 个，但保证这 3 个是
> 离阅读线最近的 3 个**。两个版本的注释都在，别把其中一条当成"已被推翻"删掉。

---

## 3. 实测数据（4.29.6，同样 6 次正向长拖 + 4 次回拖）

| 指标 | 修复前 | 修复后 |
|---|---|---|
| 单页最大重渲染 | **29 次** | **5 次** |
| 保护集 | n=4（占满 4 槽） | n=3（留一槽） |
| 行框比例 | 恒定 1.5 | 按页 1.55–1.60 |
| 行框高度 | 全部 2760 | 2854 / 2919 / 2923 / 2937 / 2942 |
| 左右合计留白 | 60–111 物理像素 | 0–0.3 物理像素 |
| `leftFrac` | 0.252 / 0.338 / 0.347 / 0.443 | 0.000 / 0.046 / 0.146 / 0.147 |
| 滚动中帧 | — | p50 = 2 ms，janky = 0 |
| 垂直间隙 | `vGap = 0.000`（本来就对） | `vGap = 0.000` |

探针已全部删除：
`grep -rn "GapProbe\|PathProbe\|ProtectProbe\|_probePath\|_lastProbe" lib/` → 无结果。
`flutter analyze --no-pub lib/` → reader 相关无新增告警。

**本轮明确排除**：垂直几何（本来就 0）、滚动性能（p50=2 ms）、
可见页的纹理路径切换（38 次切换中只有 3 次发生在 `where=VISIBLE`，且都是升级到 TEXTURE）。

---

## 4. 历史：4.29.0 那一轮（结论仍然有效）

4.29.0 之前，我让**估算锁无条件让位给真实尺寸**，那本身制造了抖动：

```
CHANGE 227:51 1255.48 -> 1263.23   d = +7.74   px=4051.6   ← 滚动中
CHANGE 227:52 1255.48 -> 1227.53   d = -27.96  px=5058.1   ← 滚动中
```

同一卷扫描逐页差异本来就有 1~2%，`_lockTolerance`（8%）存在的意义就是**不为此重排**。
绕过它之后每页都抖一次，7.7px / 28px 的位移正对应用户说的"一截一截"。

所以本轮加 `fromFallback` 逃逸时，**只在锁值恰好等于兜底 1.5 时**放行，
估算锁（章节中位数）依旧受容差保护。这两条不矛盾，别把容差再拆掉。

### 4.29.0 保留的改动

1. **行高吸附物理像素** — `ComicImage.snapToPhysicalPixels`（`comic_image.dart`、
   `raw_page_image.dart` 两处调用）。dpr = 2.325 非整数，行高换到物理像素后小数部分各异，
   相邻页缝错开约 0.3 物理像素会透底色。
2. **纹理与预览用同一种填充** — `raw_page_image.dart` 里 `Texture` 外套
   `Center(AspectRatio(...))`。原本纹理被拉伸填满行框、预览用 `BoxFit.contain` 留边，
   换绑时内容位移 1~2 px。
3. **去掉每页独立的 RepaintBoundary** — 两处 sliver 设 `addRepaintBoundaries: false`。
   每页独立缓存图层会按取整后的偏移回贴，相邻两页各自取整到不同相位，缝就在交界处跳。
   实测去掉后 `raster90=2` 不变，无性能代价。

---

## 5. 已排除的方向（**不要重复尝试**）

| 方向 | 排除依据 |
|---|---|
| 性能/算力 | 三端复现；`janky=0`，p50=2ms，线程空闲 |
| 缩放/采样 | 用户 100% 缩放，Win 端 60% 缩放症状相同 |
| 解码/网络 | 用户确认"已经缓存下载好的画面一样会发现这种状况" |
| `scrollOffsetCorrection` | 2280 帧 `corr=0` |
| 滚动偏移倒退 | `reverse=0` |
| 内容坐标位移（**保持容差后**） | 409 样本全 0 |
| PhotoView 位移 | `dVp=0`（视口自身从不移动） |
| 布局位置 vs 绘制位置偏差 | 无漂移 |
| 垂直几何 | `vGap = 0.000` |
| 外部纹理 / AHardwareBuffer | 关掉开关后症状不变 |
| 图片超分（ACNet） | 设备上 `enableReaderAcnetUpscale=false` |
| Skia vs Impeller | 强制 `EnableImpeller=false` 后一致 |
| cacheExtent | 4 屏→2 屏 A/B 无改善 |
| 显示缩放/合成链路 | SurfaceFlinger identity，144Hz |

---

## 6. 排查方法论上的坑（**务必先读**）

1. **`localToGlobal` 量屏幕位置会被"未绘制"污染**。未参与绘制的 sliver 子项保留旧的
   paint offset，一个底边离视口只差 0.02px 的页面会连续 180 帧报"位置冻结"，
   而滚动已经走了 23.66px/帧。**测内容坐标**
   （`RenderAbstractViewport.of(box).getOffsetToReveal(box, 0).offset`），不要测屏幕坐标。
2. **`FittedBox` 内的 `RenderImage.size` 是原始像素，不是绘制尺寸**。用
   `MatrixUtils.transformRect(box.getTransformTo(null), Offset.zero & box.size)`。
3. **不要用 `width * texture.height / texture.width` 反推绘制高度**。那假设了
   `AspectRatio` 约束在哪一轴；`Center(AspectRatio(...))` 里它被高度约束，
   照这个公式算会得到不可能的负间隙（`row=2760 img=2936.640 gap=-176.640`）。
   必须直接量绘制矩形。
4. **探针参照物必须锁固定 key**，且页面进出时要丢弃旧基线，否则换页会伪装成跳变。
5. **探针要能自证**：先确认"已知应为 0"的场景输出为 0。第一版探针在 `START`
   之后一行都没有，因为 `initState` 时 `hasClients` 还是 false ——
   静默失败看起来和"没有问题"一模一样。
6. **只测几何不够**。行高/图像高度全部匹配时抖动依然存在；换成测运动（内容坐标位移）
   才看见重排。反过来，这一轮又是靠**比例/相位**数据才看见 1.5 锁 ——
   两个视角都要看。
7. **`screenrecord` 在这台设备上不可信**（7.35~82 fps，面板 144Hz）。
8. **`adb shell input swipe` 只注入约 16 events/s**；慢速长拖用
   `input motionevent DOWN/MOVE/UP` 循环（约 33 events/s）更接近真实手指。
9. **点按坐标要按截图缩放换算**。截图 1050 宽 → 实际 1840 宽，比例 ×1.47；
   曾经直接点截图坐标，点到了封面图而不是"继续"按钮。

---

## 7. 环境与约定

- 平板：Lenovo TB371FC，物理 1840×2944，**dpr = 2.325000047683716**，144Hz，`HA1ZW5E1`
- Flutter SDK：`D:\flutter_sdk\flutter`（用 `flutter.bat` 全路径）
- 构建：`flutter build apk --release --no-pub --target-platform android-arm64`
- 设备已装 `+731`（`4.29.6`）；版本号 patch 0~9 循环进位，`+BUILD` 单调递增
- 测试漫画：`魔都精兵的奴隶` 第 12 卷（history 里，点"继续"进入）
- 日志在 `/storage/emulated/0/Android/data/io.github.kyosee.venera/files/logs.txt`
  （`/data/data/...` 那个是 0 字节空文件）

```bash
ADB=/c/Users/saber/AppData/Local/Android/Sdk/platform-tools/adb.exe
MSYS2_ARG_CONV_EXCL='*' $ADB shell "/product/bin/su -c 'cp /storage/emulated/0/Android/data/io.github.kyosee.venera/files/logs.txt /data/local/tmp/l.txt && chmod 644 /data/local/tmp/l.txt'"
MSYS2_ARG_CONV_EXCL='*' $ADB pull //data/local/tmp/l.txt 'G:/tmp/logs.txt'
```

---

## 8. 验收结果：**不通过**

设备确认装的是 `versionName=4.29.6 / versionCode=7310`，即本轮构建，
用户实测反馈：

> **"上下拖动页面，在分界线来回滑动，依旧有画面抖动。"**

用户随后把现象定义收窄为：**相邻页进入/离开视口时抖**（"当下一页/上一页
出现在视界里就会造成画面的抖动"），并确认"分界线来回滑动"是措辞问题。

结论：第 1、2 节的两个缺陷是真实存在的、也确实修掉了，但**都不是残留抖动的主因**。
它们是必要条件，不是充分条件。

改动保留（`5d2b63c5`），因为没有副作用且数据确实变好；
但**排查必须重开**，不能再假设"再修一点几何就好了"。

---

## 9. 下一轮从这里开始

### 9.1 现象定义（已澄清，不要再猜）

**抖动发生在"相邻页进入/离开视口"的那一刻。** 用户原话：

> "当下一页/上一页出现在视界里就会造成画面的抖动。"

因此排查目标不是布局几何的稳态（第 3 节已证明稳态全对），而是
**页面挂载/卸载瞬间代码里同时发生的每一件事**。跨页时同时发生的动作有：

| 动作 | 位置 | 可疑点 |
|---|---|---|
| 保护集变更 | `_protectRawTexturesAround`（227） | 上限 `poolSizeLimit - 1 = 3`，新页进入会把仍在屏上的页挤成可回收 |
| 页纹理开始渲染 | `RawPageImage._prepare`（153） | 以 `isProtected(key)` 为门槛——**它自己出现才触发解码**；`busy` 则 120ms 后重试 |
| 预览→纹理换绑 | `raw_page_image.dart` build | 预览宽度上限 900px，物理宽 1840px，先糊后清晰 |
| `cacheExtent` 突变 | `_effectiveBuildScreens`（2574） | 按当前页长宽比在 2/3/4 屏间切，值进了 `viewKey`（2707）→ **整个 ScrollView 重建** |
| 池回调 | `RawPageImage._onPoolChanged`（201） | 可直接 `setState` 把已挂载页的 `_texture` 置空 |
| 全局比例更新 | `_recordSize` → `rememberPageSize` | 改动 `_defaultAspectRatio` → 改变占位比例 → 改变 `_rawLayerCache` key → 重建 |
| 周边加载 | `_scheduleScaffoldUpdate` / `_maybeLoadAroundCurrent` / `_cacheAround` | 跨页各触发一次 |
| 预热 | `_warmAheadTextures`（883） | `isScrollingNotifier` 为真时**直接返回**，拖动中完全不起作用 |

上表就是下一轮的排查清单。

### 9.2 已排除 / 已量化的（不要再重复）

- 行高、留白、比例、`resolveLayout` 锁、纹理保护集 —— 数据已全部正常（第 3 节），
  抖动仍在。
- 垂直几何 `vGap = 0.000`。
- 滚动性能：p50 = 2 ms，janky = 0。
- 其余历史排除项见第 5 节。

### 9.3 尚未验证的候选（按优先级，已按"跨页时刻"重排）

0. **Windows 端交叉验证**（零成本，信息量最大）。Win 端没有外部纹理池、
   `SurfaceProducer`、ACNet，页面上是纯 `ComicImage` 位图。用户说过 Win 端
   60% 缩放"一样"，但**要确认是不是同等程度**。若等同 → 原生纹理链路整体排除；
   若明显轻 → 锁定 Android 合成路径。
1. **缝两侧各扩 1–2px（overlap）** —— 判"位移型"还是"相位型"最便宜的判据。
   抖动消失 ⇒ 亚像素相位问题；不变 ⇒ 整体/单页位移。
2. **`addRepaintBoundaries` 的 A/B**（2665、2683）。它当初就是为这个症状加的，
   而症状没消失，说明它既没治好、也可能没帮上。成本低，顺手做掉。
3. **预览→纹理换绑**（`_previewTargetWidth` ≤900px vs 物理 1840px；
   `_prepare()` 以 `isProtected` 为门槛；`busy` 后 120ms 重试）。
   把预览整段关掉做 A/B，看抖动是否绑在这个切换上。注意这可能**不是位移**，
   而是清晰度在跳，眼睛同样读成"抖"。
4. **保护集跨页churn**（`_protectRawTexturesAround` 上限 3/4）。
   池子扩到 6，或让保护集跨页时保持不变，看 `_onPoolChanged` 是否还在
   把屏上页的 `_texture` 置空。
5. **`cacheExtent` 突变导致的 ScrollView 重建** —— 把 `_effectiveBuildScreens`
   固定成常量试。跨到长条页时会从 3 屏切到 2 屏，值进 `viewKey` 会整体重建。
6. **强制全走位图路径**（`_kUseRawPageTextures = false`）。历史排除项
   "关掉外部纹理症状不变"是在改纹理填充方式**之前**测的，要重测。
7. **去掉 center-keyed 双 sliver**（`CustomScrollView(center: _centerKey)`），
   换普通单 sliver 做 A/B。这个自研结构从未单独 A/B 过。
8. **`_SnapStopScrollPhysics`**（3751）—— 只在抬手后的惯性尾段生效。
   用户说的是"拖动"（手指按住），优先级低，但若滑行时也抖就要回来看。
9. **左右连续模式**（`continuousLeftToRight` / `continuousRightToLeft`）
   一直没单独测过；抖动已知跟随滚动轴方向。

**已划掉**：`_PageLayers` 的 `ClipRect + AnimatedOpacity` ——
`_buildImageEntry`（2042）在 ACNet 关闭时直接返回 `_buildImageEntryBody`，
后者在 2331 又 `if (!upscaler.isEnabled) return raw;`，**`_PageLayers` 不进树**，
且设备上 `enableReaderAcnetUpscale=false`。

### 9.4 方法论提醒

- 前两轮都栽在"测的东西不是用户看的东西"上：先测单帧几何（全对），
  再测内容坐标位移（全对），仍然抖。**下一轮先想办法把"抖"本身录下来**
  （高帧率逐帧截图做差分，而不是靠 `screenrecord` —— 那台设备上它不可信，
  7.35~82 fps）。有像素差分数据，就不用再靠猜几何了。
- 用户已经明确：**100% 缩放**，Win 端 60% 缩放症状相同 —— 别再往缩放/采样率上想。
- 已缓存下载好的画面同样抖 —— 别再往解码/网络上想。
