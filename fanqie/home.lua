-- Unified Suwayomi-aligned application shell for Fanqie plugin:
-- Flat Header + Left Drawer + Top-aligned Body + Bottom Pager (with JumpDialog) + Bottom TabBar.
-- Tabs: 书架 (shelf) | 书城 (store) | 下载 (downloads) | 设置 (settings).
local Blitbuffer = require("ffi/blitbuffer")
local BottomContainer = require("ui/widget/container/bottomcontainer")
local ButtonDialog = require("ui/widget/buttondialog")
local CenterContainer = require("ui/widget/container/centercontainer")
local ConfirmBox = require("ui/widget/confirmbox")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InfoMessage = require("ui/widget/infomessage")
local InputContainer = require("ui/widget/container/inputcontainer")
local InputDialog = require("ui/widget/inputdialog")
local OverlapGroup = require("ui/widget/overlapgroup")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local lfs = require("libs/libkoreader-lfs")

local ok_Async, Async = pcall(require, "fanqie.async")
local Bookshelf = require("fanqie.bookshelf")
local CachePanel = require("fanqie.cache_panel")
local CacheQueue = require("fanqie.cache_queue")
local Content = require("fanqie.content")
local ok_CoverCache, CoverCache = pcall(require, "fanqie.cover_cache")
local Drawer = require("fanqie.drawer")
local H = require("fanqie.helper")
local State = require("fanqie.state")
local Store = require("fanqie.store")
local UIKit = require("fanqie.ui_kit")

local ok_gettext, gettext = pcall(require, "gettext")
local _ = ok_gettext and gettext or function(text) return text end

local Screen = Device.screen

local TABS = {
    { id = "shelf", label = "书架", icon = "book.opened" },
    { id = "store", label = "书城", icon = "appbar.pageview" },
    { id = "downloads", label = "缓存", icon = "appbar.filebrowser" },
    { id = "settings", label = "设置", icon = "appbar.settings" },
}

local SORT_LABELS = {
    last_read = "最近阅读",
    last_update = "最近更新",
    title = "书名",
    progress = "阅读进度",
    shelf_order = "加入顺序",
}

local STORE_FEEDS = {
    { id = "recommend", label = "推荐榜" },
    { id = "peak", label = "巅峰榜" },
    { id = "recent", label = "最近更新" },
}

local function fmtBytes(n)
    n = tonumber(n) or 0
    if n < 1024 then return string.format("%d B", n) end
    if n < 1024 * 1024 then return string.format("%.1f KB", n / 1024) end
    return string.format("%.2f MB", n / (1024 * 1024))
end

local function bookStatusTag(book)
    if type(book) ~= "table" then return nil end
    if tonumber(book.creation_status) == 0 then return "完结" end
    if tonumber(book.update_stop) == 1 then return "断更" end
    local last_update = tonumber(book.last_chapter_update_time) or 0
    local read_ts = tonumber(book.read_timestamp) or 0
    if last_update > 0 and read_ts > 0 and last_update > read_ts then
        return "更新"
    end
    return nil
end

local function sortBooks(books, key, asc)
    local out = {}
    for i, b in ipairs(books or {}) do out[i] = b end
    if #out <= 1 then return out end
    local default_asc = (key == "title" or key == "shelf_order")
    if asc == nil then asc = default_asc end
    table.sort(out, function(a, b)
        local va, vb
        if key == "title" then
            va, vb = tostring(a.title or ""), tostring(b.title or "")
        elseif key == "progress" then
            va, vb = tonumber(a.progress) or 0, tonumber(b.progress) or 0
        elseif key == "last_update" then
            va, vb = tonumber(a.last_chapter_update_time) or 0, tonumber(b.last_chapter_update_time) or 0
        elseif key == "shelf_order" then
            va, vb = tonumber(a.shelf_index) or 999999, tonumber(b.shelf_index) or 999999
        else
            va, vb = tonumber(a.read_timestamp) or 0, tonumber(b.read_timestamp) or 0
        end
        if va == vb then
            return tostring(a.book_id or "") < tostring(b.book_id or "")
        end
        if asc then return va < vb end
        return va > vb
    end)
    return out
end

local function coverPathForBook(settings, book, subdir)
    if not (settings and book and book.book_id) then return nil end
    if subdir == "store_covers" then
        local dir = settings:get_download_dir() .. "/store_covers"
        H.make_dir(dir)
        return dir .. "/" .. tostring(book.book_id):gsub("[^%w%._-]", "_") .. ".jpg"
    end
    if ok_CoverCache and CoverCache and CoverCache.find then
        local found = CoverCache.find(settings, book)
        if found and H.file_exists(found) then return found end
        if CoverCache.path_for then
            return CoverCache.path_for(settings, book)
        end
    end
    local dir = settings:get_download_dir() .. "/covers"
    H.make_dir(dir)
    return dir .. "/" .. tostring(book.book_id):gsub("[^%w%._-]", "_") .. ".jpg"
end

local function hasValidCover(path)
    if type(path) ~= "string" or path == "" then return false end
    local a = lfs.attributes(path)
    return a ~= nil and a.mode == "file" and (a.size or 0) > 200
end

-- Compact Suwayomi-style BookTile (0 radius, 1px black border, high cover ratio, corner badges, strict bounds).
local BookTile = InputContainer:extend{
    book = nil,
    cover_path = nil,
    width = 200,
    height = nil,
    poster_w = nil,
    poster_h = 200,
    sub_text = nil,
    badge_right = nil,
    badge_bottom = nil,
    on_select = nil,
    on_hold = nil,
}

function BookTile:init()
    local s = UIKit.scale
    local b = self.book
    local pw = self.poster_w or math.min(self.width - 2, math.floor(self.poster_h * 0.71))
    local ph = self.poster_h
    local cover
    if hasValidCover(self.cover_path) then
        cover = ImageWidget:new{
            original_in_nightmode = true,
            file = self.cover_path,
            width = pw, height = ph, scale_factor = 0,
            file_do_cache = true,
        }
    else
        cover = UIKit.icon("book.opened", 36)
    end
    local poster = CenterContainer:new{ dimen = Geom:new{ w = pw, h = ph }, cover }

    if self.badge_right or self.badge_bottom then
        local pad = s(3)
        local function mkBadge(txt)
            return FrameContainer:new{
                bordersize = 1, padding = pad, padding_top = 0, padding_bottom = 0,
                background = Blitbuffer.COLOR_WHITE,
                TextWidget:new{ text = txt, face = Font:getFace("smallinfofontbold", 12), max_width = math.max(s(24), pw - s(6)) },
            }
        end
        local layers = { dimen = poster.dimen, allow_mirroring = false, poster }
        if self.badge_right then
            local pb = mkBadge(self.badge_right)
            pb.overlap_align = "right"
            layers[#layers + 1] = pb
        end
        if self.badge_bottom then
            local vb = mkBadge(self.badge_bottom)
            vb.overlap_offset = { 0, ph - vb:getSize().h }
            layers[#layers + 1] = vb
        end
        poster = OverlapGroup:new(layers)
    end

    local body = VerticalGroup:new{
        align = "center",
        FrameContainer:new{ padding = 0, margin = 0, bordersize = 1, poster },
        VerticalSpan:new{ width = s(2) },
        TextWidget:new{
            text = b and b.title or "",
            face = Font:getFace("smallinfofont", 15),
            max_width = math.max(s(40), self.width - s(4)),
        },
        TextWidget:new{
            text = self.sub_text or "",
            face = Font:getFace("x_smallinfofont", 12),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = math.max(s(40), self.width - s(4)),
        },
    }
    local box_h = self.height or (body:getSize().h + s(2))
    self.dimen = Geom:new{ w = self.width, h = box_h }
    self[1] = CenterContainer:new{ dimen = self.dimen, body }
    self.ges_events = { Tap = { GestureRange:new{ ges = "tap", range = self.dimen } } }
    if self.on_hold then
        self.ges_events.Hold = { GestureRange:new{ ges = "hold", range = self.dimen } }
    end
end

-- Measure exact caption block height (title + subtitle + spacing + 1px cover borders) so grid NEVER overflows.
local function measureTileCaptionHeight()
    local s = UIKit.scale
    local t1 = TextWidget:new{ text = "测", face = Font:getFace("smallinfofont", 15) }
    local t2 = TextWidget:new{ text = "测", face = Font:getFace("x_smallinfofont", 12) }
    local h = 2 + s(2) + t1:getSize().h + t2:getSize().h + s(2)
    t1:free(true)
    t2:free(true)
    return h
end

-- Auto-select (cols, rows) by screen width & available height to maximize cover area ratio with zero overflow.
local function computeOptimalGrid(width, avail, caption_h)
    local s = UIKit.scale
    local gap_x = s(8)
    local gap_y = s(6)
    local ratio = 0.71
    local min_tile_w = s(120)
    local max_tile_w = s(215)
    local max_cols = math.max(2, math.min(6, math.floor((width + gap_x) / (min_tile_w + gap_x))))
    local min_cols = math.max(2, math.min(max_cols, math.ceil((width + gap_x) / (max_tile_w + gap_x))))

    local best = nil
    for cols = min_cols, max_cols do
        local tile_w = math.floor((width - gap_x * (cols - 1)) / cols)
        local max_pw = math.max(s(40), tile_w - 2)
        local ideal_ph = math.floor(max_pw / ratio)
        local ideal_rows = math.max(1, math.floor((avail + gap_y) / (ideal_ph + caption_h + gap_y) + 0.5))
        for rows = math.max(1, ideal_rows - 1), ideal_rows + 1 do
            local tile_h = math.floor((avail - gap_y * (rows - 1)) / rows)
            local max_ph = tile_h - caption_h
            if max_ph >= s(72) then
                local pw = math.min(max_pw, math.floor(max_ph * ratio))
                local ph = math.min(max_ph, math.floor(pw / ratio))
                if pw >= s(52) and ph >= s(72) and (rows * tile_h + (rows - 1) * gap_y <= avail) then
                    local coverage = (cols * rows * pw * ph) / math.max(1, width * avail)
                    local fill_w = pw / math.max(1, max_pw)
                    local score = coverage + 0.05 * fill_w
                    if not best or score > best.score then
                        best = {
                            cols = cols,
                            rows = rows,
                            tile_w = tile_w,
                            tile_h = tile_h,
                            pw = pw,
                            ph = ph,
                            gap_x = gap_x,
                            gap_y = gap_y,
                            score = score,
                        }
                    end
                end
            end
        end
    end
    if best then return best end
    -- Safe fallback for tiny viewports
    local cols = 2
    local rows = 2
    local tile_w = math.max(s(60), math.floor((width - gap_x) / cols))
    local tile_h = math.max(caption_h + s(60), math.floor((avail - gap_y) / rows))
    local max_ph = math.max(s(60), tile_h - caption_h)
    local pw = math.min(tile_w - 2, math.floor(max_ph * ratio))
    local ph = math.min(max_ph, math.floor(pw / ratio))
    return { cols = cols, rows = rows, tile_w = tile_w, tile_h = tile_h, pw = pw, ph = ph, gap_x = gap_x, gap_y = gap_y }
end
function BookTile:onTap() if self.book and self.on_select then self.on_select(self.book) end; return true end
function BookTile:onHold() if self.book and self.on_hold then self.on_hold(self.book) end; return true end

local function optionRow(home, width, title, options, current, on_pick)
    local s = UIKit.scale
    local gap = s(8)
    local bw = math.floor((width - gap * (#options - 1)) / #options)
    local row = HorizontalGroup:new{ align = "center" }
    for i, opt in ipairs(options) do
        if i > 1 then row[#row + 1] = HorizontalSpan:new{ width = gap } end
        row[#row + 1] = UIKit.flatButton{
            text = opt[2], width = bw, compact = true,
            filled = (opt[1] == current), show_parent = home,
            callback = function() on_pick(opt[1]); home:refresh() end,
        }
    end
    return VerticalGroup:new{
        align = "left",
        TextWidget:new{ text = title, face = Font:getFace("smallinfofontbold", 16) },
        VerticalSpan:new{ width = s(8) },
        row,
        VerticalSpan:new{ width = s(16) },
    }
end

-- =========================================================================
-- Unified Home Shell
-- =========================================================================
local Home = InputContainer:extend{
    plugin = nil,
    selected_tab = "shelf",
    settings_route = "index",
    shelf_page = 1,
    shelf_filter = nil,
    toc_book = nil,
    toc_chapters = nil,
    toc_page = 1,
    store_feed = "recommend",
    store_keyword = nil,
    store_books = nil,
    store_has_more = false,
    store_offset = 0,
    store_page = 1,
    store_loading = false,
    cache_sub = "queue",
    cache_book = nil,
    dl_page = 1,
    reader_book = nil,
    alive = true,
}

function Home:init()
    self.dimen = Screen:getSize()
    self.covers_fullscreen = true
    self.alive = true
    self.drawer = nil
    self._cover_gen = 0
    self._cover_key = nil
    self._store_req = 0

    CacheQueue.bindPlugin(self.plugin)
    self._q_listener = function()
        if not self.alive then return end
        if self.selected_tab == "downloads" then
            self:refresh()
        end
    end
    CacheQueue.attach(self._q_listener)

    self.ges_events = {
        Swipe = { GestureRange:new{ ges = "swipe", range = self.dimen } },
    }
    if Device:hasKeys() then
        self.key_events = { BackKey = { { Device.input.group.Back } } }
    end

    local main_h = Screen:getHeight() - UIKit.tabBarHeight()
    local toc_bh = main_h - UIKit.headerHeight() - UIKit.pagerHeight()
    self._toc_per_page = math.max(1, math.floor((toc_bh - UIKit.scale(4)) / UIKit.scale(50)))

    -- Load local shelf cache immediately (zero wait).
    local cached = Bookshelf.load_shelf_cache and Bookshelf.load_shelf_cache(self.plugin.settings) or nil
    if cached and #cached > 0 then
        self.shelf_books = cached
    elseif type(self.plugin._shelf_books) == "table" and #self.plugin._shelf_books > 0 then
        self.shelf_books = self.plugin._shelf_books
    else
        self.shelf_books = nil
    end

    if self.reader_book then
        self.selected_tab = "shelf"
        self:openBookToc(self.reader_book, false)
        return
    end

    self:refresh()
    if self.selected_tab == "shelf" and not self.shelf_books then
        UIManager:nextTick(function()
            if self.alive then self:fetchShelf(false) end
        end)
    elseif self.selected_tab == "store" and not self.store_books then
        UIManager:nextTick(function()
            if self.alive then self:fetchStore(false) end
        end)
    end
end

function Home:onCloseWidget()
    self.alive = false
    self:closeDrawer()
    self._cover_gen = (self._cover_gen or 0) + 1
    if self._q_listener then CacheQueue.detach(self._q_listener); self._q_listener = nil end
    if self.plugin and self.plugin.home == self then
        self.plugin.home = nil
    end
end

function Home:closeDrawer()
    if self.drawer then self.drawer:dismiss() end
end

function Home:openDrawer()
    local actions = self:drawerActions()
    if self.drawer or not actions or #actions == 0 then return end
    self.drawer = Drawer:new{ owner = self, actions = actions }
    UIManager:show(self.drawer, "ui", self.drawer.dimen, 0, self.drawer.dimen.y)
end

function Home:closeSelf()
    self:closeDrawer()
    UIManager:close(self)
end

function Home:onBackKey()
    if self.drawer then self:closeDrawer(); return true end
    local back = self:backAction()
    if back then back(); return true end
    self:closeSelf()
    return true
end

function Home:setTab(tab_id)
    self:closeDrawer()
    if self.selected_tab == tab_id then
        if tab_id == "settings" and self.settings_route ~= "index" then
            self.settings_route = "index"
            self:refresh()
        elseif tab_id == "shelf" and self.toc_book then
            self.toc_book, self.toc_chapters = nil, nil
            self:refresh()
        elseif tab_id == "downloads" and self.cache_book then
            self.cache_book = nil
            self.dl_page = 1
            self:refresh()
        end
        return
    end
    self.selected_tab = tab_id
    if tab_id == "settings" then self.settings_route = "index" end
    if tab_id == "downloads" then self.cache_book = nil; self.dl_page = 1 end
    self._cover_key = nil
    self:refresh()
    if tab_id == "store" and not self.store_books and not self.store_loading then
        self:fetchStore(false)
    elseif tab_id == "shelf" and not self.shelf_books then
        self:fetchShelf(false)
    end
end

-- ---- Network actions (non-blocking via Fanqie Async)
function Home:fetchShelf(force)
    local plugin = self.plugin
    if not (ok_Async and Async and Async.run) then return end
    if not plugin:checkNetwork() then return end
    plugin:showBusy(force and _("正在刷新书架…") or _("正在加载书架…"))
    Async.run(function()
        return plugin:get_shelf(force == true)
    end, function(ok, result, err)
        plugin:closeBusy()
        if not self.alive then return end
        if not ok or type(result) ~= "table" then
            UIManager:show(InfoMessage:new{ text = _("获取书架失败: ") .. tostring(err or result), timeout = 3 })
            return
        end
        if #result == 0 then
            UIManager:show(InfoMessage:new{ text = _("书架为空或登录已失效"), timeout = 3 })
            return
        end
        if Bookshelf.save_shelf_cache then
            Bookshelf.save_shelf_cache(plugin.settings, result)
        end
        plugin._shelf_books = result
        self.shelf_books = result
        self.shelf_page = 1
        self._cover_key = nil
        self:refresh()
    end, { poll_interval = 0.25, timeout = 60, tag = "home_shelf" })
end

function Home:fetchStore(append)
    local plugin = self.plugin
    if not (ok_Async and Async and Async.run) then return end
    if not plugin:checkNetwork() then return end
    self._store_req = (self._store_req or 0) + 1
    local req_id = self._store_req
    local feed = self.store_feed
    local keyword = self.store_keyword
    local offset = append and (self.store_offset or 0) or 0
    local client = plugin.client
    self.store_loading = true
    if not append then
        self.store_books = nil
        self.store_page = 1
        self.store_offset = 0
        self.store_has_more = false
        self:refresh()
    end
    Async.run(function()
        local res, err
        if feed == "search" and keyword and keyword ~= "" then
            local page_idx = math.floor(offset / 10)
            res, err = Store.search(client, keyword, { page_index = page_idx, page_count = 10 })
        elseif feed == "peak" then
            res, err = Store.rank_peak(client, { offset = offset, limit = 20 })
        elseif feed == "recent" then
            res, err = Store.rank_recent(client, { offset = offset, limit = 20 })
        else
            res, err = Store.rank_recommend(client, { offset = offset, limit = 20 })
        end
        if not res then error(tostring(err or "书城加载失败"), 0) end
        return res
    end, function(ok, res, err)
        if not self.alive or req_id ~= self._store_req then return end
        self.store_loading = false
        if not ok or type(res) ~= "table" then
            UIManager:show(InfoMessage:new{ text = _("书城加载失败: ") .. tostring(err or res), timeout = 3 })
            self:refresh()
            return
        end
        local incoming = res.books or {}
        if append and type(self.store_books) == "table" then
            local seen = {}
            for _i, b in ipairs(self.store_books) do seen[tostring(b.book_id)] = true end
            for _i, b in ipairs(incoming) do
                if b.book_id and not seen[tostring(b.book_id)] then
                    seen[tostring(b.book_id)] = true
                    self.store_books[#self.store_books + 1] = b
                end
            end
        else
            self.store_books = incoming
            self.store_page = 1
        end
        self.store_offset = offset + #incoming
        if feed == "search" then
            self.store_has_more = res.has_more == true and #incoming > 0
        else
            self.store_has_more = #incoming >= 15
        end
        self._cover_key = nil
        self:refresh()
    end, { poll_interval = 0.25, timeout = 45, tag = "home_store" })
end

function Home:promptStoreSearch()
    local dlg
    dlg = InputDialog:new{
        title = _("搜索番茄书城"),
        input = self.store_keyword or "",
        input_hint = _("输入书名或作者"),
        buttons = {{
            { text = _("取消"), callback = function() UIManager:close(dlg) end },
            { text = _("搜索"), is_enter_default = true, callback = function()
                local kw = (dlg:getInputText() or ""):match("^%s*(.-)%s*$")
                UIManager:close(dlg)
                if kw == "" then return end
                self.store_feed = "search"
                self.store_keyword = kw
                self.selected_tab = "store"
                self:fetchStore(false)
            end },
        }},
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

function Home:promptShelfFilter()
    local dlg
    dlg = InputDialog:new{
        title = _("筛选书架"),
        input = self.shelf_filter or "",
        input_hint = _("输入关键字（留空清除筛选）"),
        buttons = {{
            { text = _("清除"), callback = function()
                UIManager:close(dlg)
                self.shelf_filter = nil
                self.shelf_page = 1
                self:refresh()
            end },
            { text = _("筛选"), is_enter_default = true, callback = function()
                local kw = (dlg:getInputText() or ""):match("^%s*(.-)%s*$")
                UIManager:close(dlg)
                self.shelf_filter = (kw ~= "") and kw or nil
                self.shelf_page = 1
                self:refresh()
            end },
        }},
    }
    UIManager:show(dlg)
    dlg:onShowKeyboard()
end

-- Long-press on a shelf book: directly continue reading via Fanqie's openBook.
function Home:continueReading(book)
    self:closeSelf()
    self.plugin:openBook(book)
end

function Home:openBookToc(book, force)
    local plugin = self.plugin
    self.toc_book = book
    self.toc_chapters = nil
    self.toc_page = 1

    local function finish(chapters)
        self.toc_chapters = chapters or {}
        State.current_book = book
        State.current_chapters = self.toc_chapters
        self:locateCurrentTocPage()
        self:refresh()
    end

    if not force then
        local cached = Content.load_catalog_cache(plugin.settings, book.book_id)
        if cached and #cached > 0 then
            finish(cached)
            return
        end
    end

    self:refresh()
    if not (ok_Async and Async and Async.run) then return end
    if not plugin:checkNetwork() then return end
    plugin:showBusy(force and _("正在刷新目录…") or _("正在加载目录…"))
    local client = plugin.client
    local settings = plugin.settings
    local book_id = book.book_id
    Async.run(function()
        return Content.fetch_catalog(client, { book_id = book_id })
    end, function(ok, chapters, err)
        plugin:closeBusy()
        if not self.alive then return end
        if not ok or type(chapters) ~= "table" or #chapters == 0 then
            UIManager:show(InfoMessage:new{ text = _("目录加载失败: ") .. tostring(err or "为空"), timeout = 3 })
            if not self.toc_chapters then self.toc_book = nil end
            self:refresh()
            return
        end
        Content.save_catalog_cache(settings, book_id, chapters)
        State.setDirectoryCache(book_id, chapters)
        finish(chapters)
    end, { poll_interval = 0.25, timeout = 60, tag = "home_toc" })
end

function Home:currentChapterItemId(book)
    if not book then return nil end
    local bid = tostring(book.book_id or "")
    local doc_path = State.current_document_path
    local reading_this = doc_path and State.book_id_from_path and tostring(State.book_id_from_path(doc_path)) == bid
    if (reading_this or (State.current_book and tostring(State.current_book.book_id) == bid))
            and State.current_chapters and State.current_chapter_index then
        local ch = State.current_chapters[State.current_chapter_index]
        if ch and ch.itemId then return tostring(ch.itemId) end
    end
    local lp = State.getLocalProgress and State.getLocalProgress(bid) or nil
    if lp and lp.item_id and tostring(lp.item_id) ~= "" then
        return tostring(lp.item_id)
    end
    if book.item_id and tostring(book.item_id) ~= "" then
        return tostring(book.item_id)
    end
    return nil
end

function Home:orderedChapters()
    local src = self.toc_chapters or {}
    local desc = self.plugin.settings:get_toc_desc()
    local out = {}
    if desc then
        for i = #src, 1, -1 do
            out[#out + 1] = { ch = src[i], orig_idx = i }
        end
    else
        for i = 1, #src do
            out[i] = { ch = src[i], orig_idx = i }
        end
    end
    return out
end

function Home:locateCurrentTocPage()
    local items = self:orderedChapters()
    local target = self:currentChapterItemId(self.toc_book)
    local per = self._toc_per_page or 10
    self.toc_page = 1
    if target then
        for i, entry in ipairs(items) do
            if tostring(entry.ch.itemId) == target then
                self.toc_page = math.ceil(i / per)
                return
            end
        end
    end
    local read_n = tonumber(self.toc_book and self.toc_book.read_chapters) or 0
    if read_n > 0 then
        local idx = self.plugin.settings:get_toc_desc() and math.max(1, #items - read_n + 1) or math.min(#items, read_n)
        self.toc_page = math.max(1, math.ceil(idx / per))
    end
end

-- ---- Background cover downloader (non-blocking)
function Home:loadCovers(items, subdir)
    if not (ok_Async and Async and Async.run) then return end
    local settings = self.plugin.settings
    local ids, missing = {}, {}
    for _i, b in ipairs(items or {}) do
        if b.book_id then
            ids[#ids + 1] = tostring(b.book_id)
            local p = coverPathForBook(settings, b, subdir)
            if b.cover and b.cover ~= "" and p and not hasValidCover(p) then
                missing[#missing + 1] = { url = b.cover, path = p }
            end
        end
    end
    local key = (subdir or "shelf") .. ":" .. table.concat(ids, ",")
    if self._cover_key == key then return end
    self._cover_key = key
    if #missing == 0 then return end
    self._cover_gen = (self._cover_gen or 0) + 1
    local gen = self._cover_gen
    local client = self.plugin.client
    Async.run(function()
        local got = 0
        for _i, m in ipairs(missing) do
            local ok_d, data = pcall(client.get_binary, client, m.url, { referer = false })
            if ok_d and type(data) == "string" and #data > 200 then
                H.write_file(m.path, data)
                got = got + 1
            end
        end
        return got
    end, function(ok, got)
        if not self.alive or gen ~= self._cover_gen then return end
        if ok and tonumber(got) and tonumber(got) > 0 then
            self:refresh()
        end
    end, { poll_interval = 0.35, timeout = 45, tag = "home_covers" })
end

-- ---- Header / Back / Drawer routing
function Home:pageTitle()
    if self.selected_tab == "settings" then
        return self.settings_route == "account" and "账号与登录"
            or self.settings_route == "shelf" and "书架显示"
            or self.settings_route == "comment" and "评论侧栏"
            or self.settings_route == "reading" and "阅读与同步"
            or self.settings_route == "about" and "更新与关于"
            or "设置"
    elseif self.selected_tab == "downloads" then
        return self.cache_book and ((self.cache_book.title or "小说") .. " · 缓存") or "缓存管理"
    elseif self.selected_tab == "store" then
        if self.store_feed == "search" then
            return "搜索：" .. tostring(self.store_keyword or "")
        end
        for _i, f in ipairs(STORE_FEEDS) do
            if f.id == self.store_feed then return "书城 · " .. f.label end
        end
        return "番茄书城"
    elseif self.toc_book then
        return self.toc_book.title or "章节目录"
    end
    return self.shelf_filter and ("书架 · " .. self.shelf_filter) or "番茄书架"
end

function Home:backAction()
    if self.selected_tab == "settings" and self.settings_route ~= "index" then
        return function()
            self.settings_route = "index"
            self:refresh()
        end
    elseif self.selected_tab == "downloads" and self.cache_book then
        return function()
            self.cache_book = nil
            self.dl_page = 1
            self:refresh()
        end
    elseif self.selected_tab == "shelf" and self.toc_book then
        return function()
            if self.reader_book then
                self:closeSelf()
            else
                self.toc_book, self.toc_chapters = nil, nil
                self:refresh()
            end
        end
    end
    return nil
end

function Home:drawerActions()
    local plugin = self.plugin
    local settings = plugin.settings
    if self.selected_tab == "shelf" and not self.toc_book then
        local is_grid = settings:get_ui_view("shelf") == "grid"
        return {
            { label = "强制刷新书架", icon = "cre.render.reload", callback = function() self:fetchShelf(true) end },
            { label = is_grid and "切换为列表视图" or "切换为封面网格", icon = "appbar.pageview", callback = function()
                settings:set_ui_view("shelf", is_grid and "list" or "grid")
                self.shelf_page = 1
                self:refresh()
            end },
            { label = "排序方式…", icon = "appbar.tools", callback = function()
                local cur = settings:get_shelf_sort()
                local dlg
                local btns = {}
                for _i, k in ipairs({ "last_read", "last_update", "progress", "title", "shelf_order" }) do
                    local lbl = SORT_LABELS[k] .. (cur == k and " ✓" or "")
                    btns[#btns + 1] = {{ text = lbl, callback = function()
                        UIManager:close(dlg)
                        settings:set_shelf_sort(k)
                        settings:flush()
                        self.shelf_page = 1
                        self:refresh()
                    end }}
                end
                dlg = ButtonDialog:new{ title = _("书架排序"), buttons = btns }
                UIManager:show(dlg)
            end },
            { label = self.shelf_filter and "修改/清除筛选…" or "筛选书架…", icon = "appbar.filebrowser", callback = function()
                self:promptShelfFilter()
            end },
            { label = "扫码登录", icon = "wifi.open.100", callback = function()
                local QRLogin = require("fanqie.qrlogin")
                QRLogin:new(plugin.client, settings, plugin):start()
            end },
        }
    elseif self.selected_tab == "shelf" and self.toc_book then
        local book = self.toc_book
        local desc = settings:get_toc_desc()
        return {
            { label = "继续阅读", icon = "book.opened", callback = function()
                self:continueReading(book)
            end },
            { label = "书籍详情", icon = "appbar.tools", callback = function()
                plugin:showBookDetailPage(book)
            end },
            { label = "批量缓存章节…", icon = "appbar.filebrowser", callback = function()
                CachePanel.openBatchDialog(self, book, self.toc_chapters)
            end },
            { label = "强制刷新目录", icon = "cre.render.reload", callback = function()
                self:openBookToc(book, true)
            end },
            { label = desc and "切换为正序" or "切换为倒序", icon = "appbar.pageview", callback = function()
                settings:set_toc_desc(not desc)
                self.toc_page = 1
                self:refresh()
            end },
            { label = "定位到当前章", icon = "book.opened", callback = function()
                self:locateCurrentTocPage()
                self:refresh()
            end },
        }
    elseif self.selected_tab == "store" then
        local is_grid = settings:get_ui_view("store") == "grid"
        local acts = {
            { label = "搜索书城…", icon = "appbar.filebrowser", callback = function() self:promptStoreSearch() end },
        }
        for _i, f in ipairs(STORE_FEEDS) do
            acts[#acts + 1] = {
                label = "切换至：" .. f.label .. (self.store_feed == f.id and " ✓" or ""),
                icon = "book.opened",
                callback = function()
                    self.store_feed = f.id
                    self.store_keyword = nil
                    self:fetchStore(false)
                end,
            }
        end
        acts[#acts + 1] = {
            label = "更多分类榜单…",
            icon = "appbar.tools",
            callback = function() plugin:showStoreRanks() end,
        }
        acts[#acts + 1] = {
            label = is_grid and "书城切换为列表" or "书城切换为网格",
            icon = "appbar.pageview",
            callback = function()
                settings:set_ui_view("store", is_grid and "list" or "grid")
                self.store_page = 1
                self:refresh()
            end,
        }
        return acts
    elseif self.selected_tab == "downloads" then
        local acts = {}
        if self.cache_book then
            acts[#acts + 1] = { label = "批量缓存本书…", icon = "appbar.filebrowser", callback = function()
                CachePanel.openBatchDialog(self, self.cache_book, nil)
            end }
        else
            acts[#acts + 1] = { label = "从书架选书批量缓存…", icon = "book.opened", callback = function()
                local books = self.shelf_books or {}
                if #books == 0 then
                    UIManager:show(InfoMessage:new{ text = _("请先在书架加载书籍列表"), timeout = 2 })
                    return
                end
                local dlg
                local btns = {}
                for i = 1, math.min(#books, 12) do
                    local b = books[i]
                    btns[#btns + 1] = {{ text = b.title, callback = function()
                        UIManager:close(dlg)
                        CachePanel.openBatchDialog(self, b, nil)
                    end }}
                end
                dlg = ButtonDialog:new{ title = _("选择要批量缓存的小说"), buttons = btns }
                UIManager:show(dlg)
            end }
        end
        acts[#acts + 1] = { label = "一键缓存瘦身（清冗余图/压缩评论）", icon = "appbar.tools", callback = function()
            local res = Content.optimize_cache(settings)
            UIManager:show(InfoMessage:new{
                text = string.format("缓存瘦身完成：释放约 %s（清理冗余图目录 %d 个，合并评论 %d 段）",
                    fmtBytes(res.freed_bytes or 0), res.removed_img_dirs or 0, res.compacted_comments or 0),
                timeout = 3.5,
            })
            self:refresh()
        end }
        acts[#acts + 1] = { label = "清理所有小说正文内嵌大图", icon = "appbar.pageview", callback = function()
            UIManager:show(ConfirmBox:new{
                text = _("移除已缓存小说章节中的 base64 内嵌大图？（保留全部文字与段评，可大幅释放空间）"),
                ok_text = _("清理大图"), cancel_text = _("取消"),
                ok_callback = function()
                    local freed, files = Content.strip_all_embedded_images(settings)
                    UIManager:show(InfoMessage:new{
                        text = string.format("已精简 %d 个章节文件，释放约 %s", files or 0, fmtBytes(freed or 0)),
                        timeout = 3.5,
                    })
                    self:refresh()
                end,
            })
        end }
        acts[#acts + 1] = { label = "清理全部段评缓存", icon = "appbar.tools", callback = function()
            UIManager:show(ConfirmBox:new{
                text = _("清理所有已缓存的段评数据？"),
                ok_text = _("清理"), cancel_text = _("取消"),
                ok_callback = function()
                    Content.clear_para_comment_cache(settings)
                    plugin._para_cache = {}
                    UIManager:show(InfoMessage:new{ text = _("段评缓存已清理"), timeout = 2 })
                    self:refresh()
                end,
            })
        end }
        acts[#acts + 1] = { label = "清空全部书籍缓存", icon = "close", callback = function()
            UIManager:show(ConfirmBox:new{
                text = _("清空全部本地章节与图片缓存？"),
                ok_text = _("清空"), cancel_text = _("取消"),
                ok_callback = function()
                    settings:clear_all_cache()
                    UIManager:show(InfoMessage:new{ text = _("缓存已清空"), timeout = 2 })
                    self:refresh()
                end,
            })
        end }
        return acts
    end
    return nil
end

-- =========================================================================
-- Tab Body Builders
-- =========================================================================
function Home:buildBookCollection(sw, bh, opts)
    local s = UIKit.scale
    local inset = s(10)
    local width = sw - inset * 2
    local settings = self.plugin.settings
    local top_pad = s(4)
    local note_gap = s(4)
    local col = VerticalGroup:new{ align = "left", VerticalSpan:new{ width = top_pad } }

    local note_w = TextWidget:new{
        text = opts.status_line or "",
        face = Font:getFace("x_smallinfofont", 14),
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
        max_width = width,
    }
    col[#col + 1] = note_w
    col[#col + 1] = VerticalSpan:new{ width = note_gap }

    local books = opts.books or {}
    if #books == 0 then
        col[#col + 1] = VerticalSpan:new{ width = s(24) }
        col[#col + 1] = TextWidget:new{
            text = opts.empty_text or _("暂无书籍"),
            face = Font:getFace("smallinfofont", 16),
            max_width = width,
        }
        self.pagination = nil
        return FrameContainer:new{
            width = sw, height = bh, padding_left = inset, padding_right = inset,
            padding_top = 0, padding_bottom = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE, col,
        }
    end

    local bottom_pad = s(4)
    local avail = math.max(s(120), bh - top_pad - note_w:getSize().h - note_gap - bottom_pad)
    local is_grid = settings:get_ui_view(opts.view_kind) == "grid"
    local per_page, grid
    if is_grid then
        local caption_h = measureTileCaptionHeight()
        grid = computeOptimalGrid(width, avail, caption_h)
        per_page = grid.rows * grid.cols
    else
        local list_row_h = s(70) + s(1)
        per_page = math.max(1, math.floor(avail / list_row_h))
    end

    local total_p = math.max(1, math.ceil(#books / per_page))
    local cur_page = math.max(1, math.min(opts.page or 1, total_p))
    if opts.set_page then opts.set_page(cur_page) end

    local slice = {}
    for i = (cur_page - 1) * per_page + 1, math.min(#books, cur_page * per_page) do
        slice[#slice + 1] = books[i]
    end

    if is_grid then
        local cols = grid.cols
        local row_grp
        for i, b in ipairs(slice) do
            local col_idx = (i - 1) % cols
            if col_idx == 0 then
                if i > 1 and grid.gap_y > 0 then
                    col[#col + 1] = VerticalSpan:new{ width = grid.gap_y }
                end
                row_grp = HorizontalGroup:new{ align = "top" }
                col[#col + 1] = row_grp
            elseif grid.gap_x > 0 then
                row_grp[#row_grp + 1] = HorizontalSpan:new{ width = grid.gap_x }
            end
            local read_n = tonumber(b.read_chapters) or 0
            local total_n = tonumber(b.total_chapters) or 0
            local prog_badge = (total_n > 0) and string.format("%d/%d", read_n, total_n) or nil
            local st_badge = bookStatusTag(b)
            local sub = (b.author and b.author ~= "") and b.author or (b.category or "")
            row_grp[#row_grp + 1] = BookTile:new{
                book = b,
                cover_path = coverPathForBook(settings, b, opts.cover_subdir),
                width = grid.tile_w,
                height = grid.tile_h,
                poster_w = grid.pw,
                poster_h = grid.ph,
                sub_text = sub,
                badge_right = prog_badge,
                badge_bottom = st_badge,
                on_select = opts.on_select,
                on_hold = opts.on_hold,
            }
        end
    else
        for _i, b in ipairs(slice) do
            local cp = coverPathForBook(settings, b, opts.cover_subdir)
            local thumb = hasValidCover(cp)
                and ImageWidget:new{
                    original_in_nightmode = true, file = cp,
                    width = s(46), height = s(64), scale_factor = 0, file_do_cache = true,
                }
                or UIKit.icon("book.opened", 28)
            local read_n = tonumber(b.read_chapters) or 0
            local total_n = tonumber(b.total_chapters) or 0
            local st = bookStatusTag(b)
            local sub_parts = {}
            if b.author and b.author ~= "" then sub_parts[#sub_parts + 1] = b.author end
            if st then sub_parts[#sub_parts + 1] = st end
            if total_n > 0 then sub_parts[#sub_parts + 1] = string.format("%d/%d章", read_n, total_n) end
            local detail = b.item_show_title and ("读至: " .. tostring(b.item_show_title))
                or (b.abstract and b.abstract ~= "" and tostring(b.abstract):gsub("%s+", " "):sub(1, 60)) or nil
            local trailing = opts.show_progress
                and UIKit.progressBar(read_n, total_n > 0 and total_n or nil, true, tonumber(b.progress))
                or nil
            col[#col + 1] = UIKit.SettingRow:new{
                width = width, inset = 4, row_height = 70, leading_width = 56,
                leading = thumb,
                label = b.title or _("未命名"),
                value = table.concat(sub_parts, " · "),
                detail_line = detail,
                trailing = trailing,
                hide_chevron = opts.show_progress == true,
                callback = function() if opts.on_select then opts.on_select(b) end end,
                hold_callback = opts.on_hold and function() opts.on_hold(b) end or nil,
            }
            col[#col + 1] = UIKit.hairline(width, Blitbuffer.COLOR_LIGHT_GRAY)
        end
    end

    self:loadCovers(slice, opts.cover_subdir)
    self.pagination = {
        page = cur_page,
        total = total_p,
        page_size = per_page,
        item_count = #books,
        has_more = opts.has_more == true,
        on_load_more = opts.on_load_more,
        go = function(n)
            if opts.set_page then opts.set_page(n) end
            self:refresh()
        end,
    }
    return FrameContainer:new{
        width = sw, height = bh, padding_left = inset, padding_right = inset,
        padding_top = 0, padding_bottom = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE, col,
    }
end

function Home:buildShelf(sw, bh)
    local settings = self.plugin.settings
    local raw_src = self.shelf_books or {}
    local raw = {}
    for i, b in ipairs(raw_src) do
        local lp = b and b.book_id and State.getLocalProgress and State.getLocalProgress(b.book_id) or nil
        if lp and (lp.chapter_idx or lp.item_id) then
            local copy = {}
            for k, v in pairs(b) do copy[k] = v end
            if lp.item_id and lp.item_id ~= "" then copy.item_id = lp.item_id end
            if lp.chapter_idx and lp.chapter_idx >= 1 then
                copy.read_chapters = lp.chapter_idx
                local tot = tonumber(copy.total_chapters) or tonumber(lp.total_chapters) or 0
                if tot > 0 then
                    copy.total_chapters = tot
                    copy.progress = math.min(1, lp.chapter_idx / tot)
                end
            end
            if lp.chapter_title and lp.chapter_title ~= "" then
                copy.item_show_title = lp.chapter_title
            end
            if lp.updated_at and lp.updated_at > (tonumber(copy.last_read_time) or 0) then
                copy.last_read_time = lp.updated_at
            end
            raw[i] = copy
        else
            raw[i] = b
        end
    end
    local sort_key = settings:get_shelf_sort()
    local sorted = sortBooks(raw, sort_key, settings:get_shelf_sort_asc())
    local books = sorted
    if self.shelf_filter and self.shelf_filter ~= "" then
        local kw = self.shelf_filter:lower()
        books = {}
        for _i, b in ipairs(sorted) do
            local t = tostring(b.title or ""):lower()
            local a = tostring(b.author or ""):lower()
            if t:find(kw, 1, true) or a:find(kw, 1, true) then
                books[#books + 1] = b
            end
        end
    end
    local logged = settings:is_cookie_configured() and "已登录" or "未登录"
    local status_line = string.format("%s · 共 %d 本 · 排序：%s · 长按直接续读",
        logged, #books, SORT_LABELS[sort_key] or sort_key)
    return self:buildBookCollection(sw, bh, {
        books = books,
        view_kind = "shelf",
        cover_subdir = "covers",
        show_progress = true,
        status_line = status_line,
        empty_text = self.shelf_filter and _("无匹配书籍，请点左上角菜单清除筛选。")
            or _("书架为空，请点左上角菜单「扫码登录」或「强制刷新书架」。"),
        page = self.shelf_page,
        set_page = function(n) self.shelf_page = n end,
        on_select = function(b) self:openBookToc(b, false) end,
        on_hold = function(b) self:continueReading(b) end,
    })
end

function Home:buildStore(sw, bh)
    local books = self.store_books or {}
    local status_line = self.store_loading
        and _("正在加载书城数据…")
        or string.format("已加载 %d 本 · 左上角菜单可切换榜单或搜索", #books)
    return self:buildBookCollection(sw, bh, {
        books = books,
        view_kind = "store",
        cover_subdir = "store_covers",
        show_progress = false,
        status_line = status_line,
        empty_text = self.store_loading and _("正在加载…") or _("暂无书籍，请点左上角菜单切换榜单或搜索。"),
        page = self.store_page,
        has_more = self.store_has_more,
        on_load_more = function() self:fetchStore(true) end,
        set_page = function(n) self.store_page = n end,
        on_select = function(b) self.plugin:showStoreBookDetail(b) end,
        on_hold = function(b) self:openBookToc(b, false) end,
    })
end

function Home:buildToc(sw, bh)
    local s = UIKit.scale
    local row_h = s(50)
    local per = math.max(1, math.floor((bh - s(4)) / row_h))
    self._toc_per_page = per

    local col = VerticalGroup:new{ align = "left" }
    local items = self:orderedChapters()
    if #items == 0 then
        col[#col + 1] = CenterContainer:new{
            dimen = Geom:new{ w = sw, h = bh },
            TextWidget:new{ text = _("正在加载目录…"), face = Font:getFace("smallinfofont", 17) },
        }
        self.pagination = nil
        return FrameContainer:new{
            width = sw, height = bh, padding = 0, margin = 0, bordersize = 0,
            background = Blitbuffer.COLOR_WHITE, col,
        }
    end

    local cached = Content.load_cache_index(self.plugin.settings, self.toc_book.book_id) or {}
    local cur_item_id = self:currentChapterItemId(self.toc_book)
    local total_p = math.max(1, math.ceil(#items / per))
    self.toc_page = math.max(1, math.min(self.toc_page, total_p))
    for i = (self.toc_page - 1) * per + 1, math.min(#items, self.toc_page * per) do
        local entry = items[i]
        local ch = entry.ch
        local item_id = tostring(ch.itemId or "")
        local is_cur = cur_item_id ~= nil and item_id == cur_item_id
        local is_cached = cached[item_id] ~= nil
        local tag = is_cur and "当前" or (is_cached and "已缓存" or "")
        col[#col + 1] = UIKit.SettingRow:new{
            width = sw, single_line = true, row_height = 49, inset = 18,
            label = ch.title or ("第 " .. tostring(entry.orig_idx) .. " 章"),
            trailing = tag ~= "" and TextWidget:new{
                text = tag,
                face = Font:getFace(is_cur and "smallinfofontbold" or "x_smallinfofont", 14),
                fgcolor = is_cur and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_DARK_GRAY,
            } or nil,
            callback = function()
                local book = self.toc_book
                local chapters = self.toc_chapters
                local orig_idx = entry.orig_idx
                self:closeSelf()
                self.plugin:openChapter(book, chapters, orig_idx)
            end,
        }
        col[#col + 1] = UIKit.hairline(sw, Blitbuffer.COLOR_LIGHT_GRAY)
    end
    self.pagination = {
        page = self.toc_page,
        total = total_p,
        page_size = per,
        item_count = #items,
        go = function(n) self.toc_page = n; self:refresh() end,
    }
    return FrameContainer:new{
        width = sw, height = bh, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE, col,
    }
end

function Home:buildDownloads(sw, bh)
    return CachePanel.build(self, sw, bh)
end

function Home:buildSettings(sw, bh)
    local s = UIKit.scale
    local pad_x = s(20)
    local w = sw - pad_x * 2
    local plugin = self.plugin
    local settings = plugin.settings
    self.pagination = nil
    local col = VerticalGroup:new{ align = "left", VerticalSpan:new{ width = s(10) } }

    if self.settings_route == "index" then
        local acc_val = settings:is_cookie_configured() and "已配置登录凭证（扫码/Cookie）" or "未登录 · 点此扫码登录"
        local sm = settings:get_ui_view("shelf")
        local shelf_val = (sm == "grid") and "封面网格 · 自动适配" or "列表视图"
        local cmt_on = settings:getParaReviewEnabled()
        local cmt_val = (cmt_on
            and ("标签开 · 长按" .. settings:get_comment_hold_ms() .. "ms · ")
            or "标签已关 · ")
            .. (settings:get_comment_side() == "left" and "左侧栏 " or "右侧栏 ")
            .. settings:get_comment_width() .. "% · 字号" .. settings:get_comment_font_size()
        local pre = H.prefetch_count(settings)
        local cmt_cache_s = settings:get_cache_include_comments()
            and (settings:get_comment_cache_mode() == "all" and "缓全部段评"
                or ("缓≥" .. settings:get_comment_min_count() .. "评"))
            or "仅缓正文"
        local read_val = (pre > 0 and ("预缓存 " .. pre .. " 章") or "预缓存已关")
            .. " · " .. cmt_cache_s
            .. " · 目录" .. (settings:get_toc_desc() and "倒序" or "正序")
        local about_val = "v" .. tostring(plugin.version or "2.16.36") .. " · 在线更新与调试日志"

        local entries = {
            { "账号与登录", acc_val, "account" },
            { "书架显示", shelf_val, "shelf" },
            { "评论侧栏", cmt_val, "comment" },
            { "阅读与同步", read_val, "reading" },
            { "更新与关于", about_val, "about" },
        }
        for _i, e in ipairs(entries) do
            col[#col + 1] = UIKit.SettingRow:new{
                width = sw, label = e[1], value = e[2],
                callback = function() self.settings_route = e[3]; self:refresh() end,
            }
            col[#col + 1] = UIKit.hairline(sw, Blitbuffer.COLOR_LIGHT_GRAY)
        end
        return FrameContainer:new{
            width = sw, height = bh, padding = 0, margin = 0, bordersize = 0,
            background = Blitbuffer.COLOR_WHITE, col,
        }
    end

    if self.settings_route == "account" then
        col[#col + 1] = TextWidget:new{
            text = "登录状态：" .. (settings:is_cookie_configured() and "已登录" or "未登录"),
            face = Font:getFace("smallinfofontbold", 17),
        }
        col[#col + 1] = VerticalSpan:new{ width = s(14) }
        col[#col + 1] = UIKit.flatButton{
            text = "扫码登录番茄小说", width = w, filled = true, show_parent = self,
            callback = function()
                local QRLogin = require("fanqie.qrlogin")
                QRLogin:new(plugin.client, settings, plugin):start()
            end,
        }
        col[#col + 1] = VerticalSpan:new{ width = s(12) }
        col[#col + 1] = UIKit.flatButton{
            text = "重新加载 config.lua 配置文件", width = w, show_parent = self,
            callback = function() plugin:loadConfigFile(false, true, true); self:refresh() end,
        }
        col[#col + 1] = VerticalSpan:new{ width = s(12) }
        col[#col + 1] = UIKit.flatButton{
            text = "退出登录（清除 Cookie）", width = w, show_parent = self,
            enabled = settings:is_cookie_configured(),
            callback = function()
                UIManager:show(ConfirmBox:new{
                    text = _("确定退出登录？将清除已保存的 Cookie。"),
                    ok_text = _("退出登录"), cancel_text = _("取消"),
                    ok_callback = function()
                        settings:reset_account()
                        self:refresh()
                    end,
                })
            end,
        }
    elseif self.settings_route == "shelf" then
        col[#col + 1] = optionRow(self, w, "书架视图模式",
            { { "grid", "封面网格（自动适配）" }, { "list", "列表视图" } },
            settings:get_ui_view("shelf"),
            function(v) settings:set_ui_view("shelf", v); self.shelf_page = 1 end)
        col[#col + 1] = optionRow(self, w, "书架排序",
            { { "last_read", "最近阅读" }, { "last_update", "最近更新" }, { "progress", "进度" }, { "title", "书名" } },
            settings:get_shelf_sort(),
            function(v) settings:set_shelf_sort(v); settings:flush(); self.shelf_page = 1 end)
    elseif self.settings_route == "comment" then
        col[#col + 1] = optionRow(self, w, "正文段评标签显示（未缓存虚框 / 已缓存实框）",
            { { true, "显示标签" }, { false, "隐藏标签" } },
            settings:getParaReviewEnabled(),
            function(v)
                State.setReviewEnabled(v)
                Content.sync_comment_tag_style(settings, v)
            end)
        col[#col + 1] = optionRow(self, w, "长按触发评论时长（标签及右侧至屏边）",
            { { 200, "200ms" }, { 300, "300ms" }, { 400, "400ms" }, { 500, "500ms" } },
            settings:get_comment_hold_ms(),
            function(v)
                settings:set_comment_hold_ms(v)
                if plugin.isCurrentDocFanqie and plugin:isCurrentDocFanqie() and plugin._applyHoldThreshold then
                    plugin:_applyHoldThreshold()
                end
            end)
        col[#col + 1] = optionRow(self, w, "评论侧栏弹出位置",
            { { "left", "左侧滑出" }, { "right", "右侧滑出" } },
            settings:get_comment_side(),
            function(v) settings:set_comment_side(v) end)
        col[#col + 1] = optionRow(self, w, "评论侧栏宽度",
            { { 55, "55%" }, { 65, "65%" }, { 70, "70%" }, { 80, "80%" }, { 85, "85%" } },
            settings:get_comment_width(),
            function(v) settings:set_comment_width(v) end)
        col[#col + 1] = optionRow(self, w, "评论文字大小",
            { { 14, "14" }, { 16, "16" }, { 18, "18" }, { 20, "20" }, { 22, "22" } },
            settings:get_comment_font_size(),
            function(v) settings:set_comment_font_size(v) end)
    elseif self.settings_route == "reading" then
        col[#col + 1] = optionRow(self, w, "后台预缓存后续章节数",
            { { 0, "关闭" }, { 1, "1 章" }, { 2, "2 章" }, { 3, "3 章" }, { 5, "5 章" } },
            H.prefetch_count(settings),
            function(v) plugin:setPreDownloadCount(v) end)
        col[#col + 1] = optionRow(self, w, "缓存章节时同时预缓存段评",
            { { true, "包含段评" }, { false, "仅正文" } },
            settings:get_cache_include_comments(),
            function(v) settings:set_cache_include_comments(v) end)
        col[#col + 1] = optionRow(self, w, "预缓存段评范围（包含段评时生效）",
            { { "count", "按阈值" }, { "all", "全部有评段" } },
            settings:get_comment_cache_mode(),
            function(v) settings:set_comment_cache_mode(v) end)
        col[#col + 1] = optionRow(self, w, "段评数量阈值（按阈值生效）",
            { { 5, "≥ 5条" }, { 10, "≥ 10条" }, { 20, "≥ 20条" }, { 50, "≥ 50条" } },
            settings:get_comment_min_count(),
            function(v) settings:set_comment_min_count(v) end)
        local cache = settings:get("cache") or {}
        col[#col + 1] = optionRow(self, w, "下载章节插图",
            { { true, "开启" }, { false, "关闭" } },
            cache.download_book_images ~= false,
            function(v) settings:set_cache_pref("download_book_images", v) end)
        col[#col + 1] = optionRow(self, w, "目录排序方向",
            { { false, "正序" }, { true, "倒序" } },
            settings:get_toc_desc(),
            function(v) settings:set_toc_desc(v) end)
    elseif self.settings_route == "about" then
        col[#col + 1] = TextWidget:new{
            text = "番茄小说插件 v" .. tostring(plugin.version or "2.16.36") .. "（Suwayomi 统一界面）",
            face = Font:getFace("smallinfofontbold", 17),
            max_width = w,
        }
        col[#col + 1] = VerticalSpan:new{ width = s(6) }
        col[#col + 1] = TextWidget:new{
            text = "缓存目录：" .. tostring(settings:get_download_dir()),
            face = Font:getFace("x_smallinfofont", 14),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = w,
        }
        col[#col + 1] = VerticalSpan:new{ width = s(16) }
        local adv = settings:get("advanced") or {}
        col[#col + 1] = optionRow(self, w, "调试日志",
            { { false, "关闭" }, { true, "开启" } },
            adv.developer_logs == true,
            function(v)
                local a = settings:get("advanced") or {}
                a.developer_logs = v
                settings:set("advanced", a)
                settings:flush()
            end)
        col[#col + 1] = UIKit.flatButton{
            text = "修改缓存目录…", width = w, show_parent = self,
            callback = function() plugin:showDownloadDirPicker() end,
        }
        col[#col + 1] = VerticalSpan:new{ width = s(12) }
        col[#col + 1] = UIKit.flatButton{
            text = "检查在线更新", width = w, show_parent = self,
            callback = function()
                local ok_u, UpdaterUI = pcall(require, "fanqie.updater_ui")
                if ok_u and UpdaterUI and UpdaterUI.check_update then
                    UpdaterUI.check_update(plugin)
                end
            end,
        }
    end

    return FrameContainer:new{
        width = sw, height = bh, padding_left = pad_x, padding_right = pad_x,
        padding_top = 0, padding_bottom = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE, col,
    }
end

-- =========================================================================
-- Assemble & Refresh (exact Suwayomi OverlapGroup + BottomContainer layout)
-- =========================================================================
function Home:refresh()
    if not self.alive then return end
    local screen = Screen:getSize()
    local tab_bar = UIKit.tabBar{
        width = screen.w,
        items = TABS,
        active = self.selected_tab,
        on_select = function(id) self:setTab(id) end,
    }
    local tab_h = tab_bar:getSize().h
    local main_h = screen.h - tab_h

    local acts = self:drawerActions()
    local header = UIKit.header{
        width = screen.w,
        title = self:pageTitle(),
        on_back = self:backAction(),
        on_menu = (acts and #acts > 0) and function() self:openDrawer() end or nil,
        on_close = function() self:closeSelf() end,
    }
    local hdr_h = header:getSize().h
    self.drawer_top = hdr_h
    self.drawer_height = main_h - hdr_h

    local has_pager = self.selected_tab ~= "settings"
    local pager_h = has_pager and UIKit.pagerHeight() or 0
    local body_h = main_h - hdr_h - pager_h
    self.pagination = nil

    local body
    if self.selected_tab == "settings" then
        body = self:buildSettings(screen.w, body_h)
    elseif self.selected_tab == "downloads" then
        body = self:buildDownloads(screen.w, body_h)
    elseif self.selected_tab == "store" then
        body = self:buildStore(screen.w, body_h)
    elseif self.toc_book then
        body = self:buildToc(screen.w, body_h)
    else
        body = self:buildShelf(screen.w, body_h)
    end

    local nav = VerticalGroup:new{ align = "center" }
    if has_pager then
        nav[#nav + 1] = UIKit.pager(self, screen.w, self.pagination or { page = 1, total = 1, go = function() end })
    end
    nav[#nav + 1] = tab_bar

    local main_frame = FrameContainer:new{
        width = screen.w, height = main_h, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{ align = "left", header, body },
    }
    local root = FrameContainer:new{
        width = screen.w, height = screen.h, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE,
        OverlapGroup:new{
            dimen = screen,
            main_frame,
            BottomContainer:new{ dimen = screen, nav },
        },
    }

    local old = self[1]
    self[1] = root
    if old then old:free(true) end
    UIManager:setDirty(self, "ui")
end

function Home:onSwipe(_, ges)
    if self.drawer then return true end
    local p = self.pagination
    if not p then return false end
    if ges.direction == "west" then
        if p.page < p.total then
            p.go(p.page + 1)
            return true
        elseif p.has_more and p.on_load_more then
            p.on_load_more()
            return true
        end
    elseif ges.direction == "east" and p.page > 1 then
        p.go(p.page - 1)
        return true
    end
    return false
end

return Home
