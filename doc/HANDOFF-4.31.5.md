# 交接日志：连续阅读模式「页缝进出画面时抖动」第三轮

> 日期：2026-11-24
> 版本：`4.31.5+750`（工作树，未提交、未推送）
> 上一轮：`b795aec8`（`4.31.3`，探针化测量那轮）
> 状态：**找到并修掉了一个被上一轮判为「不存在」的真实缺陷；
> 但它是否就是用户看到的抖动，尚未验收。**

---

## 0. 这一轮最关键的一句话

**上一轮的 `kindVisible=0` 是探针自己的 bug，结论作废。**

`ReaderJitterProbe` 用**图片 key**（`...51990065.jpg.h1500x.webp`）记录内容类型切换，
却拿**页名**（`227:96`）去判断「是否在屏上」。集合里永远不含图片 key，
于是每一次「可见页 纹理→低清预览」都被记成 `kindHidden`：

```
kindVisible=0 kindHidden=18          ← 上一轮据此排除了整条方向
KIND ...58320099 tex->prev scroll=1311.4   ← 而它当时就在屏上
```

修正后（`nowVisibleKeys`）同一条日志立刻变成 `kindVisible=3`。

**方法论课**：`AGENTS.md` 里「先证明探针有效，再相信它的零」写的就是这一条，
这轮又踩了一次 —— 一个恒为 0 的计数器看起来和「没有问题」完全一样。

---

## 1. 日志实证（用户 2026-11-23 那次会话，`logs.txt`）

按图片 key 重新统计，与「页缝进出视口」严格同步：

| 指标 | 实测 |
|---|---|
| 页面进入视口时的内容 | `tex` 15 / `prev` 7 / `load`（转圈）2 |
| 单页最大被回收次数 | **8 次**（page 97 的 `58320099`，一次拖动内） |
| 全程 `tex->prev` / `prev->tex` | 26 / 27 |

即：**40% 的页是「糊的或空白的」进入视口，然后啪一下变清晰**；
用户在一处页缝上来回滑时，同一页的纹理被反复回收又重建 —— 17 次翻转。

这个现象完全对得上用户的三次描述：
「当下一页/上一页出现在视界里就会造成画面的抖动」。
它不是位移，是**同一条页缝上内容的清晰度与相位在反复变化**，
所以所有测「位置/尺寸」的探针都读 0。

---

## 2. 根因链

1. 原生纹理池 `POOL_SIZE = 4`，Dart 侧保护集上限 `poolSizeLimit - 1 = 3`。
2. 一屏在 1840×2944 平板上常同时压着 **4 页**（页高 ≈ 2900 物理 px）。
3. 保护集只容 3 个 → 必有一页「在屏但可回收」。
4. 预取（下一页 / 预热）需要空槽 → 只能回收那一页 →
   `ReaderRawTextures.acquireSlot` 选中它 → `onEvicted` →
   `RawPageImage._texture = null` → build 走 `_PagePreviewCanvas`（900 px 预览）。
5. 玩家滑回来 → 它又被保护 → `_prepare()` 60~80 ms 后重新出纹理。
6. 往复 ⇒ 页缝上的画面在「清晰 ↔ 糊」「有内容 ↔ 转圈」之间反复跳。
7. 保护集**只在阅读线换页时**重算：一次慢拖里同一页可能压着上百帧，
   期间新进视口的页一直不受保护，它唯一的槽随时被别的预取拿走。

---

## 3. 本轮改动

### 3.1 池子 4 → 5（`ReaderRawTextures.kt` / `reader_raw_texture.dart`）

三页可见 + 一页正在进入 = 4 个必须保护，再留 **1 个可回收**给预取。
这正是 4.29.6 那轮「保护 3 太松、保护 4 太满」两难的正解：**不是调保护数，是把池子加大一格**。
代价：多一个 1500×2401 的 SurfaceProducer ≈ +14 MB 图形内存。

### 3.2 保护集跟随视口，而不是只跟随阅读线（`_protectRawTexturesAround`）

- 触发条件增加**可见区间变化**（`_lastRawProtectFirst/_Last`），
  页缝压着不动、新页的上边缘滑进视口时也会重算；
- 排序改为「**在屏的优先**，其次离阅读线近的」，于是新进页在**还没进屏时**就被保护；
- 上限仍是 `poolSizeLimit - 1 = 4`，永远留一个空槽。

### 3.3 探针改为默认关闭（`reader_jitter_probe.dart`）

`enabled` 由 `jitter_flags.txt` 的 `probe=on` 决定，默认 **off**。
上一轮用户是在一个**每帧遍历所有页 render box** 的包上做的验收，
渲染的是带仪表的车 —— 该轮 `uiStalls=[16,11,34,10,10,13] ms` 里有多少是探针自己造成的，
已经无法区分。要测量就把 `probe=on` 写进开关文件，不需要重新构建。

---

## 4. 实测对比（同一台设备、同一套 adb 脚本、同一段漫画）

脚本：5 组往返 `input swipe 900 2700 900 600 1050` / 反向，共 10 次慢速长拖。

| 指标 | 4.31.3（改前） | 4.31.5（改后） |
|---|---|---|
| 页面进入视口时的内容 | 6 `tex` + **1 `prev`** | **7 `tex`**（0 糊、0 空白） |
| `tex->prev` 次数 | **14** | 10（且全部发生在屏外预取页） |
| `prev->tex` 次数 | 14 | 10 |
| 帧耗时 | p50=2 p99=3~6 | p50=2 p99=3~6（同水平） |
| 异常/内存告警 | 无 | 无 |

> 备注：`tex->prev` 没有降到 0 是预期的。留下的 10 次都发生在
> **还没进屏的预取页**上（`kindVisible=0`），用户看不见；进屏那一刻已全部带纹理。
> 屏外页被回收是正常的缓存行为，不该按「抖动」计。

---

## 5. 还没被证明的部分（下一轮从这里开始）

1. **这不一定是全部原因。** 用户说的是「画面抖动」，本轮修的是
   「页缝上清晰度/相位反复变化」。若换上新版仍然抖，那么剩下的只能是
   **帧节奏**（`DELTA` 那次数据里出现过 `d=47.31` 紧接 `d=-0.00` 的单帧停顿，
   但那次采样是 adb 合成输入 + 探针自带的 `uiStalls`，不可作为证据）。
2. **必须用真手指测。** 之前所有数据都是 `adb input swipe` 注入的，
   而 `input swipe` 只有 16 events/s、`input motionevent` ~33 events/s，
   在 144 Hz 面板上会天然制造每帧位移不均 —— 这个混淆从未被排除。
   下一轮若要复现，先开 `probe=on`，让用户自己用手指滑，再拉日志。
3. 上一轮建议的「录屏逐帧差分」仍未做（本机无 scrcpy/ffmpeg）。
   若能装 `scrcpy --record`，这是唯一能直接看到「抖的是哪一块、几像素」的手段。
4. `_PixelSnappedScrollController` 仍在（4.31.3 已证明它与症状无关），
   本轮未动。要删可以单独 A/B。

---

## 6. 交付前清理清单

探针**仍然保留**（这一轮还要用它验收），但它已经默认关闭。
等用户确认症状消失后：

1. 删除 `lib/foundation/reader_jitter_probe.dart`
2. 删除 `reader.dart` 的 import
3. 删除 `comic_image.dart` / `raw_page_image.dart` 里的 `noteKind` 调用
4. 删除 `raw_page_image.dart` 的 `preview` / `previewFull` 开关
5. `continuous_mode.dart`：删 `_sampleJitter` / `_trackJitterScrollDelta` /
   `_jitterScrollDelta` / `flush` 调用 / `ProbeRepaintBoundary` 挂载 / `texture` 开关；
   `_photoViewHost` 只留 `PhotoView` 分支
6. `_canUseRawPageTexture` 里的 `ReaderJitterProbe.flag('texture')` 一并去掉

---

## 7. 复现与测量（环境）

```bash
ADB=/c/Users/saber/AppData/Local/Android/Sdk/platform-tools/adb.exe
D=/storage/emulated/0/Android/data/io.github.kyosee.venera/files
# 打开探针（默认关）
MSYS2_ARG_CONV_EXCL='*' $ADB shell "printf 'texture=on\nsnap=on\nzoom=on\nprobe=on\n' > $D/jitter_flags.txt"
# 进入阅读器：首页历史封面 (270,680) → 详情页「继续」(1400,1465)
# 慢速长拖（本轮基准脚本）
for i in 1 2 3 4 5; do
  $ADB shell "input swipe 900 2700 900 600 1050"; sleep 1
  $ADB shell "input swipe 900 600 900 2700 1050"; sleep 1
done
```

统计口径：`grep -ac "tex->prev"`、`grep -aoE "ENTER [0-9]+:[0-9]+ kind=[a-z]+"`、
以及每次 scroll-end 汇总里的 `kindVisible` / `kindHidden`。
