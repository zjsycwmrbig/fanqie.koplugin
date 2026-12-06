-- Non-blocking local batch cache queue for Fanqie (chapters + optional paragraph comments).
-- Runs chapters sequentially in Async child processes on Kindle so UI stays responsive.
local UIManager = require("ui/uimanager")
local ok_Async, Async = pcall(require, "fanqie.async")
local Client = require("fanqie.client")
local Content = require("fanqie.content")
local H = require("fanqie.helper")

local Queue = {}

local _tasks = {}
local _listeners = {}
local _paused = false
local _running = false
local _next_id = 1
local _plugin_ref = nil

local function notify()
    for fn in pairs(_listeners) do
        pcall(fn)
    end
end

function Queue.bindPlugin(plugin)
    _plugin_ref = plugin
end

function Queue.attach(fn)
    if fn then _listeners[fn] = true end
end

function Queue.detach(fn)
    if fn then _listeners[fn] = nil end
end

function Queue.list()
    return _tasks
end

function Queue.isGlobalPaused()
    return _paused == true
end

function Queue.tasksForBook(book_id)
    local out = {}
    local bid = tostring(book_id)
    for _i, t in ipairs(_tasks) do
        if tostring(t.book_id) == bid then
            out[#out + 1] = t
        end
    end
    return out
end

local function findNextTask()
    if _paused then return nil end
    for _i, t in ipairs(_tasks) do
        if t.state == "running" or t.state == "queued" then
            return t
        end
    end
    return nil
end

local stepNext

local function finishTask(t)
    if (t.ch_failed or 0) > 0 then
        t.state = (t.ch_done or 0) > 0 and "partial" or "failed"
    else
        t.state = "done"
    end
    t.active_title = nil
    t.updated_at = os.time()
    notify()
end

stepNext = function()
    if _running then return end
    local plugin = _plugin_ref
    if not (plugin and plugin.settings and ok_Async and Async and Async.run) then return end

    local task = findNextTask()
    if not task then return end

    task.state = "running"
    task.updated_at = os.time()

    -- Find next pending item in task
    local next_item = nil
    for _i, it in ipairs(task.items) do
        if it.status == "pending" then
            next_item = it
            break
        end
    end
    if not next_item then
        finishTask(task)
        UIManager:nextTick(stepNext)
        return
    end

    _running = true
    task.active_title = next_item.title or ("章节 " .. tostring(next_item.itemId))
    notify()

    local settings = plugin.settings
    local book_stub = { book_id = task.book_id, title = task.book_title }
    local chapter_stub = { itemId = next_item.itemId, title = next_item.title }
    local comment_mode = task.comment_mode or "none"
    local comment_min_count = tonumber(task.comment_min_count) or 10
    local want_review = (comment_mode ~= "none") or (settings:getParaReviewEnabled() ~= false)

    Async.run(function()
        local client = Client:new(settings)
        local item_id = tostring(chapter_stub.itemId)
        local html_path = Content.find_chapter_file(settings, book_stub.book_id, item_id)
        local para_reviews = nil
        local fetched_text = false

        if not html_path then
            local fetch_opts = {
                skip_cache_index = true,
                review = want_review,
                para_tap_whole = false,
            }
            local path, _ch, reviews = Content.fetch_chapter_html(client, settings, book_stub, chapter_stub, fetch_opts)
            if not path then error("章节抓取失败", 0) end
            html_path = path
            para_reviews = reviews
            fetched_text = true
        else
            if want_review then
                para_reviews = Content.load_para_reviews_index(settings, book_stub.book_id, item_id)
                -- 若老缓存未拉取段评索引且用户明确要求缓存评论，重拉一次正文带段评索引
                if (not para_reviews or #para_reviews == 0) and comment_mode ~= "none" then
                    local ok_r, path, _ch, reviews = pcall(Content.fetch_chapter_html, client, settings, book_stub, chapter_stub, {
                        skip_cache_index = true,
                        review = true,
                        para_tap_whole = false,
                    })
                    if ok_r and path then
                        html_path = path
                        para_reviews = reviews
                        fetched_text = true
                    end
                end
            end
        end

        local cmt_done, cmt_qual = 0, 0
        if comment_mode ~= "none" and html_path then
            cmt_done, cmt_qual = Content.prefetch_chapter_comments(
                client, settings, book_stub.book_id, item_id, html_path, para_reviews, {
                    comment_mode = comment_mode,
                    comment_min_count = comment_min_count,
                }
            )
        end
        return {
            path = html_path,
            fetched_text = fetched_text,
            cmt_done = cmt_done,
            cmt_qual = cmt_qual,
        }
    end, function(ok, res, err)
        _running = false
        if ok and type(res) == "table" and res.path then
            next_item.status = "done"
            task.ch_done = (task.ch_done or 0) + 1
            task.cmt_done = (task.cmt_done or 0) + (tonumber(res.cmt_done) or 0)
            task.cmt_total = (task.cmt_total or 0) + (tonumber(res.cmt_qual) or 0)
            -- Update cache index on main thread
            local idx = Content.load_cache_index(settings, task.book_id) or {}
            idx[tostring(next_item.itemId)] = res.path
            Content.save_cache_index(settings, task.book_id, idx)
        else
            next_item.status = "failed"
            task.ch_failed = (task.ch_failed or 0) + 1
            task.last_error = tostring(err or res or "下载失败")
        end
        task.updated_at = os.time()

        -- Check if task still has pending items
        local has_more = false
        for _i, it in ipairs(task.items) do
            if it.status == "pending" then has_more = true; break end
        end
        if not has_more then
            finishTask(task)
        else
            notify()
        end

        local delay = (ok and type(res) == "table" and not res.fetched_text and (res.cmt_done or 0) == 0)
            and 0.1 or H.next_request_delay(settings, task.ch_done or 1)
        UIManager:scheduleIn(delay, stepNext)
    end, { poll_interval = 0.2, timeout = 120, tag = "fanqie_batch_cache" })
end

function Queue.enqueue(book, chapters, opts)
    opts = opts or {}
    local items = {}
    for _i, ch in ipairs(chapters or {}) do
        if ch.itemId then
            items[#items + 1] = {
                itemId = tostring(ch.itemId),
                title = ch.title or "",
                status = "pending",
            }
        end
    end
    if #items == 0 then return nil, "没有可缓存的章节" end

    local task = {
        id = _next_id,
        book_id = tostring(book.book_id),
        book_title = book.title or ("书号 " .. tostring(book.book_id)),
        label = opts.label or string.format("批量 %d 章", #items),
        comment_mode = opts.comment_mode or "count",
        comment_min_count = tonumber(opts.comment_min_count) or 10,
        items = items,
        ch_total = #items,
        ch_done = 0,
        ch_failed = 0,
        cmt_done = 0,
        cmt_total = 0,
        state = _paused and "paused" or "queued",
        updated_at = os.time(),
    }
    _next_id = _next_id + 1
    table.insert(_tasks, 1, task)
    notify()
    UIManager:nextTick(stepNext)
    return task, nil
end

function Queue.pauseTask(id)
    for _i, t in ipairs(_tasks) do
        if t.id == id and (t.state == "running" or t.state == "queued") then
            t.state = "paused"
            t.updated_at = os.time()
            break
        end
    end
    notify()
end

function Queue.resumeTask(id)
    for _i, t in ipairs(_tasks) do
        if t.id == id and t.state == "paused" then
            t.state = "queued"
            t.updated_at = os.time()
            break
        end
    end
    _paused = false
    notify()
    UIManager:nextTick(stepNext)
end

function Queue.retryTask(id)
    for _i, t in ipairs(_tasks) do
        if t.id == id then
            local retried = 0
            for _j, it in ipairs(t.items) do
                if it.status == "failed" then
                    it.status = "pending"
                    retried = retried + 1
                end
            end
            if retried > 0 then
                t.ch_failed = 0
                t.last_error = nil
                t.state = _paused and "paused" or "queued"
                t.updated_at = os.time()
            end
            break
        end
    end
    notify()
    UIManager:nextTick(stepNext)
end

function Queue.removeTask(id)
    for i, t in ipairs(_tasks) do
        if t.id == id then
            table.remove(_tasks, i)
            break
        end
    end
    notify()
end

function Queue.pauseAll()
    _paused = true
    for _i, t in ipairs(_tasks) do
        if t.state == "running" or t.state == "queued" then
            t.state = "paused"
        end
    end
    notify()
end

function Queue.resumeAll()
    _paused = false
    for _i, t in ipairs(_tasks) do
        if t.state == "paused" then
            t.state = "queued"
        end
    end
    notify()
    UIManager:nextTick(stepNext)
end

function Queue.retryAllFailed()
    for _i, t in ipairs(_tasks) do
        local retried = 0
        for _j, it in ipairs(t.items) do
            if it.status == "failed" then
                it.status = "pending"
                retried = retried + 1
            end
        end
        if retried > 0 then
            t.ch_failed = 0
            t.last_error = nil
            t.state = _paused and "paused" or "queued"
        end
    end
    notify()
    UIManager:nextTick(stepNext)
end

function Queue.clearFinished()
    local kept = {}
    for _i, t in ipairs(_tasks) do
        if t.state ~= "done" then
            kept[#kept + 1] = t
        end
    end
    _tasks = kept
    notify()
end

return Queue
