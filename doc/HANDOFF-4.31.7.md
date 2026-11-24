# 4.31.7 —— 连续阅读「页缝抖动」第四轮

## 本轮结论（两条，都已闭环）

### 1. 我上一版自己引入的回归：强制开启指针事件重采样

4.31.6 在阅读器 `initState` 里加了：

```dart
WidgetsBinding.instance.resamplingEnabled =
    ReaderJitterProbe.flag('resample', fallback: true);   // 缺省 true —— 错
```

Flutter 这一侧的实现（`packages/flutter/lib/src/gestures/binding.dart`）：

| 参数 | 值 | 后果 |
|---|---|---|
| `samplingOffset` | `-38ms`（硬编码） | 采样点固定落后呈现 38ms |
| `_samplingInterval` | `16667µs`（硬编码） | 重采样由**它自己的定时器**驱动，不跟帧 |
| 平台默认 `resamplingEnabled` | `false`（框架内无任何赋值点） | 本来就不该开 |

在 144Hz 面板（帧间隔 6.94ms）上，滚动偏移的更新时刻与读取它的那一帧无关：
有些帧读到旧偏移、下一帧补两份。**每一帧都画在了错的位置上，持续一帧。**

实测（同一页面 / 同一段漫画 / 同一套动作 / 同一个 APK，只翻这一个 flag）：

| `resample` | 采样帧 | 布局残差帧数 | 最大残差 |
|---|---|---|---|
| on | 4602 | **948** | 77.85 px |
| off | 6881 | **0** | 0.00 px |

修复：删掉 flag 读取，改为**显式置 false** 并写明原因，任何后续 A/B 都无法再打开。

### 2. 页面进屏仍是糊的 / 在屏纹理被回收（这是 4.31.5「还抖」的账）

4.31.5 时 `resample` 是关的（那段代码还不存在），所以用户那次「还抖」不是第 1 条。
4.31.5 的实测账：

| 指标 | 4.31.5/4.31.6（池 5） | 4.31.7（池 6） |
|---|---|---|
| 进屏时是 900px 预览 / 转圈 | 10 / 67 次（15%） | **0 / 10 次** |
| 在屏页面 `tex->prev` | 23 次 | **0 次** |
| 单页一次拖动内被回收 | 最多 6 次 | 最多 1 次（且为屏外页） |
| 布局残差 `geom` | 0 | 0 |

原因：池 6 槽、保护集上限 `poolSizeLimit-1=5`，只剩 1 个空槽给预取；而 sliver
的 `cacheExtent` 是 `preCacheCount` 屏（默认 4），每张都要抢槽。可见页请求渲染
时那唯一空槽正被预取占着 ⇒ 原生回 `busy` ⇒ 该页掉回预览图 ⇒ 几十毫秒后长回纹理。

修复：
- `ReaderRawTextures.kt` `POOL_SIZE` 5 → **6**（约 +14MB 纹理内存）
- `reader_raw_texture.dart` `poolSizeLimit` 5 → **6**（必须与 Kotlin 同步）
- 保护集上限 `poolSizeLimit-1` → **`poolSizeLimit-2`**，即 4 个受保护、留 **2** 个空槽

## 已验证「不是原因」的项（避免下一轮重复挖）

| 项 | 证据 |
|---|---|
| 滚动位置算错 | `reverse=1` 次；成对位移之和恒等于两帧滚动量 |
| 行高/总长度变化 | `size` 仅 8 次且 ≤0.91px；`extentChanges` 与抖动不同时刻 |
| 父级 Transform / 缩放 | `VIEW` 事件 0 次 |
| 帧耗时 / 掉帧 | `p99 ≤ 9ms`、`janky=0` |
| 像素对齐没生效 | `2522.2 × 2.325(dpr=372/160) = 5864` 整数 —— 是生效的，只是日志打一位小数误导 |
| 录屏逐帧位移 | 作废：`screenrecord` 帧间隔 9.2~17.1ms 乱跳 |

## 交付状态

- 版本 `4.31.7+752`，arm64-v8a release，已装到设备，`probe=off`（生产配置）
- **未提交、未推送**
- 探针仍在代码里（`reader_jitter_probe.dart` + 调用点），默认关闭；验收通过后按下方清单删除

## 探针清理清单（验收后执行）

1. `lib/foundation/reader_jitter_probe.dart` 整文件删除
2. `lib/pages/reader/continuous_mode.dart`：
   - `ReaderJitterProbe.flag('texture' / 'snap' / 'zoom')` 三处改为常量 true
   - `applyContentDimensions` 覆写（`noteExtent` 那一段）
   - `_schedulePositionResolve` 里的 `_sampleJitter()` 与 `PerfProbe.sync('posSettle', ...)`
   - `_protectRawTexturesAround` 里的 `_lastRawProtectFirst/_lastRawProtectLast`
3. 删掉设备上 `Android/data/io.github.kyosee.venera/files/jitter_flags.txt`
4. `pointerResampling` 那段保留 —— 它是**正式行为**（钉死 false），不是探针
