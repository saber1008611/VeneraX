# VeneraX 4.36.2 — paint 阶段崩溃（画面跳一下又回来 + 换页顿）

## 一句话

不是调参、不是采样、不是调度。是**每帧在 Flutter 框架内部抛异常**，导致 `drawFrame` 中断、
画面停在上一个合成结果，下一帧再跳回来。

## 证据（设备实测，2026-11-24 16:18:35–16:19:06）

150 秒的稳态自动滚动日志里出现：

```
error Unhandled Exception 2026-11-24 16:18:35.813159
Null check operator used on a null value
#0  RenderSliverMultiBoxAdaptor.childMainAxisPosition (sliver_multi_box_adaptor.dart:660)
#1  RenderSliverMultiBoxAdaptor.paint (sliver_multi_box_adaptor.dart:728)
#2  RenderObject._paintWithContext
...
```

**4406 次，集中在 31 秒内 = 142 次/秒 = 每一帧一次。**

异常前一帧的 content extent：

```
16:18:35.708  max=252948.4   dMax=+70.71
16:18:35.812  max=97817.2    dMax=-155131.18     ← 整章高度，一次跌掉
16:18:35.813  error          Null check operator...
```

`_entries` 被重建、内容长度骤降 15.5 万像素（约 50 页），两个 `SliverList` 的子项列表当场对不上，
之后每帧都抛。

## 机制

`RenderSliverMultiBoxAdaptor.paint` 沿 `firstChild → childAfter` 链遍历，对每个 child 取
`_childScrollOffset(child)!`。当 child 的 render object 已经不在这个 sliver 的 `_childElements` 里，
`!` 炸掉，`drawFrame` 在此中断。

造成 child 链损坏的是两个机制同时生效：

1. **每个页面用 `GlobalKey`** —— 阅读器需要 `currentContext` 去测量、去 `ensureVisible`，所以
   `_itemKeys` 是 `Map<String, GlobalKey>`。
2. **两个 `SliverList` 都用 `findChildIndexCallback`** —— 让 sliver 在 `_entries` 变化时按 key
   找旧 child 的 index。

Flutter 对这两者只允许二选一。同时用时，pivot 或条目数一变，sliver 按 callback 给的 index
搬 element，而 `GlobalKey` 又独立地 `_retakeInactiveElement` 把 render object 从旧 parent 摘到
新 parent；`RenderSliverMultiBoxAdaptor` 的 `firstChild` 单链表不参与这次搬迁，于是 paint 拿到的
child 没有 `layoutOffset`。

## 为什么症状正好是「跳一下又回来」和「一格一格的顿」

| 症状 | 机制 |
|---|---|
| 上下跳一下又回来 | token paint 抛异常 → `drawFrame` 中断 → surface 保留上一帧合成 → 下一个正常帧把位置补回来 |
| 触控能感受到的顿 | 每抛一次都要走 `FlutterError.presentError` → 格式化 + 写日志文件，全在 UI 线程；对应 `ReaderFrames` 里 `overhead=11~19ms` 的那批慢帧 |
| 换页瞬间才出现 | 触发条件是 `_entries` 变化：跨章、下一章预加载完成、章节加载失败回滚 |
| 位置曲线始终完美 | `pixels` 真的没动；坏的是 paint，不是 layout offset |

## 改动

`lib/pages/reader/continuous_mode.dart`
- 删除两个 `SliverChildBuilderDelegate.findChildIndexCallback`
- 删除配套的 `_indexForKey` / `_itemIndexByKey`（只服务这两个 callback）

`GlobalKey` 保留（`_itemKeys` 的 `currentContext` 有 10 处使用者），由 `updateChildren` 自己按 key 复用。

## 实测对比（同机、同书、autoscroll=25）

| 指标 | 4.36.1（有 callback） | 4.36.2（已移除） |
|---|---|---|
| `Null check` 异常 | **4406 次 / 150 s** | **0** |
| 布局跳（anchor 帧对数 596/600） | — | **jumps=0** |
| 单帧最大位移 | — | 11.3 px（均速 5.6，正常双帧合并） |
| 慢帧率 | 2.81 / 千帧 | 2.15 / 千帧 |
| janky 帧 | 11 | 7 |
| p99 总帧时 | 4-7 ms | 6-7 ms |

测试覆盖了触发条件：页号 3→205，extent 出现 `+241639` 与 `-15382 / -15206 / -10956` 的
大幅增减，即跨章与章节预加载都发生过，异常仍为 0。

## 顺带修掉的探针

`ReaderMotionTrace` 增加锚点测量（每帧记录跨视口顶边那一页的屏幕 Y 与它的 pageKey），
报告里多一行：

```
ReaderMotion anchor frames=596/600 jumps=0 maxJump=0.0px avgJump=0px maxD=11.3px
```

`jumps` = `(dy 变化) + (pixels 变化)` 的非零帧数，即「位置没动但画面动了」的帧。
下次再有位置类抖动，这一行直接给答案，不用再猜。

## 仍未验证的部分

4.36.0 引入的纹理 1:1 解码（见 `HANDOFF-4.36.0.md`）保留：它消除的是另一个独立问题
（1.2267 倍非整数放大导致运动时每帧重采样）。本次没有回退它，因为一次只改一个变量。
若这一版不抖了，可以单独用 `tex1to1=off` 对比，决定要不要为省 50% 显存而放弃它。
