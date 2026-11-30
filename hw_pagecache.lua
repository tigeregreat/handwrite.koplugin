--[[--
页面墨迹蒙版缓存。

问题：`main.lua:paintTo` 是 ReaderView 的 view module 回调，阅读器每一次重绘
（翻页、开菜单、工具栏被墨迹压到时）都会把**当前页所有笔画**重新跑一遍
「B 样条 → 细分 → 逐像素抗锯齿」。页面上字越多，这一下越慢，用户感受到的就是
「写多了就卡」。

做法：把一页笔迹预先画进一张 8bit 覆盖率蒙版（0 = 透明，255 = 墨），重绘时用
`bb:colorblitFrom(mask, x, y, 0, 0, w, h, Color8A(墨色, 0xFF))` 一次合成。
colorblitFrom 把源像素的灰度当作 alpha、用传入颜色着色，有 C 快路径，正好等价于
原来逐像素的 `setPixelBlend(Color8A(gray, cov))`。
书写时新落的一笔只增量画进蒙版，所以补画一条不随页面已有笔迹变多而变慢。

限制（不满足就 `ensure()` 返回 nil，调用方退回原来的逐笔绘制）：
  * 灰度 8bpp 屏（彩色/4bpp 不用，颜色空间对不上）；
  * 正屏 rotation == 0（C 合成不处理旋转，和 toolbar 里 lightenRect 的限制一样）；
  * 同一页只用一种墨色（蒙版只有一个通道，混色无法用单色 tint 还原）；
  * C blitter 可用（否则会落到逐像素 Lua 循环，比不缓存还慢）。

缓存不参与持久化，也不改笔迹数据；它只是「怎么把已有笔迹画出来」的加速层。
]]
local Blitbuffer = require("ffi/blitbuffer")
local Device = require("device")

local PageCache = {}
PageCache.__index = PageCache

function PageCache.new(w, h, bbtype)
    return setmetatable({
        w = w or 0,
        h = h or 0,
        bbtype = bbtype,
        entries = {},
        spare = nil,      -- 最近一张作废的蒙版，重建时复用，避免反复 malloc
        disabled = false,
    }, PageCache)
end

--- 屏幕尺寸/像素格式变了（转屏、改分辨率）就整批作废重建。
function PageCache:geometry()
    local screen = Device.screen
    if not screen then return end
    local w, h = screen:getWidth(), screen:getHeight()
    local bbtype = screen.bb and screen.bb:getType() or self.bbtype
    if w ~= self.w or h ~= self.h or bbtype ~= self.bbtype then
        self.w, self.h, self.bbtype = w, h, bbtype
        self.entries = {}
        self.spare = nil
    end
end

--[[--
当前环境能不能用蒙版合成。任何一项不满足都退回逐笔绘制，宁可慢一点也不能画错。
]]
function PageCache:capable(bb)
    if self.disabled then return false end
    self:geometry()
    local screen = Device.screen
    bb = bb or (screen and screen.bb)
    if not bb or not self.bbtype then return false end
    if not screen or type(screen.getRotationMode) ~= "function" then return false end
    if screen:getRotationMode() ~= 0 then return false end
    if type(bb.colorblitFrom) ~= "function" then return false end
    if type(bb.canUseCbbTogether) ~= "function" then return false end
    -- Color8A 在 LuaJIT 下可能是可调用的 ctype 构造器（type 为 cdata），只要求存在
    if not Blitbuffer.Color8A then return false end
    local white = Blitbuffer.COLOR_WHITE
    if type(white) ~= "number" or white ~= 0xFF then return false end
    return true
end

function PageCache:count()
    local n = 0
    for _ in pairs(self.entries) do n = n + 1 end
    return n
end

function PageCache:invalidate(page)
    local e = self.entries[page]
    if e then
        self.spare = e.mask      -- 留着下次重建时复用（fill(0) 即可）
        self.entries[page] = nil
    end
end

function PageCache:invalidateAll()
    self.entries = {}
    self.spare = nil
end

--- 只保留给定页码的缓存（翻页后留当前页 + 刚离开的上一页，最多两张）。
function PageCache:keepOnly(pages)
    for p in pairs(self.entries) do
        if not pages[p] then self.entries[p] = nil end
    end
end

--[[--
取一页的蒙版；没有就现画一张。

strokes 是这一页已有的笔画（不含正在写的那一笔）；renderer 需要提供
`drawCoverage(bb, stroke)`，把一条笔画以「白色 = 覆盖」的方式画到蒙版上。
同页出现第二种墨色时返回 nil —— 调用方应该退回逐笔绘制。
]]
function PageCache:ensure(bb, page, strokes, shade, renderer)
    self:geometry()
    if not self:capable(bb) or not strokes or #strokes == 0 then return nil end

    local old = self.entries[page]
    if old then
        if old.shade == shade and old.n == #strokes then return old end
        -- 数据变了而调用方没来得及作废（比如撤销）：就地重建
        self.entries[page] = nil
    end

    for i = 1, #strokes do
        if (strokes[i].s or 1) ~= shade then
            self.spare = (old and old.mask) or self.spare
            return nil
        end
    end

    local mask = (old and old.mask) or self.spare
    if mask and (mask:getWidth() ~= self.w or mask:getHeight() ~= self.h) then
        mask = nil
    end
    if mask == self.spare then self.spare = nil end
    if not mask then
        mask = Blitbuffer.new(self.w, self.h, self.bbtype)
    end
    mask:fill(0)
    for i = 1, #strokes do
        renderer:drawCoverage(mask, strokes[i])
    end
    local e = {
        mask = mask,
        w = self.w,
        h = self.h,
        shade = shade,
        n = #strokes,
    }
    self.entries[page] = e
    return e
end

--- 新落的一笔增量画进蒙版。调用方必须在把它加进 store **之前**调用，且每条只调一次，
--- 否则 ensure 重建时会重复计数。
function PageCache:draw(e, stroke, renderer)
    if not e or not stroke then return end
    renderer:drawCoverage(e.mask, stroke)
    e.n = e.n + 1
end

--[[--
把蒙版合成到 bb。成功 true；失败 false（调用方必须走逐笔绘制）。

失败多半是这台设备没有 C blitter（逐像素循环会慢到没法用），直接永久停用缓存，
免得每次重绘都撞一次。
]]
function PageCache:blit(bb, e, x, y, tint)
    if not e or not self:capable(bb) then return false end
    if not bb:canUseCbbTogether(e.mask) then
        self.disabled = true
        return false
    end
    local ok = pcall(function()
        bb:colorblitFrom(e.mask, x or 0, y or 0, 0, 0, e.w, e.h,
                         Blitbuffer.Color8A(tint, 0xFF))
    end)
    if not ok then self.disabled = true end
    return ok
end

return PageCache
