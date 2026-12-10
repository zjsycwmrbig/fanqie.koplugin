local M = {
    _mark = "_fanqie_patch",
    _mark_link = "_fanqie_patch_link",
    -- 导航补丁（ReaderPaging & ReaderRolling）版本化标记：
    -- 升级时改变此值即可强制重新安装，无需改动 _mark / _mark_link。
    -- v3: 回退向前翻页拦截（前天版本逻辑），仅保留向后翻页的上一章拦截
    -- v4（v2.16.23）：边界判据从「调完原函数前后位置没变」换成 crengine 的
    --   物理关系 `document:getPrevPage(page) == 0`，并且**先判后调**（命中就
    --   提前返回，不再先让 crengine 白做一次翻页 + 重绘）。
    --   🔴 必须换标记：老设备上 v3 已经是 true，不换的话 `install()` 首行
    --   `if verifyPatched() then return end` 直接返回 ⇒ 新判据永远装不上，
    --   症状与没升级一模一样（v2.16.21 的 _mark_link_v2 同一个坑）。
    _mark_nav = "_fanqie_patch_nav_v4",
    -- v2.16.21：段评拦截从「只拦 onGotoLink」升级为「onTap 主拦 + onGotoLink 兜底」。
    -- v3：短按穿透正常翻页，改为长按标签或其右侧至屏边热区触发段评（与起点插件手势一致）。
    _mark_link_v2 = "_fanqie_patch_link_v3",
    _mark_hold = "_fanqie_patch_hold_v1",
}

local H = require("fanqie.helper")

M.verifyPatched = function(modname)
    if modname == "ReaderLink" then
        local ReaderLink = require("apps/reader/modules/readerlink")
        return ReaderLink[M._mark_link_v2] == true
    end
    -- 默认检查所有补丁是否都已安装
    local ReaderToc = require("apps/reader/modules/readertoc")
    if ReaderToc[M._mark] ~= true then return false end
    local ReaderLink = require("apps/reader/modules/readerlink")
    if ReaderLink[M._mark_link_v2] ~= true then return false end
    local ok_h, ReaderHighlight = pcall(require, "apps/reader/modules/readerhighlight")
    if ok_h and ReaderHighlight and ReaderHighlight[M._mark_hold] ~= true then return false end
    -- 导航补丁（ReaderPaging & ReaderRolling）— 版本化检查
    local ReaderPaging = require("apps/reader/modules/readerpaging")
    if ReaderPaging[M._mark_nav] ~= true then return false end
    local ReaderRolling = require("apps/reader/modules/readerrolling")
    if ReaderRolling[M._mark_nav] ~= true then return false end
    return true
end

M.is_plugin_disabled = function()
    if G_reader_settings and G_reader_settings.readSetting then
        local plugins_disabled = G_reader_settings:readSetting("plugins_disabled")
        if plugins_disabled and plugins_disabled["fanqie"] == true then
            return true
        end
    end
    return false
end

--- 判断一个文档路径是不是「番茄缓存目录里的章节文件」。
--
-- 🔴 v2.16.21 修：以前只认路径里有没有 `/fanqie/`，**对真实缓存文件恒为假**。
--    真实路径由 `Content.book_cache_dir()` 决定：
--        <cache_dir>/<book_id>/chapter_<item_id>.html
--    其中 `cache_dir` 默认是 `<koreader>/fanqie/cache`（**小写** fanqie，来自
--    DataStorage 的插件数据目录），但用户在设置里改过下载目录后会变成任意路径
--    （真机日志里出现的是 `/mnt/us/番茄小说/7544766518324644889/chapter_xxx.html`）。
--    `file_path:lower()` 之后 `番茄小说` 不会变成 `fanqie`，于是：
--        · ReaderToc / ReadHistory / 翻页 / 段评链接 **全部补丁**的守卫都为假；
--        · 症状就是「补丁装上了、标记也是 true，可一个都不生效」——
--          v2.16.20 之前段评拦截从来没命中过（日志里零条 onFanQieParaReview）。
--
--    改成**结构判据**，不依赖目录名、也不依赖大小写：
--        ① 尾部是章节文件名 `.../chapter_<item_id>.html`（与
--           `state.book_id_from_path` 同一口径）；
--        ② 其父目录名满足书号形状（`basename_safe` 只保留 [%w%._-] ⇒ 纯数字 /
--           字母数字）。
--    只要满足这两条，就是番茄写出来的章节文件；用户自己丢在别处的
--    `chapter_x.html` 不会凑成「父目录像书号 + 文件名像章节」的形状，也不会被
--    误判成番茄章节，所以宁可用结构判据也**不**去读全局 settings
--    （补丁在 require 阶段没有插件实例，读 settings 会引入 KOReader-版本相关的
--     依赖，而且拖慢每次翻页/点链接）。
--- @param file_path string|nil
--- @param instance table|nil  ReaderToc / ReaderLink / ReaderPaging 等（取 .ui）
--- @return boolean
local is_fanqie_path = function(file_path, instance)
    if instance and instance.document and instance.document.file then
        file_path = instance.document.file
    end
    if not H.is_str(file_path) or file_path == "" then
        return false
    end
    -- 兼容 Windows 风格分隔符（真机是 Unix，但回归桩/开发机可能用 \）
    local normalized = file_path:gsub("\\", "/")
    if not normalized:match("/chapter_[^/]+%.html$") then
        return false
    end
    local parent = normalized:match("/([^/]+)/chapter_[^/]+%.html$")
    -- 书号经 basename_safe 后只含 [%w%._-]；要求至少 6 位，避免 `/a/chapter_b.html`
    -- 这种人工构造路径被误判。
    return parent ~= nil and #parent >= 6 and parent:match("^[%w%._-]+$") ~= nil
end

-- ===========================================================================
-- 「当前位置是不是整个文档的开头」——翻到上一章的唯一判据
-- ===========================================================================
-- 🔴 v2.16.23 换掉了老判据 `old_pos == 1 and old_pos == new_pos`（先调原函数、
--    再比较调用前后的位置）。它有三个毛病：
--
--   ① **位置比较不可靠**。`current_page` 在文档刚加载、`view` 还没首绘时是
--      nil；老代码 `nil == nil` 成立 ⇒ 这时候任何一次「上一页」都会被当成
--      「到章首了」，白跳一章。`getTopPage() == 1` 同样不等价于「文档开头」：
--      page_scroll（连续滚动）模式下它和物理页不是一回事。
--   ② **时序反了**。先调 `original_onGotoViewRel` 再判断，等于在文档开头先让
--      crengine 做一次注定翻不动的翻页（内部还要 `setPagePosition` /
--      `_gotoPage` / 派 PageUpdate），然后才去打开上一章——多一次重绘，
--      而且是在「马上要换文档」的状态里做的。
--   ③ 语义不直白：代码写的是「第一页」，实际判的是「位置没变」。
--
--    现在直接用 crengine 自己的物理关系：`document:getPrevPage(page) == 0`
--    就是「这一页前面没有页」，KOReader 自己也这么判首页
--    （frontend/apps/reader/modules/readerpaging.lua:808）。
--    取不到 `getPrevPage`（老 crengine）时才退回「第 1 页」。
local function prev_page_of(doc, page)
    if type(page) ~= "number" then return nil end
    if type(doc.getPrevPage) ~= "function" then return nil end
    local ok, prev = pcall(doc.getPrevPage, doc, page)
    if not ok or type(prev) ~= "number" then return nil end
    return prev
end

--- ReaderPaging（有物理页的文档，如 PDF）是否已在文档开头。
--  ⚠️ 对番茄这种 HTML/crengine 文档，`ui.paging` 根本不注册
--  （readerui.lua 只在 `document.info.has_pages` 时注册 paging 模块），
--  所以这一层实际走不到；保留它是为了不把老逻辑留在代码里，将来若 KOReader
--  改变模块划分也不会突然行为倒退。
local function paging_at_document_start(paging_self)
    local doc = paging_self and paging_self.ui and paging_self.ui.document
    if not doc then return false end
    -- 连续滚动模式：getTopPage 不可靠，改看文档内位置比例（0 = 顶部）
    if paging_self.view and paging_self.view.page_scroll then
        local ok, position = pcall(paging_self.getTopPosition, paging_self)
        if not ok or type(position) ~= "number" or position > 0.001 then
            return false
        end
    end
    local page = paging_self.getTopPage and paging_self:getTopPage() or nil
    if type(page) ~= "number" then return false end
    local prev = prev_page_of(doc, page)
    if prev then return prev == 0 end
    return page == 1
end

--- ReaderRolling（crengine 文档）是否已在文档开头。番茄章节走的就是这条。
local function rolling_at_document_start(rolling_self)
    local doc = rolling_self and rolling_self.ui and rolling_self.ui.document
    if not doc then return false end
    if rolling_self.view and rolling_self.view.view_mode == "scroll" then
        -- `current_pos` 是文内位置（像素，0 = 顶部）。滚动模式下「第 1 页」
        -- 可能横跨好几屏，只看 current_page 会把章中误判成开头 ⇒ 两个都看。
        local pos = rolling_self.current_pos
        if type(pos) ~= "number" or pos > 0.001 then return false end
        local prev = prev_page_of(doc, rolling_self.current_page)
        return prev == nil or prev == 0
    end
    local prev = prev_page_of(doc, rolling_self.current_page)
    if prev then return prev == 0 end
    return rolling_self.current_page == 1
end

M.install = function()
    if M.is_plugin_disabled() then
        return
    end
    if M.verifyPatched() then
        return
    end

    local Event = require("ui/event")

    -- =========================================================================
    -- 补丁1：ReaderToc — 番茄文档的目录交给插件处理
    -- =========================================================================
    local ReaderToc = require("apps/reader/modules/readertoc")
    if not ReaderToc[M._mark] then
        local original_onShowToc = ReaderToc.onShowToc
        function ReaderToc:onShowToc()
            if is_fanqie_path(nil, self.ui) then
                self.ui:handleEvent(Event:new("ShowFanQieToc"))
                return true
            else
                return original_onShowToc(self)
            end
        end
        ReaderToc[M._mark] = true
    end

    -- =========================================================================
    -- 补丁2：ReadHistory — 番茄缓存文件不进入阅读历史
    -- =========================================================================
    local ReadHistory = require("readhistory")
    if not ReadHistory[M._mark] then
        local original_addItem = ReadHistory.addItem
        function ReadHistory:addItem(file, ts, no_flush)
            if is_fanqie_path(file) then
                return
            end
            return original_addItem(self, file, ts, no_flush)
        end
        ReadHistory[M._mark] = true
    end

    -- =========================================================================
    -- 补丁3：ReaderPaging — 在第一页前翻页时触发上一章
    -- =========================================================================
    local ReaderPaging = require("apps/reader/modules/readerpaging")
    if not ReaderPaging[M._mark_nav] then
        local original_onGotoViewRel = ReaderPaging.onGotoViewRel
        function ReaderPaging:onGotoViewRel(diff, no_page_turn)
            -- 🔴 `no_page_turn = true` 是 ReaderSearch 的搜索游标移动
            --    （readersearch.lua:558 `paging:onGotoViewRel(-1, true)`），
            --    不是翻页意图：这时页面刻意不动，位置比较必然「没变」，
            --    老逻辑会把它当成「到章首」⇒ 把搜索动作吞成跳章。
            if diff < 0 and no_page_turn ~= true and is_fanqie_path(nil, self.ui)
                    and paging_at_document_start(self) then
                self.ui:handleEvent(Event:new("FanQiePrevChapter"))
                return true
            end
            return original_onGotoViewRel(self, diff, no_page_turn)
        end
        ReaderPaging[M._mark_nav] = true
    end

    -- =========================================================================
    -- 补丁4：ReaderRolling — 章首再往前翻 ⇒ 上一章（番茄章节实际走这条）
    -- =========================================================================
    local ReaderRolling = require("apps/reader/modules/readerrolling")
    if not ReaderRolling[M._mark_nav] then
        local original_onGotoViewRel_rolling = ReaderRolling.onGotoViewRel
        function ReaderRolling:onGotoViewRel(diff)
            -- 先判后调：命中就提前返回，不让 crengine 先白翻一次
            -- （它会 _gotoPage/_gotoPos + 派 PageUpdate ⇒ 多一次重绘，
            --  而且是在「马上要换文档」的状态里做的）。
            if diff < 0 and is_fanqie_path(nil, self.ui)
                    and rolling_at_document_start(self) then
                self.ui:handleEvent(Event:new("FanQiePrevChapter"))
                return true
            end
            -- 原实现的返回值要透传（别像老代码那样无条件 `return true`）
            return original_onGotoViewRel_rolling(self, diff)
        end
        ReaderRolling[M._mark_nav] = true
    end

    -- =========================================================================
    -- 补丁5：ReaderLink — 拦截 fanqie-para:N 段评链接
    -- =========================================================================
    -- 🔴 这里必须拦**两层**，只拦 onGotoLink 是不够的（v2.16.21 真机事故）：
    --
    --   crengine 文档点链接的实际路径是
    --     ReaderLink:onTap → getLinkFromGes → **showLinkBox** → onGotoLink
    --   `showLinkBox` 里对 crengine 分支的判断是：
    --     `elseif link and link.xpointer ~= "" then return self:onGotoLink(link, ...)`
    --   —— 也就是说 **`link.xpointer` 为空时直接 return nil，根本走不到
    --   onGotoLink**。而 crengine 只会把「能在文档里解析到的锚点」放进
    --   link_xpointer；`fanqie-para:18` 这种自定义 scheme 不是文档内锚点，
    --   解析结果为**空串**，于是：
    --      ① showLinkBox 判空 → 返回 nil → tap 事件继续往外传；
    --      ② 某些 KOReader 版本 / 设置下（larger_tap_area_to_follow_links
    --         打开，或该版 onTap 在没有 xpointer 时改走 onGoToPageLink）
    --         最终仍会兜到 onGotoLink，用 `link.xpointer`（此时是**空串**或
    --         被改写过的串）当 URL ⇒ 弹「Invalid or external link: …」。
    --   用户看到的 `评论无效或外部链接：fanqie-paea:18` 就是后者：串已经不是
    --   我们写的 `fanqie-para:`，而是被中间环节动过的样子。
    --
    -- 结论：**只要 link.xpointer 为空，就不能指望 onGotoLink 能拿到原始 href**。
    --   所以补丁分两层：
    --     层 A（主）：猴补丁 `ReaderLink.onTap` —— 在调用原函数**之前**，
    --       用 `getLinkFromGes` 拿到 (link_xpointer, a_xpointer)；
    --       `a_xpointer` 是指向 <a> 元素本身的 xpointer，**与 href 无关**，
    --       空 href / 自定义 scheme 一样有值。于是改为取该元素的
    --       `href` 属性（getAttributeFromXPointer），认出 fanqie-para: 就
    --       直接派事件并**吃掉这次 tap**。
    --     层 B（兜底）：保留 onGotoLink 拦截，覆盖「别处直接调 onGotoLink」
    --       的路径（如脚注弹窗 / 搜索结果跳转）。
    local ReaderLink = require("apps/reader/modules/readerlink")

    -- 从 <a> 元素 xpointer 取 href：crengine 没有现成的公开 API，
    -- 用 getText/属性查询都不可靠 ⇒ 直接用 document:getHTMLFromXPointer。
    -- ⚠️ 只取很小的一段（90 字符足够装下 href="fanqie-para:#NNN"），
    --    避免整段 HTML 过桥（跨 C 边界字符串很贵）。
    local function fanqie_para_idx_from_a_xpointer(ui, a_xpointer)
        if type(a_xpointer) ~= "string" or a_xpointer == "" then return nil end
        local doc = ui and ui.document
        if not doc or type(doc.getHTMLFromXPointer) ~= "function" then return nil end
        local ok, html = pcall(doc.getHTMLFromXPointer, doc, a_xpointer, 0, false)
        if not ok or type(html) ~= "string" then return nil end
        -- 同时认新格式 `fanqie-para:#18` 与旧缓存里的 `fanqie-para:18`
        -- （老章节文件已经写死在设备上，重下才会更新，不能只认新格式）
        local idx = tonumber(html:match('href%s*=%s*["\']fanqie%-para:%s*#?(%d+)'))
        return idx
    end

    local Device = require("device")
    local Screen = Device.screen

    local function fanqie_para_at_point(ui, x, y)
        local doc = ui and ui.document
        if doc and not ui.paging and type(doc.getLinkFromPosition) == "function" then
            local ok, link_xp, a_xp = pcall(doc.getLinkFromPosition, doc, { x = x, y = y })
            if ok then
                if type(link_xp) == "string" and link_xp ~= "" then
                    local idx = tonumber(link_xp:match("fanqie%-para:%s*#?(%d+)"))
                    if idx then return idx end
                end
                if type(a_xp) == "string" and a_xp ~= "" then
                    return fanqie_para_idx_from_a_xpointer(ui, a_xp)
                end
            end
        end
        local rl = ui and ui.link
        if not (rl and not ui.paging and type(rl.getLinkFromGes) == "function") then return nil end
        local ok_l, link = pcall(rl.getLinkFromGes, rl, { pos = { x = x, y = y } })
        local a_xp = ok_l and type(link) == "table" and link.a_xpointer or nil
        return a_xp and fanqie_para_idx_from_a_xpointer(ui, a_xp) or nil
    end

    -- 优先使用 CREngine 缓存的 getPageLinks(false) 精确获取 (idx, box)，与起点插件一致：
    -- 命中标签本身或其同一行右侧直至屏边任意位置。
    local function fanqie_para_from_page_links(ui, x, y)
        local doc = ui and ui.document
        if not doc or ui.paging or type(doc.getPageLinks) ~= "function" then return nil, nil end
        local ok, links = pcall(doc.getPageLinks, doc, false)
        if not ok or type(links) ~= "table" then return nil, nil end
        local sc = function(px) return Screen:scaleBySize(px) end
        local pad_y = math.max(14, sc(14))
        local pad_left = math.max(12, sc(10))
        local best_idx, best_box, best_dy = nil, nil, 1e9
        for _i, lk in ipairs(links) do
            local uri = lk.uri or lk.section or ""
            local idx = tonumber(tostring(uri):match("fanqie%-para:%s*#?(%d+)"))
            if not idx and lk.a_xpointer then
                idx = fanqie_para_idx_from_a_xpointer(ui, lk.a_xpointer)
            end
            if idx then
                local x0, y0, x1, y1
                if type(lk.segments) == "table" and lk.segments[1] then
                    local s = lk.segments[1]
                    x0, y0, x1, y1 = s.x0, s.y0, s.x1, s.y1
                elseif lk.start_x and lk.start_y and lk.end_x and lk.end_y then
                    x0, y0, x1, y1 = lk.start_x, lk.start_y, lk.end_x, lk.end_y
                end
                if x0 and y0 and x1 and y1 then
                    local top = math.min(y0, y1)
                    local bot = math.max(y0, y1)
                    if bot - top < 8 then
                        local lh = math.max(20, sc(16))
                        top = top - math.floor(lh / 2)
                        bot = bot + math.floor(lh / 2)
                    end
                    local left = math.min(x0, x1)
                    local right = math.max(x0, x1)
                    if y >= top - pad_y and y <= bot + pad_y and x >= left - pad_left then
                        local cy = (top + bot) / 2
                        local dy = math.abs(y - cy)
                        if dy < best_dy then
                            best_dy = dy
                            best_idx = idx
                            best_box = { x = left, y = top, w = math.max(20, right - left), h = math.max(16, bot - top) }
                        end
                    end
                end
            end
        end
        return best_idx, best_box
    end

    -- 长按热区：优先 getPageLinks 零扫描精确命中，未命中再回退逐点向左扫描。
    local function fanqie_para_in_tag_to_right_zone(ui, x, y)
        local pidx, pbox = fanqie_para_from_page_links(ui, x, y)
        if pidx then return pidx, pbox end

        local sc = function(px) return Screen:scaleBySize(px) end
        local dy_near = math.max(10, sc(9))
        local dy_far = math.max(18, sc(17))
        local dx_right = math.max(10, sc(8))
        local step = math.max(10, sc(8))
        local left_min = math.max(16, sc(12))

        for _i, dy in ipairs({ 0, -dy_near, dy_near, -dy_far, dy_far }) do
            for _j, dx in ipairs({ 0, dx_right, -dx_right }) do
                local idx = fanqie_para_at_point(ui, x + dx, y + dy)
                if idx then return idx, { x = x + dx - sc(16), y = y + dy - sc(10), w = sc(34), h = sc(20) } end
            end
        end
        for _i, dy in ipairs({ 0, -dy_near, dy_near, -dy_far, dy_far }) do
            local ty = y + dy
            for tx = x - step, left_min, -step do
                local idx = fanqie_para_at_point(ui, tx, ty)
                if idx then return idx, { x = tx - sc(16), y = ty - sc(10), w = sc(34), h = sc(20) } end
            end
        end
        return nil, nil
    end

    M._find_para_in_zone = fanqie_para_in_tag_to_right_zone

    -- 短按穿透：短按段评标签直接返回 false，让翻页手势正常工作，也不弹「无效链接」。
    if not ReaderLink[M._mark_link_v2] then
        local original_onTap = ReaderLink.onTap
        function ReaderLink:onTap(arg, ges)
            if self.ui and is_fanqie_path(nil, self.ui) and ges and ges.pos
                    and fanqie_para_at_point(self.ui, ges.pos.x, ges.pos.y) then
                return false
            end
            return original_onTap(self, arg, ges)
        end

        local original_onGotoLink = ReaderLink.onGotoLink
        function ReaderLink:onGotoLink(link, neglect_current_location, allow_footnote_popup)
            if link and is_fanqie_path(nil, self.ui) then
                local link_url = self.ui.paging and link.uri or link.xpointer
                if link_url and type(link_url) == "string"
                    and link_url:find("^fanqie%-para:") then
                    return true
                end
            end
            return original_onGotoLink(self, link, neglect_current_location,
                allow_footnote_popup)
        end
        ReaderLink[M._mark_link_v2] = true
        ReaderLink[M._mark_link] = true
    end

    -- 标记已安装（长按优先热区由 M.registerCommentHold(ui) 注入 TouchZones，优先级高于四角/底栏/划词）
    local ok_h, ReaderHighlight = pcall(require, "apps/reader/modules/readerhighlight")
    if ok_h and ReaderHighlight then
        ReaderHighlight[M._mark_hold] = true
    end
end

-- 在番茄章节的 ReaderUI 实例上注册高优先级长按热区：
-- 显式 overrides 四角长按、底栏长按和划词长按，确保边角附近的段评标签也能准确触发段评（与起点插件一致）。
M.registerCommentHold = function(ui)
    local Device = require("device")
    if not ui or not Device:isTouchDevice() or type(ui.registerTouchZones) ~= "function" then return end
    if ui._fanqie_comment_hold_registered then return end
    ui._fanqie_comment_hold_registered = true

    local Event = require("ui/event")
    local fullscreen = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 }
    local handled_hold = false
    ui:registerTouchZones({
        {
            id = "fanqie_comment_hold",
            ges = "hold",
            screen_zone = fullscreen,
            overrides = {
                "hold_top_left_corner", "hold_top_right_corner",
                "hold_bottom_left_corner", "hold_bottom_right_corner",
                "readerhighlight_hold", "readerfooter_hold",
            },
            handler = function(ges)
                handled_hold = false
                if not ges or not ges.pos or not is_fanqie_path(nil, ui) then return end
                local finder = M._find_para_in_zone
                if not finder then return end
                local idx, box = finder(ui, ges.pos.x, ges.pos.y)
                if not idx then return end
                if ui.highlight and type(ui.highlight.clear) == "function" then
                    pcall(ui.highlight.clear, ui.highlight)
                end
                handled_hold = true
                ui:handleEvent(Event:new("FanQieParaReview", idx, box))
                return true
            end,
        },
        {
            id = "fanqie_comment_hold_release",
            ges = "hold_release",
            screen_zone = fullscreen,
            overrides = { "readerhighlight_hold_release" },
            handler = function()
                if handled_hold then
                    handled_hold = false
                    return true
                end
            end,
        },
    })
end

return M
