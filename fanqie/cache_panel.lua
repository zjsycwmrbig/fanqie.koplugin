-- Hierarchical Cache Management & Batch Task Queue UI for Fanqie (aligned with Qidian / Suwayomi).
local Blitbuffer = require("ffi/blitbuffer")
local ButtonDialog = require("ui/widget/buttondialog")
local ConfirmBox = require("ui/widget/confirmbox")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local ImageWidget = require("ui/widget/imagewidget")
local InfoMessage = require("ui/widget/infomessage")
local InputDialog = require("ui/widget/inputdialog")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")
local lfs = require("libs/libkoreader-lfs")

local ok_Async, Async = pcall(require, "fanqie.async")
local CacheQueue = require("fanqie.cache_queue")
local Content = require("fanqie.content")
local ok_CoverCache, CoverCache = pcall(require, "fanqie.cover_cache")
local H = require("fanqie.helper")
local State = require("fanqie.state")
local UIKit = require("fanqie.ui_kit")

local ok_gettext, gettext = pcall(require, "gettext")
local _ = ok_gettext and gettext or function(text) return text end

local CachePanel = {}

local STATE_LABEL = {
    running = "下载中",
    queued = "排队中",
    paused = "已暂停",
    done = "已完成",
    partial = "部分失败",
    failed = "失败",
}

local function fmtBytes(n)
    n = tonumber(n) or 0
    if n < 1024 then return string.format("%d B", n) end
    if n < 1024 * 1024 then return string.format("%.1f KB", n / 1024) end
    return string.format("%.2f MB", n / (1024 * 1024))
end

local function fmtTime(ts)
    if not ts then return "" end
    local now = os.time()
    if os.date("%Y%m%d", ts) == os.date("%Y%m%d", now) then
        return os.date("%H:%M", ts)
    end
    return os.date("%m-%d %H:%M", ts)
end

local function confirm(txt, on_ok)
    UIManager:show(ConfirmBox:new{
        text = txt, ok_text = _("确定"), cancel_text = _("取消"),
        ok_callback = on_ok,
    })
end

local function policyDesc(mode, min_cnt)
    if mode == "none" then return "仅正文" end
    if mode == "all" then return "全部段评" end
    return string.format("≥%d评", tonumber(min_cnt) or 10)
end

local function currentStartIndex(book, chapters)
    local target = nil
    if State.current_book and tostring(State.current_book.book_id) == tostring(book.book_id)
            and State.current_chapters and State.current_chapter_index then
        local ch = State.current_chapters[State.current_chapter_index]
        if ch and ch.itemId then target = tostring(ch.itemId) end
    end
    if not target and book.item_id and tostring(book.item_id) ~= "" then
        target = tostring(book.item_id)
    end
    if target then
        for i, ch in ipairs(chapters) do
            if tostring(ch.itemId) == target then return i end
        end
    end
    local read_n = tonumber(book.read_chapters) or 0
    if read_n > 0 and read_n <= #chapters then return read_n end
    return 1
end

local function sliceFrom(chapters, start_idx, count)
    local out = {}
    local stop = (count and count > 0) and math.min(#chapters, start_idx + count - 1) or #chapters
    for i = start_idx, stop do
        out[#out + 1] = chapters[i]
    end
    return out, start_idx, stop
end

-- Open batch-cache picker with pre-selectable comment policy (matching Qidian).
function CachePanel.openBatchDialog(home, book, chapters, override_policy)
    local plugin = home.plugin
    local settings = plugin.settings

    local function showMenu(chs)
        local mode, min_cnt
        if override_policy then
            mode = override_policy.mode
            min_cnt = override_policy.min_count
        else
            local inc = settings:get_cache_include_comments()
            mode = inc and settings:get_comment_cache_mode() or "none"
            min_cnt = settings:get_comment_min_count()
        end
        local cmt_desc = policyDesc(mode, min_cnt)
        local start_idx = currentStartIndex(book, chs)

        local function enqueueSlice(list, s_i, e_i)
            local lbl = string.format("第%d~%d章", s_i, e_i)
            local task, err = CacheQueue.enqueue(book, list, {
                label = lbl,
                comment_mode = mode,
                comment_min_count = min_cnt,
            })
            if not task then
                UIManager:show(InfoMessage:new{ text = "创建任务失败: " .. tostring(err), timeout = 3 })
                return
            end
            UIManager:show(InfoMessage:new{
                text = string.format("已加入后台缓存：《%s》%s（%d章 · %s）",
                    book.title or book.book_id, lbl, task.ch_total, cmt_desc),
                timeout = 2.5,
            })
            if home and home.alive then home:refresh() end
        end

        local btns = {}
        local dlg
        local function addBtn(txt, fn)
            btns[#btns + 1] = {{ text = txt, callback = function()
                UIManager:close(dlg)
                fn()
            end }}
        end

        -- Pre-selectable comment policy right inside the batch dialog!
        addBtn("评论策略：" .. cmt_desc .. "（点此预选）", function()
            local pdlg
            local presets = {
                { "仅缓存正文（不缓评论）", "none", 0 },
                { "缓存 ≥ 5 条的段评", "count", 5 },
                { "缓存 ≥ 10 条的段评", "count", 10 },
                { "缓存 ≥ 20 条的段评", "count", 20 },
                { "缓存 ≥ 50 条的段评", "count", 50 },
                { "缓存全部有评段落", "all", 1 },
            }
            local pbtns = {}
            for _i, p in ipairs(presets) do
                pbtns[#pbtns + 1] = {{ text = p[1], callback = function()
                    UIManager:close(pdlg)
                    CachePanel.openBatchDialog(home, book, chs, { mode = p[2], min_count = p[3] })
                end }}
            end
            pdlg = ButtonDialog:new{ title = _("预选本次评论缓存范围"), buttons = pbtns }
            UIManager:show(pdlg)
        end)

        local function addRangeBtn(n)
            local list, s_i, e_i = sliceFrom(chs, start_idx, n)
            if #list == 0 then return end
            addBtn(string.format("缓存 第%d~%d章（%d章 · %s）", s_i, e_i, #list, cmt_desc), function()
                enqueueSlice(list, s_i, e_i)
            end)
        end

        addRangeBtn(10)
        addRangeBtn(30)
        addRangeBtn(50)

        addBtn("自定义缓存章数/范围…", function()
            local idlg
            idlg = InputDialog:new{
                title = string.format("输入章数或范围（当前第%d/%d章）", start_idx, #chs),
                input = "20",
                input_hint = "例如 20 或 10-50",
                buttons = {{
                    { text = _("取消"), callback = function() UIManager:close(idlg) end },
                    { text = _("开始缓存"), is_enter_default = true, callback = function()
                        local raw = (idlg:getInputText() or ""):match("^%s*(.-)%s*$")
                        UIManager:close(idlg)
                        local a, b = raw:match("^(%d+)%s*[-~]%s*(%d+)$")
                        if a and b then
                            local s_i = math.max(1, math.min(#chs, tonumber(a)))
                            local e_i = math.max(s_i, math.min(#chs, tonumber(b)))
                            local list = {}
                            for i = s_i, e_i do list[#list + 1] = chs[i] end
                            enqueueSlice(list, s_i, e_i)
                            return
                        end
                        local n = tonumber(raw)
                        if not n or n < 1 then
                            UIManager:show(InfoMessage:new{ text = _("请输入有效章数或范围"), timeout = 2 })
                            return
                        end
                        local list, s_i, e_i = sliceFrom(chs, start_idx, math.floor(n))
                        enqueueSlice(list, s_i, e_i)
                    end },
                }},
            }
            UIManager:show(idlg)
            idlg:onShowKeyboard()
        end)

        local rest, rs, re = sliceFrom(chs, start_idx, 0)
        if #rest > 0 then
            addBtn(string.format("缓存剩余全部 第%d~%d章（%d章）", rs, re, #rest), function()
                enqueueSlice(rest, rs, re)
            end)
        end

        dlg = ButtonDialog:new{
            title = string.format("批量缓存《%s》", book.title or book.book_id),
            buttons = btns,
        }
        UIManager:show(dlg)
    end

    if chapters and #chapters > 0 then
        showMenu(chapters)
        return
    end
    local cached = Content.load_catalog_cache(settings, book.book_id)
    if cached and #cached > 0 then
        showMenu(cached)
        return
    end
    if not (ok_Async and Async and Async.run and plugin:checkNetwork()) then return end
    plugin:showBusy(_("正在获取目录以创建缓存任务…"))
    local client = plugin.client
    local bid = book.book_id
    Async.run(function()
        return Content.fetch_catalog(client, { book_id = bid })
    end, function(ok, res, err)
        plugin:closeBusy()
        if not ok or type(res) ~= "table" or #res == 0 then
            UIManager:show(InfoMessage:new{ text = _("获取目录失败: ") .. tostring(err or "为空"), timeout = 3 })
            return
        end
        Content.save_catalog_cache(settings, bid, res)
        State.setDirectoryCache(bid, res)
        showMenu(res)
    end, { poll_interval = 0.25, timeout = 60, tag = "cache_toc" })
end

local function taskProgressText(t)
    local ch_s = string.format("正文 %d/%d章", t.ch_done or 0, t.ch_total or 0)
    if (t.ch_failed or 0) > 0 then ch_s = ch_s .. string.format("(失%d)", t.ch_failed) end
    local cmt_s = t.comment_mode == "none" and "仅正文"
        or string.format("评论 %d段", t.cmt_done or 0)
    return ch_s .. " · " .. cmt_s
end

local function taskDetailText(t)
    local st = STATE_LABEL[t.state] or tostring(t.state)
    if t.state == "running" and t.active_title then
        return st .. ": " .. tostring(t.active_title)
    elseif t.last_error and (t.state == "failed" or t.state == "partial") then
        return st .. " · " .. tostring(t.last_error)
    end
    return st .. " · " .. policyDesc(t.comment_mode, t.comment_min_count)
        .. (t.updated_at and (" · " .. fmtTime(t.updated_at)) or "")
end

local function openTaskMenu(home, t)
    local dlg
    local btns = {}
    local function add(txt, fn)
        btns[#btns + 1] = {{ text = txt, callback = function()
            UIManager:close(dlg)
            fn()
        end }}
    end
    if t.state == "running" or t.state == "queued" then
        add("暂停任务", function() CacheQueue.pauseTask(t.id) end)
    elseif t.state == "paused" then
        add("继续任务", function() CacheQueue.resumeTask(t.id) end)
    end
    if (t.ch_failed or 0) > 0 or t.state == "failed" or t.state == "partial" then
        add(string.format("重试失败项（%d 章）", t.ch_failed or 0), function()
            CacheQueue.retryTask(t.id)
        end)
    end
    add("管理《" .. t.book_title .. "》本机缓存", function()
        home.cache_sub = "books"
        home.cache_book = { book_id = t.book_id, title = t.book_title }
        home.dl_page = 1
        home:refresh()
    end)
    add("删除此任务", function() CacheQueue.removeTask(t.id) end)

    dlg = ButtonDialog:new{
        title = string.format("《%s》· %s", t.book_title, t.label or ""),
        buttons = btns,
    }
    UIManager:show(dlg)
end

local function scanCachedBooks(home)
    local settings = home.plugin.settings
    local title_map = {}
    for _i, b in ipairs(home.shelf_books or {}) do
        if b.book_id then title_map[tostring(b.book_id)] = b end
    end
    local out = {}
    local total_ch, total_cmt, total_bytes = 0, 0, 0
    local root = settings.cache_dir
    if H.dir_exists(root) then
        local ok_d, iter, dobj = pcall(lfs.dir, root)
        if ok_d and type(iter) == "function" then
            for entry in iter, dobj do
                if entry ~= "." and entry ~= ".." and entry ~= "covers" and entry ~= "store_covers" and entry ~= "comment_images" then
                    local bdir = H.join_path(root, entry)
                    if lfs.attributes(bdir, "mode") == "directory" then
                        local ch_cnt, cmt_cnt, bytes = 0, 0, 0
                        local ok_b, biter, bdobj = pcall(lfs.dir, bdir)
                        if ok_b and type(biter) == "function" then
                            for fn in biter, bdobj do
                                if fn ~= "." and fn ~= ".." then
                                    local fp = H.join_path(bdir, fn)
                                    local a = lfs.attributes(fp)
                                    if a and a.mode == "file" then
                                        bytes = bytes + (a.size or 0)
                                        if fn:match("^chapter_.*%.html$") then ch_cnt = ch_cnt + 1 end
                                    elseif a and a.mode == "directory" and fn == "para_comments" then
                                        local ok_p, piter, pdobj = pcall(lfs.dir, fp)
                                        if ok_p and type(piter) == "function" then
                                            for pfn in piter, pdobj do
                                                if pfn:match("^c_.*%.lua$") then
                                                    local pfp = H.join_path(fp, pfn)
                                                    local pa = lfs.attributes(pfp)
                                                    if pa then bytes = bytes + (pa.size or 0) end
                                                    local ok_d, tbl = pcall(dofile, pfp)
                                                    if ok_d and type(tbl) == "table" then
                                                        for _k in pairs(tbl) do cmt_cnt = cmt_cnt + 1 end
                                                    end
                                                elseif pfn:match("^p_.*%.lua$") then
                                                    cmt_cnt = cmt_cnt + 1
                                                    local pfp = H.join_path(fp, pfn)
                                                    local pa = lfs.attributes(pfp)
                                                    if pa then bytes = bytes + (pa.size or 0) end
                                                end
                                            end
                                        end
                                    end
                                end
                            end
                        end
                        if ch_cnt > 0 or cmt_cnt > 0 or bytes > 0 then
                            local sb = title_map[entry]
                            out[#out + 1] = {
                                book_id = entry,
                                book = sb or { book_id = entry, title = "书号 " .. entry },
                                title = (sb and sb.title) or ("书号 " .. entry),
                                chapters = ch_cnt,
                                comments = cmt_cnt,
                                bytes = bytes,
                            }
                            total_ch = total_ch + ch_cnt
                            total_cmt = total_cmt + cmt_cnt
                            total_bytes = total_bytes + bytes
                        end
                    end
                end
            end
        end
    end
    table.sort(out, function(a, b) return a.bytes > b.bytes end)
    return out, total_ch, total_cmt, total_bytes
end

local function buildQueueView(home, sw, bh, seg_bar, seg_h)
    local s = UIKit.scale
    local pad_x = s(16)
    local inner_w = sw - pad_x * 2
    local tasks = CacheQueue.list()
    local paused = CacheQueue.isGlobalPaused()

    local bw = math.floor((inner_w - s(12)) / 3)
    local controls = FrameContainer:new{
        width = sw, padding_left = pad_x, padding_right = pad_x,
        padding_top = s(6), padding_bottom = s(8),
        margin = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE,
        HorizontalGroup:new{
            align = "center",
            UIKit.flatButton{
                text = paused and "全部继续" or "全部暂停",
                width = bw, compact = true, filled = paused, show_parent = home,
                callback = function()
                    if paused then CacheQueue.resumeAll() else CacheQueue.pauseAll() end
                end,
            },
            HorizontalSpan:new{ width = s(6) },
            UIKit.flatButton{
                text = "重试失败", width = bw, compact = true, show_parent = home,
                callback = function() CacheQueue.retryAllFailed() end,
            },
            HorizontalSpan:new{ width = s(6) },
            UIKit.flatButton{
                text = "清已完成", width = bw, compact = true, show_parent = home,
                callback = function() CacheQueue.clearFinished() end,
            },
        },
    }

    local top_h = seg_h + controls:getSize().h + s(2)
    local row_h = s(78)
    local per = math.max(1, math.floor((bh - top_h - s(4)) / row_h))
    local total_p = math.max(1, math.ceil(math.max(1, #tasks) / per))
    home.dl_page = math.max(1, math.min(home.dl_page or 1, total_p))

    local col = VerticalGroup:new{
        align = "left", seg_bar, UIKit.hairline(sw, Blitbuffer.COLOR_LIGHT_GRAY),
        controls, UIKit.hairline(sw, Blitbuffer.COLOR_GRAY),
    }

    if #tasks == 0 then
        col[#col + 1] = FrameContainer:new{
            width = sw, padding = s(20), bordersize = 0, background = Blitbuffer.COLOR_WHITE,
            TextWidget:new{
                text = "暂无缓存任务。可在目录左上角菜单、左上角「从书架选书」或「按小说管理」中添加批量缓存任务。",
                face = Font:getFace("smallinfofont", 16),
                max_width = inner_w,
            },
        }
    else
        for i = (home.dl_page - 1) * per + 1, math.min(#tasks, home.dl_page * per) do
            local t = tasks[i]
            col[#col + 1] = UIKit.SettingRow:new{
                width = sw, row_height = 77, inset = 16,
                label = string.format("《%s》· %s", t.book_title, t.label or ""),
                value = taskProgressText(t),
                detail_line = taskDetailText(t),
                trailing = UIKit.progressBar(t.ch_done or 0, t.ch_total or 0, true),
                hide_chevron = true,
                callback = function() openTaskMenu(home, t) end,
            }
            col[#col + 1] = UIKit.hairline(sw, Blitbuffer.COLOR_LIGHT_GRAY)
        end
    end

    home.pagination = {
        page = home.dl_page, total = total_p, page_size = per, item_count = #tasks,
        go = function(n) home.dl_page = n; home:refresh() end,
    }
    return FrameContainer:new{
        width = sw, height = bh, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE, col,
    }
end

local function buildBookDetailView(home, sw, bh, book)
    local s = UIKit.scale
    local pad_x = s(16)
    local inner_w = sw - pad_x * 2
    local settings = home.plugin.settings
    local chapters = Content.book_cached_chapters(settings, book.book_id)
    local cmt_total, bytes_total = 0, 0
    for _i, ch in ipairs(chapters) do
        cmt_total = cmt_total + (ch.comments or 0)
        bytes_total = bytes_total + (ch.bytes or 0)
    end
    local btasks = CacheQueue.tasksForBook(book.book_id)
    local latest = btasks[1]

    local top_col = VerticalGroup:new{
        align = "left",
        TextWidget:new{
            text = string.format("已缓存 %d 章 · 评论 %d 段 · 约 %s",
                #chapters, cmt_total, fmtBytes(bytes_total)),
            face = Font:getFace("smallinfofontbold", 15),
            max_width = inner_w,
        },
    }
    if latest then
        top_col[#top_col + 1] = VerticalSpan:new{ width = s(4) }
        top_col[#top_col + 1] = TextWidget:new{
            text = "任务: " .. taskProgressText(latest) .. " (" .. (STATE_LABEL[latest.state] or "") .. ")",
            face = Font:getFace("x_smallinfofont", 14),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = inner_w,
        }
    end

    local bw = math.floor((inner_w - s(12)) / 3)
    top_col[#top_col + 1] = VerticalSpan:new{ width = s(8) }
    top_col[#top_col + 1] = HorizontalGroup:new{
        align = "center",
        UIKit.flatButton{
            text = "批量缓存", width = bw, compact = true, filled = true, show_parent = home,
            callback = function() CachePanel.openBatchDialog(home, book, nil) end,
        },
        HorizontalSpan:new{ width = s(6) },
        UIKit.flatButton{
            text = "清本书评论", width = bw, compact = true, show_parent = home,
            callback = function()
                confirm("清理《" .. (book.title or book.book_id) .. "》所有已缓存段评？", function()
                    Content.clear_book_para_comments(settings, book.book_id)
                    home.plugin._para_cache = {}
                    home:refresh()
                end)
            end,
        },
        HorizontalSpan:new{ width = s(6) },
        UIKit.flatButton{
            text = "清本书全部", width = bw, compact = true, show_parent = home,
            callback = function()
                confirm("清空《" .. (book.title or book.book_id) .. "》全部本地缓存？", function()
                    settings:clear_book_cache(book.book_id)
                    home.cache_book = nil
                    home.dl_page = 1
                    home:refresh()
                end)
            end,
        },
    }

    local top_box = FrameContainer:new{
        width = sw, padding_left = pad_x, padding_right = pad_x,
        padding_top = s(10), padding_bottom = s(10),
        margin = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE, top_col,
    }
    local top_h = top_box:getSize().h + s(1)
    local row_h = s(50)
    local per = math.max(1, math.floor((bh - top_h - s(4)) / row_h))
    local total_p = math.max(1, math.ceil(math.max(1, #chapters) / per))
    home.dl_page = math.max(1, math.min(home.dl_page or 1, total_p))

    local col = VerticalGroup:new{ align = "left", top_box, UIKit.hairline(sw, Blitbuffer.COLOR_GRAY) }
    if #chapters == 0 then
        col[#col + 1] = FrameContainer:new{
            width = sw, padding = s(20), bordersize = 0, background = Blitbuffer.COLOR_WHITE,
            TextWidget:new{
                text = "本书暂无已缓存章节，点击上方「批量缓存」即可开始。",
                face = Font:getFace("smallinfofont", 16),
                max_width = inner_w,
            },
        }
    else
        local catalog = Content.load_catalog_cache(settings, book.book_id) or {}
        for i = (home.dl_page - 1) * per + 1, math.min(#chapters, home.dl_page * per) do
            local ch = chapters[i]
            local tag = ch.comments > 0
                and string.format("%d段评 · %s", ch.comments, fmtBytes(ch.bytes))
                or fmtBytes(ch.bytes)
            col[#col + 1] = UIKit.SettingRow:new{
                width = sw, single_line = true, row_height = 49, inset = 16,
                label = ch.title,
                trailing = TextWidget:new{
                    text = tag,
                    face = Font:getFace("x_smallinfofont", 13),
                    fgcolor = Blitbuffer.COLOR_DARK_GRAY,
                },
                callback = function()
                    home:closeSelf()
                    if ch.orig_idx and #catalog > 0 then
                        home.plugin:openChapter(book, catalog, ch.orig_idx)
                    else
                        home.plugin:showReaderUI(ch.path, { itemId = ch.item_id, title = ch.title })
                    end
                end,
                hold_callback = function()
                    confirm("删除已缓存章节「" .. ch.title .. "」？", function()
                        Content.clear_single_chapter(settings, book.book_id, ch.item_id)
                        home:refresh()
                    end)
                end,
            }
            col[#col + 1] = UIKit.hairline(sw, Blitbuffer.COLOR_LIGHT_GRAY)
        end
    end

    home.pagination = {
        page = home.dl_page, total = total_p, page_size = per, item_count = #chapters,
        go = function(n) home.dl_page = n; home:refresh() end,
    }
    return FrameContainer:new{
        width = sw, height = bh, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE, col,
    }
end

local function buildBooksView(home, sw, bh, seg_bar, seg_h)
    local s = UIKit.scale
    local pad_x = s(16)
    local inner_w = sw - pad_x * 2
    local settings = home.plugin.settings
    local list, total_ch, total_cmt, total_bytes = scanCachedBooks(home)

    -- Include books with active tasks even if nothing written yet
    local by_id = {}
    for _i, b in ipairs(list) do by_id[tostring(b.book_id)] = b end
    for _i, t in ipairs(CacheQueue.list()) do
        if not by_id[tostring(t.book_id)] then
            local rec = {
                book_id = tostring(t.book_id),
                book = { book_id = tostring(t.book_id), title = t.book_title },
                title = t.book_title,
                chapters = 0, comments = 0, bytes = 0,
            }
            by_id[rec.book_id] = rec
            list[#list + 1] = rec
        end
    end

    local summary_box = FrameContainer:new{
        width = sw, padding_left = pad_x, padding_right = pad_x,
        padding_top = s(8), padding_bottom = s(8),
        margin = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE,
        TextWidget:new{
            text = string.format("总占用 %s · %d 本书 · 章节 %d · 评论 %d 段",
                fmtBytes(total_bytes), #list, total_ch, total_cmt),
            face = Font:getFace("x_smallinfofont", 14),
            fgcolor = Blitbuffer.COLOR_DARK_GRAY,
            max_width = inner_w,
        },
    }

    local top_h = seg_h + summary_box:getSize().h + s(2)
    local row_h = s(74)
    local per = math.max(1, math.floor((bh - top_h - s(4)) / row_h))
    local total_p = math.max(1, math.ceil(math.max(1, #list) / per))
    home.dl_page = math.max(1, math.min(home.dl_page or 1, total_p))

    local col = VerticalGroup:new{
        align = "left", seg_bar, UIKit.hairline(sw, Blitbuffer.COLOR_LIGHT_GRAY),
        summary_box, UIKit.hairline(sw, Blitbuffer.COLOR_GRAY),
    }

    if #list == 0 then
        col[#col + 1] = FrameContainer:new{
            width = sw, padding = s(20), bordersize = 0, background = Blitbuffer.COLOR_WHITE,
            TextWidget:new{
                text = "暂无按小说分类的本地缓存。",
                face = Font:getFace("smallinfofont", 16),
                max_width = inner_w,
            },
        }
    else
        for i = (home.dl_page - 1) * per + 1, math.min(#list, home.dl_page * per) do
            local b = list[i]
            local cp = ok_CoverCache and CoverCache and CoverCache.find and CoverCache.find(settings, b.book) or nil
            local thumb = (cp and H.file_exists(cp))
                and ImageWidget:new{
                    original_in_nightmode = true, file = cp,
                    width = s(44), height = s(60), scale_factor = 0, file_do_cache = true,
                }
                or UIKit.icon("book.opened", 26)
            local btasks = CacheQueue.tasksForBook(b.book_id)
            local t_line = btasks[1] and string.format("任务[%s]: %s",
                STATE_LABEL[btasks[1].state] or "", taskProgressText(btasks[1])) or nil
            col[#col + 1] = UIKit.SettingRow:new{
                width = sw, row_height = 73, inset = 12, leading_width = 54,
                leading = thumb,
                label = b.title,
                value = string.format("已缓存 %d 章 · 评论 %d 段 · %s",
                    b.chapters, b.comments or 0, fmtBytes(b.bytes)),
                detail_line = t_line,
                callback = function()
                    home.cache_book = b.book
                    home.dl_page = 1
                    home:refresh()
                end,
            }
            col[#col + 1] = UIKit.hairline(sw, Blitbuffer.COLOR_LIGHT_GRAY)
        end
    end

    home.pagination = {
        page = home.dl_page, total = total_p, page_size = per, item_count = #list,
        go = function(n) home.dl_page = n; home:refresh() end,
    }
    return FrameContainer:new{
        width = sw, height = bh, padding = 0, margin = 0, bordersize = 0,
        background = Blitbuffer.COLOR_WHITE, col,
    }
end

function CachePanel.build(home, sw, bh)
    if home.cache_book then
        return buildBookDetailView(home, sw, bh, home.cache_book)
    end
    local s = UIKit.scale
    local pad_x = s(16)
    local inner_w = sw - pad_x * 2
    local sub = home.cache_sub or "queue"
    local bw = math.floor((inner_w - s(8)) / 2)
    local tasks = CacheQueue.list()
    local books = scanCachedBooks(home)

    local seg_bar = FrameContainer:new{
        width = sw, padding_left = pad_x, padding_right = pad_x,
        padding_top = s(8), padding_bottom = s(8),
        margin = 0, bordersize = 0, background = Blitbuffer.COLOR_WHITE,
        HorizontalGroup:new{
            align = "center",
            UIKit.flatButton{
                text = string.format("缓存任务 (%d)", #tasks),
                width = bw, compact = true, filled = (sub == "queue"), show_parent = home,
                callback = function()
                    home.cache_sub = "queue"
                    home.dl_page = 1
                    home:refresh()
                end,
            },
            HorizontalSpan:new{ width = s(8) },
            UIKit.flatButton{
                text = string.format("按小说管理 (%d)", #books),
                width = bw, compact = true, filled = (sub == "books"), show_parent = home,
                callback = function()
                    home.cache_sub = "books"
                    home.dl_page = 1
                    home:refresh()
                end,
            },
        },
    }
    local seg_h = seg_bar:getSize().h
    if sub == "books" then
        return buildBooksView(home, sw, bh, seg_bar, seg_h)
    end
    return buildQueueView(home, sw, bh, seg_bar, seg_h)
end

return CachePanel
