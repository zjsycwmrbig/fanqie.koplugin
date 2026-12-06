-- Non-full-width modal side-sheet comment viewer (minimal, compact, paginated, NO scrollbar).
-- Unified with Qidian / Suwayomi flat e-ink style:
--   * Side ("left" | "right"), width (55%..85%), and font size (14..22) configurable in Settings.
--   * Compact per-comment layout: username + likes + comment body + hairline divider.
--   * Pure dynamic pagination with Suwayomi Pager + JumpDialog; supports cursor load-more (`has_more`).
--   * Tap anywhere on comment body or outside closes the sheet; Header & Pager remain clickable.
local Blitbuffer = require("ffi/blitbuffer")
local CenterContainer = require("ui/widget/container/centercontainer")
local Device = require("device")
local Font = require("ui/font")
local FrameContainer = require("ui/widget/container/framecontainer")
local Geom = require("ui/geometry")
local GestureRange = require("ui/gesturerange")
local HorizontalGroup = require("ui/widget/horizontalgroup")
local HorizontalSpan = require("ui/widget/horizontalspan")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextBoxWidget = require("ui/widget/textboxwidget")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local VerticalGroup = require("ui/widget/verticalgroup")
local VerticalSpan = require("ui/widget/verticalspan")

local ok_emoji, EmojiFont = pcall(require, "fanqie.emoji_font")
local ok_emo, Emoticon = pcall(require, "fanqie.emoticon")
local UIKit = require("fanqie.ui_kit")

local ok_gettext, gettext = pcall(require, "gettext")
local _ = ok_gettext and gettext or function(text) return text end

local Screen = Device.screen

local function decodeText(str)
    local s = tostring(str or "")
    if ok_emo and Emoticon and Emoticon.decode then
        local ok, out = pcall(Emoticon.decode, s)
        if ok and type(out) == "string" then s = out end
    end
    return (s:gsub("%s+", " "):match("^%s*(.-)%s*$") or "")
end

local function faceWithEmoji(name, sz)
    local f = Font:getFace(name, sz)
    if ok_emoji and EmojiFont and EmojiFont.with_fallback then
        local ok, out = pcall(EmojiFont.with_fallback, f)
        if ok and out then return out end
    end
    return f
end

local CommentView = InputContainer:extend{
    modal = true,
    stop_events_propagation = true,
    title = "",
    comments = nil,
    total = 0,
    has_more = false,
    page = 1,
    side = "right",
    width_pct = 65,
    font_size = 16,
    on_refresh = nil,
    on_load_more = nil,
    on_close = nil,
}

local function buildRow(c, content_w, body_sz)
    local s = UIKit.scale
    local user_sz = math.max(12, body_sz - 2)
    local likes_sz = math.max(11, body_sz - 3)

    local user = decodeText(c.user_name or c.username or _("匿名"))
    if user == "" then user = _("匿名") end
    if type(c.titles) == "table" and #c.titles > 0 then
        local first_t = tostring(c.titles[1] or ""):match("^%s*(.-)%s*$")
        if first_t == "作者" then
            user = user .. " [作者]"
        end
    end

    local likes = tonumber(c.digg_count or c.like_count) or 0
    local likes_w = TextWidget:new{
        text = "赞 " .. tostring(likes),
        face = Font:getFace("x_smallinfofont", likes_sz),
        fgcolor = Blitbuffer.COLOR_DARK_GRAY,
    }
    local lw = likes_w:getSize().w
    local user_w = TextWidget:new{
        text = user,
        face = faceWithEmoji("smallinfofontbold", user_sz),
        max_width = math.max(s(60), content_w - lw - s(12)),
    }
    local gap = math.max(s(6), content_w - user_w:getSize().w - lw)
    local head = HorizontalGroup:new{
        align = "center",
        user_w,
        HorizontalSpan:new{ width = gap },
        likes_w,
    }

    local txt = decodeText(c.text or c.content or "")
    if txt == "" then txt = _("（无文字内容）") end
    local body = TextBoxWidget:new{
        text = txt,
        face = faceWithEmoji("cfont", body_sz),
        width = content_w,
        line_height = 0.16,
    }
    return VerticalGroup:new{
        align = "left",
        VerticalSpan:new{ width = s(6) },
        head,
        VerticalSpan:new{ width = s(2) },
        body,
        VerticalSpan:new{ width = s(6) },
        UIKit.hairline(content_w, Blitbuffer.COLOR_LIGHT_GRAY),
    }
end

function CommentView:init()
    self.comments = self.comments or {}
    local bounds = Screen:getSize()
    local pct = math.max(55, math.min(85, tonumber(self.width_pct) or 65))
    local side = (self.side == "left") and "left" or "right"
    local pw = math.floor(bounds.w * pct / 100)
    local px = (side == "left") and 0 or (bounds.w - pw)

    self._side = side
    self.font_size = math.max(12, math.min(24, tonumber(self.font_size) or 16))
    self.dimen = Geom:new{ x = px, y = 0, w = pw, h = bounds.h }
    self.ges_events = {
        TapOutside = { GestureRange:new{ ges = "tap", range = bounds } },
        Swipe = { GestureRange:new{ ges = "swipe", range = bounds } },
    }
    if Device:hasKeys() then
        self.key_events = { CloseComments = { { Device.input.group.Back } } }
    end
    self:paginate()
    self:build()
end

function CommentView:show()
    UIManager:show(self, "ui", self.dimen, self.dimen.x, self.dimen.y)
end

function CommentView:dismiss()
    local cb = self.on_close
    self.on_close = nil
    UIManager:close(self, "ui", self.dimen)
    if cb then pcall(cb) end
    return true
end
CommentView.onCloseComments = CommentView.dismiss
CommentView.onClose = CommentView.dismiss

function CommentView:paginate()
    local s = UIKit.scale
    local border = s(1)
    local inner_w = self.dimen.w - 2 * border
    local pad_x = s(14)
    local content_w = inner_w - pad_x * 2
    local avail_h = self.dimen.h - 2 * border - UIKit.headerHeight() - UIKit.pagerHeight() - s(10)

    -- Store plain comment DATA tables per page (never live widgets!),
    -- so freeing old page widgets on redraw never destroys previously visited pages.
    self._content_w = content_w
    self._pages = {}
    local cur_page, cur_h = {}, 0
    for _i, c in ipairs(self.comments) do
        local probe = buildRow(c, content_w, self.font_size)
        local rh = probe:getSize().h
        probe:free(true)
        if #cur_page > 0 and cur_h + rh > avail_h then
            self._pages[#self._pages + 1] = cur_page
            cur_page = { c }
            cur_h = rh
        else
            cur_page[#cur_page + 1] = c
            cur_h = cur_h + rh
        end
    end
    if #cur_page > 0 then self._pages[#self._pages + 1] = cur_page end
    if #self._pages == 0 then self._pages[1] = {} end
    self.page = math.max(1, math.min(self.page, #self._pages))
end

local BodyTap = InputContainer:extend{ on_tap = nil, tap_range = nil }
function BodyTap:init()
    self.ges_events = { TapBody = { GestureRange:new{ ges = "tap", range = self.tap_range or self.dimen } } }
end
function BodyTap:onTapBody()
    if self.on_tap then self.on_tap() end
    return true
end

function CommentView:build()
    local s = UIKit.scale
    local border = s(1)
    local inner_w = self.dimen.w - 2 * border
    local inner_h = self.dimen.h - 2 * border
    local pad_x = s(14)
    local body_h = inner_h - UIKit.headerHeight() - UIKit.pagerHeight()

    local count_n = math.max(tonumber(self.total) or 0, #self.comments)
    local hdr_title = string.format("%s（%d）", self.title ~= "" and self.title or _("段评"), count_n)
    local header = UIKit.header{
        width = inner_w,
        title = hdr_title,
        compact = true,
        on_refresh = self.on_refresh and function()
            local fn = self.on_refresh
            self:dismiss()
            fn()
        end or nil,
        on_close = function() self:dismiss() end,
    }

    local page_items = self._pages[self.page] or {}
    local body_content
    if #page_items == 0 then
        body_content = CenterContainer:new{
            dimen = Geom:new{ w = inner_w, h = body_h },
            TextWidget:new{ text = _("暂无评论"), face = Font:getFace("smallinfofont", 17) },
        }
    else
        local col = VerticalGroup:new{ align = "left" }
        for _i, c in ipairs(page_items) do
            col[#col + 1] = buildRow(c, self._content_w, self.font_size)
        end
        body_content = FrameContainer:new{
            width = inner_w,
            height = body_h,
            padding_left = pad_x,
            padding_right = pad_x,
            padding_top = s(2),
            padding_bottom = 0,
            margin = 0,
            bordersize = 0,
            background = Blitbuffer.COLOR_WHITE,
            col,
        }
    end

    local body_wrap = BodyTap:new{
        dimen = Geom:new{ w = inner_w, h = body_h },
        tap_range = Geom:new{
            x = self.dimen.x + border,
            y = self.dimen.y + border + UIKit.headerHeight(),
            w = inner_w,
            h = body_h,
        },
        on_tap = function() self:dismiss() end,
        body_content,
    }

    local pager = UIKit.pager(self, inner_w, {
        page = self.page,
        total = #self._pages,
        has_more = self.has_more == true,
        on_load_more = self.on_load_more and function()
            self.on_load_more(self)
        end or nil,
        go = function(p)
            self.page = p
            self:redraw()
        end,
    })

    local old = self[1]
    self[1] = FrameContainer:new{
        width = self.dimen.w,
        height = self.dimen.h,
        padding = 0,
        margin = 0,
        bordersize = border,
        color = Blitbuffer.COLOR_BLACK,
        background = Blitbuffer.COLOR_WHITE,
        VerticalGroup:new{ align = "left", header, body_wrap, pager },
    }
    if old then old:free(true) end
end

function CommentView:updateData(comments, total, has_more, target_page)
    self.comments = comments or {}
    self.total = tonumber(total) or #self.comments
    self.has_more = has_more == true
    local prev_pages = #self._pages
    self:paginate()
    if target_page then
        self.page = math.max(1, math.min(target_page, #self._pages))
    elseif #self._pages > prev_pages then
        self.page = prev_pages + 1
    end
    self:redraw()
end

function CommentView:redraw()
    self:build()
    UIManager:setDirty(self, "ui", self.dimen)
end

function CommentView:onTapOutside(_, ges)
    if ges.pos:notIntersectWith(self.dimen) then
        self:dismiss()
        return true
    end
    -- Let taps inside the panel propagate to Header buttons, Pager buttons, and BodyTap (which closes).
    return false
end

function CommentView:onSwipe(_, ges)
    if ges.pos:notIntersectWith(self.dimen) then
        self:dismiss()
        return true
    end
    if ges.direction == "west" then
        if self.page < #self._pages then
            self.page = self.page + 1
            self:redraw()
        elseif self.has_more and self.on_load_more then
            self.on_load_more(self)
        end
        return true
    elseif ges.direction == "east" and self.page > 1 then
        self.page = self.page - 1
        self:redraw()
        return true
    end
    return true
end

return CommentView
