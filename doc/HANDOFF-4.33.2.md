# 4.33.2 — 纹理池活锁导致的残余抖动

## 上一版留下的现象

4.33.1 之后用户反馈：「画面抖动得到了改善，但还是会有，只是抖动没那么强烈了」。

改善本身说明纹理预取那条线是对的：4.33.1 把「想要」和「保护」拆开，让页在进入
视窗前就开始上传，可见的 `preview -> texture` 替换从每章节十几次降到接近零
（本次日志 16 次，其中 4 次是刚进阅读器的首屏页、无法避免，其余集中在两次
快速滑动跨越预取窗口的时刻）。

剩下的抖动更轻、也更「平均」，不集中在页进出视窗的那一下 —— 这个特征提示它不
在位置上，而在**帧时间**上。

## 日志证据

`build/logs-4331.txt`，一段 10 秒的均速滑动（2026-11-24 14:03:33 ~ 14:03:42）：

```
13:59:16 ... 同一页 tex 两次（间隔 1.3 s）
14:03:39.535 tex page=...2319400099 onScreen=true  id=406
14:03:40.430 tex page=...2319400099 onScreen=true  id=413
14:03:41.264 tex page=...2319400099 onScreen=true  id=421
14:03:42.018 tex page=...2319400099 onScreen=true  id=427
```

同一页在 2.5 秒内拿到 4 个不同的 textureId。按页统计整段日志：

| 上传次数 | 页 |
|---|---|
| 21 | 1675142297230106 |
| 21 | 1675142302380103 |
| 20 | 1675142325120150 |
| 20 | 1675142330510162 |
| 17 | 1675141928290169 |
| … | 共 509 次 `tex`，覆盖约 40 页 |

6 个 key 以约 1.2 秒一轮的速度无限循环：`tex 382/383/384` → `lost` → `tex
385/386/387` → `lost` → … 一直到 `id=432`。所有这些 `lost` 都是 `onScreen=false`，
所以屏幕上没有出现内容变化 —— 这解释了两件事：

1. 为什么 `ReaderKind` 的可见切换数已经很低了，抖动却还在；
2. 为什么抖动变「轻」了却没消失：它是一个持续的低强度干扰，不是一次跳变。

每一轮都是 6 次完整的 `ImageDecoder.decodeBitmap`（1500×2394 硬件位图，单次
约 100~300 ms）加 6 次 `scheduleFrame`，全部白做。

## 机理

`ReaderRawTextures.acquireSlot` 在池满时踢掉 `lastUsed` 最老的非保护槽。而
4.33.1 让保护集之外的 `wanted` 页也能上传，`wanted` 窗口是 6 个 key，池也是 6
槽（4 个保护 + 2 个空槽）。于是：

1. `wanted` 窗口里的 A 被上传，占满最后一个空槽；
2. 窗口前移，新页 B 需要槽 → 踢掉 A（A 不是 protected）；
3. A 的 `RawPageImage` 收到 `onEvicted`，`_texture = null`，
   `_fallback = _pool.isProtected(A)` = false；
4. `_onPoolChanged` 末尾的条件成立（`isWanted(A)` 仍为 true）→ `_prepare()`
   → 重新解码 A → 踢掉 C；
5. C 重复 3~4。

稳态就是 6 个页围着 6 个槽转圈。`busy` 那条 120 ms 重试路径还会给这个循环加速：
非保护页遇到满池只会立刻再来一次。

## 修复

`ReaderRawTexturePool` 新增 `_evictedAt` 与 `canStartUpload(key)`：

- 被 native 回收过的 key 记录时间；
- `canStartUpload` = `isWanted(key)` **且**（是 protected **或** 从未被回收过）。

含义：池满时被挤掉的预取页不再自动重来 —— 池当时就是满的，第二次尝试只能挤掉
别人。它等自己被提升为 protected，那一刻 `setProtectedKeys` 会把它的记录清掉，
允许重新上传（此时池子会为它腾位置，因为它在保护集里）。

`RawPageImage` 三处门槛改用 `canStartUpload`；`busy` 重试对非保护页直接放弃
（改由保护集提升时经 `_onPoolChanged` 唤醒）。

## 预期与验证

重跑同一段滑动，判据是**同一页的 `tex` 次数**：

- 修复前：单页 13~21 次，整段 509 次
- 预期：单页 1~2 次（跨页时二次上传是正常的），整段应与页数同量级

同时 `ReaderMotion` 的 `dtMax` 应明显下降（上一段有 27.8 / 34.7 ms 的长帧），
`longGaps` 从 3~6 降到 0~1。

## 探针清理清单（下一轮若收工）

- `lib/foundation/reader_jitter_probe.dart`：`ReaderJitterProbe`（保留，默认关）、
  `ReaderMotionTrace`、`ReaderFrame` / `ReaderExtent` / `ReaderPixel`
- `lib/pages/reader/continuous_mode.dart`：`_traceMotion` / `_scheduleMotionTrace`、
  `_motionTraceScheduled`、`_scrollDirection`（方向预取要留）、`_SmoothScrollShift`（已废）
- `lib/pages/reader/raw_page_image.dart`：`_noteKind` / `_isOnScreen`
- 设备上 `jitter_flags.txt` 的 `probe` / `even` / `snapMoving` / `kind` / `motion` 开关
