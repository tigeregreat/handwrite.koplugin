# CODEBUDDY.md

This file provides guidance to CodeBuddy Code when working with code in this repository.

## 项目性质

KOReader 插件，纯 Lua，无第三方依赖、无构建产物。给 Kindle Paperwhite 5（2021，1236×1648，无手写笔）提供书页手指批注和空白手写本。目标运行时是 **KOReader v2026.07.2**，目前只在 PW5 上实测过；刷新波形、触摸接管等行为都带平台相关性，改动热路径时要考虑这点。

仓库根目录就是插件目录，KOReader 要求最终路径为 `koreader/plugins/handwrite.koplugin/main.lua`。UI 文案和代码注释均为中文，改动请保持一致。

## 常用命令

本仓库没有 Makefile、依赖清单、CI 或测试套件；本机也没有安装 `lua` / `luac` / `luajit`。不要编造不存在的构建或测试命令。

- **语法检查**（需自行准备 Lua 5.1/LuaJIT）：`luac -p *.lua`；只查单文件用 `luac -p main.lua`。
- **离线试跑**：`hw_ink.lua` 和 `hw_store.lua` 不 require 任何 KOReader 模块，可用独立 Lua 解释器加载后直接调用 `Ink:compute/newState/push/finish`、`Store.new/hit` 等；`hw_render.lua` 起需要 KOReader 的 `ffi/blitbuffer`，只能在设备或 KOReader 模拟环境里跑。
- **部署与验证**：把整个 `handwrite.koplugin` 目录拷入 `koreader/plugins/`，重启 KOReader → 更多工具 → 手写笔记 → **诊断信息**（设备、屏幕、触摸接管、可用波形、笔数、版本号都在这里）；崩溃时看 `koreader/crash.log` / `koreader/verbose.log`。子模块用 `require("hw_capture")` 这类扁平路径加载，依赖 KOReader 把插件目录加入 `package.path`。
- **版本号**：`_meta.lua` 的 `version` 是唯一真相源；`main.lua` 的 `VERSION()` 有硬编码兜底值，升版本时两处同步，并更新 README 的更新日志。

## 架构总览

### 入口与生命周期（`main.lua`）

`Handwrite` 是 `WidgetContainer`，同时注册成 ReaderView 的 view module（`registerViewModule("handwrite", self)`）和主菜单项。它持有全部可变状态：书写开关、触点表、当前笔画、工具栏与虚浮窗状态、刷新 Governor、Store。

- `init()` 从 `G_reader_settings` 读全部偏好项；阅读器里从 `doc_settings` 的 `handwrite_ink` 恢复 `Store.new(saved.pages)`，并初始化 `PageCache` 与会话级 `sealed` 表；注册 Dispatcher 动作（`handwrite_toggle` / `eraser` / `undo` / `toolbar` / `notebook`）和主菜单。
- `onSaveSettings()` 在关闭文档时把 `pages` 和 `layout = "WxH"` 写回 sidecar。途中落盘走 `markDirty → flushNow` 两级：`markDirty()` 只置 `dirty` 并用 `flush_seq` 代号排一次 `UIManager:scheduleIn(FLUSH_IDLE_DELAY)`，新的一次会作废旧任务；攒到 `FLUSH_MAX_STROKES` 就立即 `flushNow()`。`flushNow()` 是唯一真正写盘的地方（`onSaveSettings + flush`），`teardown / onSuspend / setDrawing(false) / 主动清除` 都必须调它。**不要在书写路径上直接调 `doc_settings:saveSetting`** —— 它会序列化整本书的笔迹表。`layoutKey()` 变化时会提示旧笔迹错位。
- `setDrawing()` 是核心开关：开启才 `Capture:install()`，关闭则 `abortStroke → Capture:remove → resetContacts → finishErase(false) → flushNow → gov:close`，并按 `full_mode` 决定是否整屏刷新。工具栏可见是书写的前提，隐藏工具栏必然停写。

### 模块职责

| 文件 | 职责与关键接口 |
| --- | --- |
| `hw_capture.lua` | 包装 `Device.input.gesture_detector.feedEvent`，只在书写期安装。`install(handler)` / `remove()` / `toScreen(x,y)`。handler 返回 `true` = 放行手势给 KOReader，`false` = 吞掉。原始坐标是旋转前的，`toScreen` 处理四个方向；handler 出错时一律放行，避免设备卡死。 |
| `hw_ink.lua` | 纯计算的美化引擎：**指数平滑 → 二次 B 样条 → 沿弧长细分 → 速度算半径 → 锥形胶囊**。因果流式：`newState / push / finish` 增量吐段，`compute(s, out)` 走同一条路重算整笔。`Ink.PRESETS` 三档笔锋，`applyPreset(i)` 改单例参数。输出扁平数组 `{n, x0,y0,r0,x1,y1,r1, ...}`（每段 6 个数）。半径不落盘。 |
| `hw_render.lua` | 光栅化：逐像素算到中心线距离 → 覆盖率（1/64 档，预生成 `Color8A` 缓存），无多边形接缝。`capsuleRange` 只画指定段区间，`segBBox` 给局部刷新取框，`feedStep` 封装「推点 + 画新段」，`stroke` 是整笔重放入口（可传 `skip_finish`，还原书写中途的当前笔），`segment/dot` 是美化关闭时的等宽兜底。**所有入口必须先 `clipBox`**：`blitbuffer:setPixelBlend` 不检查越界。 |
| `hw_refresh.lua` | EPDC 刷新调度。`Refresh.MODES`：gray（UI/AUTO，45ms，默认）、clean（REAGL，200ms）、fast（DU，0ms，会把灰阶压成 1bit）；`FALLBACK` 中 gray 刻意排除 `refreshFast`。`Governor:new{mode_key, sync, now_ms}` 做脏矩形合并 + 节流 + UIManager 停手补刷；`touch / flush / finish / open / close`。`finishKind()` 让极速档在抬笔时临时改用灰阶。`sync(x,y,w,h)` 供离屏画布在刷新前把像素抄进 framebuffer。 |
| `hw_pagecache.lua` | 页面墨迹蒙版缓存。把一页笔画烘成 8bit 覆盖率蒙版（0=透明，255=墨），重绘时 `bb:colorblitFrom(mask, ..., Color8A(墨色,0xFF))` 一次合成（C 快路径，源灰度当 alpha）。`ensure(bb, page, strokes, shade, renderer)` 按需烘焙、`draw(e, stroke, renderer)` 增量追加、`blit(...)` 合成、`invalidate/keepOnly` 管理。仅在灰度 8bpp、竖屏（rotation 0）、同页单色、`canUseCbbTogether` 为真时启用，否则返回 nil，调用方退回逐笔绘制。 |
| `hw_store.lua` | 按页稀疏表 `pages = {[page] = {stroke, ...}}`，stroke 为 `{n, w, s, x1,y1, ...}`，只允许数字/数组，因为要直接进 sidecar。`add/pop/removeAt/clearPage/hit`；`hit` 从后往前按**点**判定，模拟「擦掉最上面一笔」。 |
| `hw_toolbar.lua` | 正常 KOReader widget，浮在 ReaderUI 上。可长按拖动（`MovableContainer`）；虚浮窗折叠态只画右下角半透明「笔」胶囊（`blendPill` 逐行混合），旁边另有一枚「刷」胶囊。折叠时挂 `widget.alpha = PILL_ALPHA` 强制下层重绘，保证半透明混在最新背景上。`handleEvent` 把输入转发给 `windowBelow()`，否则工具栏会挡住菜单点击。 |
| `hw_notebook.lua` | 全屏空白手写本，与书页手写共用 Capture / Store / Ink / Render / Governor，但用**离屏画布** `self.bb`（与 `Screen.bb` 同类型），笔迹只在内存，显式存 PNG 才落盘。页码是稀疏表，必须用 `maxPage()` 而不是 `#pages`。`Governor` 的 `sync` 在每次局部刷新前 `blitFrom` 到 framebuffer；PNG 用 `Screen:shot()`。 |

### 一次落笔的数据流

1. `Capture` 收到一个触摸帧（一帧里可能同时有按下、移动、抬起——墨水屏刷新阻塞主线程时事件会积压）。`main.lua:onTouchFrame` 按 slot 仲裁：单指、起点不在工具栏 → 吞掉手势并书写；起点落在工具栏（含刷新胶囊）→ 整段放行；第二根手指落下 → `abortStroke()` 并整段放行；写到一半划到工具栏 → `endStroke()` 后把 `draw_slot` 置为 `SUSPENDED = -1`。`passthrough` 一旦锁定持续到触点全部抬起；返回 `emit or was_passthrough`，保证 tap/swipe 产生的**抬起帧**也被放行（否则按钮点不动，参考 fingerink ADR-8）。双指原地 tap（位移小于 `TWO_FINGER_TAP_SQ`）额外触发 `GotoViewRel 1` 翻页。
2. `startStroke / addPoint / finishBeauty`：笔画结构 `{n, w, s, x, y, ...}`，位移平方小于 `MIN_MOVE_SQ` 不记点。书写时只画**最新一两段**胶囊，`refreshBox` 把脏矩形交给 Governor，并调用 `uncoverBar` 处理被墨迹压住的工具栏：展开态直接把按钮栏画回 framebuffer（避免触发阅读器整页重绘），折叠态小胶囊仍走 `UIManager:setDirty`（半透明必须和下层一起重绘）。
3. 抬笔 `endStroke`：`Ink:finish` 补上样条尾部（终点取相邻控制点中点，会滞后半个采样点），强制刷新；先 `page_cache:ensure + draw` 把这一笔增量烘进当前页蒙版（要在 `Store:add` 之前，否则会烘两遍），再 `Store:add`、`markDirty` 延迟落盘，按 `full_mode` 决定是否整屏刷新。`abortStroke` 放弃当前笔并整笔重绘。
4. 橡皮 `eraseAt`：`Store.hit` 命中后 `removeAt`，然后 `markErased` + `markDirty`。重绘走 `ERASE_WINDOW`（150ms）节流窗口：`openEraseWindow` 立刻 `invalidate + repaint` 一次，窗口内的删除只置 `erase_more`，窗口到期若还在擦就再开一个。手势结束（触点归零、`setDrawing(false)`、`teardown`）必须 `finishErase`，否则会残留一个待重绘窗口，且不会有那一次清残影的整屏刷新。**不要改回「每删一笔就 repaint("full")」**：滑擦会变成连续整页重烘加连续黑闪。
5. `paintTo`（阅读器换页/重绘）先用 `hw_pagecache` 的整页蒙版一次合成，失败才逐笔 `Ink:compute + Render.stroke`；书写中途重绘时再补画 `self.stroke`（`skip_finish=true`）。`notePageChange` 在这里检测翻页并锁定上一页。`Notebook:renderPage`（换页/导出）仍走逐笔重绘，没有接缓存。

### 两条绘制路径必须逐像素一致

这是手写模块最重要的不变量：书写增量和换页重绘不能出现「抬手时跳变」。因此 `Ink:newState` 把起笔圆头作为输出流的**第一段**退化胶囊（而不是调用方另画一个），`Ink:finish` 在抬笔时补出收尾段，`compute()` 内部完全复用 `push/finish`。半径只由历史速度决定，不存进 sidecar；重绘时重算即可。新增或修改美化算法时必须维持这个性质，并注意渲染端每个入口的包围盒裁剪。

蒙版缓存是第三条绘制路径，必须和上面两条等价：蒙版存的是**覆盖率**（白 = 覆盖），`colorblitFrom` 用源灰度当 alpha、`Color8A(墨色, 0xFF)` 当 tint，混合公式与 `setPixelBlend(Color8A(墨色, cov))` 相同（边界可能有 ≤1/255 的舍入差）。因此同一页只能缓存**单一墨色**；混色页面直接放弃缓存。`Ink:compute` 的 `skip_finish` 只用于「书写中途还原当前笔」，不能用于最终重绘，否则会少收尾半段。

### 刷新与性能约束

KPW5 上 `Screen:refreshFast` 是 DU 波形且带 `FORCE_MONOCHROME`，会把抗锯齿灰阶压白；`refreshPartial` 是 REAGL，会阻塞两次。所以默认热路径用 `refreshUI`（AUTO/GC16，16 级灰阶、非阻塞），脏矩形合并后最多 45ms 发一次 EPDC 更新；落笔、抬笔、手指停住三个时刻不看节流。被节流的只是「送上屏幕」，像素始终实时写进显存。

热路径硬约束：**零分配**（覆盖率量化 64 档、预生成 `Color8A`）、**只画新增段**（开销不随笔画长度累积）、**不逐点发刷新**、**重绘不逐笔重算**（走页面蒙版）、**书写与擦除过程中不碰磁盘**（`markDirty` 只排延迟任务）。关掉「优化字迹」走等宽 `Render.segment` 是最省 CPU 的兜底路径，任何性能回退先量这条基线。

真正的「写多了就卡」有三个独立来源，排查时别只看渲染：① 每次重绘重算整页笔画（已由 `hw_pagecache` 解决）；② `doc_settings:flush()` 序列化整本书的笔迹表（已由 `markDirty` 延迟落盘解决）；③ 擦除时逐笔 `invalidate + repaint("full")`（已由 `ERASE_WINDOW` 节流解决）。②③ 都跟渲染无关，改渲染参数是治不好的。

「翻页后锁定上一页」是纯会话状态：`self.sealed` 只记本次打开期间离开过的页码，不进 sidecar，也不删笔迹；`main.lua:pageLocked` 在 `onContactPoint` / `eraseAt` / `undo` 三处拦截。它和缓存相互独立——缓存始终开启，锁定只决定能不能改。

### 设置与持久化

- 全局偏好：`G_reader_settings`，键名前缀 `handwrite_`（宽高、墨色、栏位置/缩放、虚浮窗延迟、刷新模式 `handwrite_refresh_mode`、美化开关与档位、整屏刷新时机、翻页锁定 `handwrite_freeze_prev`）。`hw_refresh.loadModeKey()` 会把旧版 `handwrite_fast_refresh == false` 迁移到 `clean` 档。`handwrite_freeze_prev` 只控制锁定，页面缓存不受它开关。
- 书内笔迹：该书的 `.sdr/metadata.*.lua` 中键 `handwrite_ink = {layout = "WxH", pages = ...}`。卸载插件不删数据，要用菜单「清除整本书笔迹」。
- 导出目录：`DataStorage:getFullDataDir() .. "/notes/handwrite"`，书页用 `Screen:shot` 抓当前屏，手写本用 `savePageAs` 先把离屏画布铺满 framebuffer 再 shot。
- 诊断信息在 `main.lua:addToMainMenu`，排查刷新问题时先核对里面实际落到的波形名；`.github/ISSUE_TEMPLATE/bug_report.md` 要求用户附这张截图。
