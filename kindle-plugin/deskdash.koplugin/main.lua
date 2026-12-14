--[[--
DeskDash: a landscape desk dashboard for Kindle Paperwhite running KOReader.

Shows clock, calendar, Shanghai weather, six todos, battery level and
host connection status.
Weather is fetched by the device directly from Open-Meteo.
Todos come from a small service on the Mac, with a local cache so the
dashboard still works when the Mac is asleep.

Layout notes:
- All sizes are device pixels. Font:getFace is fed raw pixels on purpose;
  running them through Screen:scaleBySize on a 300dpi PW3 inflated text
  far beyond the boxes and caused overlap.
- Layout is computed from the actual blitbuffer size, not Screen's cached
  size, so a just-broadcast rotation cannot leave us drawing into stale
  dimensions.
- E-ink refresh: routine repaints use non-flashing "ui" updates, with one
  flashing "full" refresh every FULL_REFRESH_INTERVAL. We avoid "partial"
  because KOReader promotes it to full on its own every FULL_REFRESH_COUNT
  (default 6) repaints, which would defeat our own cadence.
--]]--

local Blitbuffer = require("ffi/blitbuffer")
local DataStorage = require("datastorage")
local Event = require("ui/event")
local Font = require("ui/font")
local Geom = require("ui/geometry")
local InputContainer = require("ui/widget/container/inputcontainer")
local TextWidget = require("ui/widget/textwidget")
local UIManager = require("ui/uimanager")
local WidgetContainer = require("ui/widget/container/widgetcontainer")
local Device = require("device")
local Screen = Device.screen
local socket = require("socket")
local ltn12 = require("ltn12")
local socketutil = require("socketutil")
local JSON = require("json")
local logger = require("logger")
local _ = require("gettext")
local PluginShare = require("pluginshare")

local M = {}

-- Routine repaints are non-flashing "ui"; a flashing "full" refresh is forced
-- at most once every five minutes. A full refresh also resets KOReader's
-- internal partial-refresh promotion counter, so the two cadences stay in sync.
local FULL_REFRESH_INTERVAL = 300 -- seconds

local SETTINGS_DIR = DataStorage:getSettingsDir()
local CONFIG_FILE = SETTINGS_DIR .. "/deskdash_config.json"
local CACHE_FILE = SETTINGS_DIR .. "/deskdash_cache.json"

local DEFAULT_CONFIG = {
    service_base = "https://YOUR_DOMAIN/deskdash",
    -- Optional HTTP Basic Auth. Leave empty if the proxy is open (e.g. LAN).
    auth_user = "",
    auth_password = "",
    -- Old Kindle firmware may reject modern CA chains. When service_base is
    -- HTTPS, retry over plain HTTP if TLS fails. NOTE: Basic Auth credentials
    -- travel in cleartext on that fallback path — set false on untrusted nets.
    allow_http_fallback = true,
    weather_lat = 31.2304,
    weather_lon = 121.4737,
    weather_url = "https://api.open-meteo.com/v1/forecast",
    boot_dashboard = true,
    state_interval = 120,
    weather_interval = 1800,
}

local WMO = {
    [0] = "晴", [1] = "晴间多云", [2] = "多云", [3] = "阴",
    [45] = "雾", [48] = "冻雾",
    [51] = "小毛雨", [53] = "毛雨", [55] = "大毛雨", [56] = "冻毛雨", [57] = "冻毛雨",
    [61] = "小雨", [63] = "中雨", [65] = "大雨", [66] = "冻雨", [67] = "冻雨",
    [71] = "小雪", [73] = "中雪", [75] = "大雪", [77] = "米雪",
    [80] = "阵雨", [81] = "阵雨", [82] = "强阵雨", [85] = "阵雪", [86] = "阵雪",
    [95] = "雷阵雨", [96] = "雷暴", [99] = "强雷暴",
}

-- Columns are Sunday-first, matching os.date().wday.
local WEEK_CN = { "日", "一", "二", "三", "四", "五", "六" }

-- Keep the device awake while the board is visible. Otherwise Kindle's idle
-- timer suspends KOReader and the book-cover screensaver covers the dashboard.
-- Uses the same lipc property as KOReader's built-in "Keep alive" plugin, and
-- also pauses KOReader's own auto-suspend plugin. Both are restored when the
-- user taps "进入微信读书".
local keepalive_active = false
local keepalive_saved_pause = nil

local function setDashboardKeepAlive(enable)
    if not Device:isKindle() then return end
    if enable then
        if keepalive_active then return end
        keepalive_active = true
        keepalive_saved_pause = PluginShare.pause_auto_suspend
        PluginShare.pause_auto_suspend = true
        os.execute("lipc-set-prop com.lab126.powerd preventScreenSaver 1")
        logger.info("DeskDash: keepalive enabled")
    else
        if not keepalive_active then return end
        keepalive_active = false
        PluginShare.pause_auto_suspend = keepalive_saved_pause and true or false
        keepalive_saved_pause = nil
        os.execute("lipc-set-prop com.lab126.powerd preventScreenSaver 0")
        logger.info("DeskDash: keepalive restored")
    end
end

local function readJsonFile(path)
    local f = io.open(path, "r")
    if not f then return nil end
    local s = f:read("*a")
    f:close()
    local ok, data = pcall(JSON.decode, s)
    if ok and type(data) == "table" then return data end
    return nil
end

local function writeJsonFile(path, obj)
    local ok, encoded = pcall(JSON.encode, obj)
    if not ok then return false end
    local f = io.open(path, "w")
    if not f then return false end
    f:write(encoded)
    f:close()
    return true
end

local function loadConfig()
    local cfg = {}
    for k, v in pairs(DEFAULT_CONFIG) do cfg[k] = v end
    local user = readJsonFile(CONFIG_FILE)
    if user then
        for k, v in pairs(user) do cfg[k] = v end
    end
    return cfg
end

local function shanghaiNow()
    return os.date("!*t", os.time() + 8 * 3600)
end

local function fmtDate(t)
    return string.format("%04d年%02d月%02d日 星期%s", t.year, t.month, t.day, WEEK_CN[t.wday] or "")
end

local function daysInMonth(year, month)
    local next_month = month == 12 and 1 or month + 1
    local next_year = month == 12 and year + 1 or year
    -- Use local time consistently (no "!" prefix): mixing os.time's local
    -- interpretation with os.date's UTC read shifts the date by one day.
    local t = os.date("*t", os.time({ year = next_year, month = next_month, day = 1, hour = 12, min = 0, sec = 0 }))
    local d = os.date("*t", os.time({ year = t.year, month = t.month, day = 1, hour = 12, min = 0, sec = 0 }) - 86400)
    return d.day
end

-- Weekday label for an ISO date "2026-11-20" -> "周五". Both os.time and
-- os.date use local time with hour=12, so no UTC/DST off-by-one shift.
local function weekdayOfISO(iso)
    if not iso or #iso < 10 then return "" end
    local y, mo, d = tonumber(iso:sub(1, 4)), tonumber(iso:sub(6, 7)), tonumber(iso:sub(9, 10))
    if not (y and mo and d) then return "" end
    local wday = os.date("*t", os.time({ year = y, month = mo, day = d, hour = 12, min = 0, sec = 0 })).wday
    return "周" .. (WEEK_CN[wday] or "")
end

-- Prefer the real drawing surface over Screen's cached dimensions: a
-- SetRotationMode broadcast may not have propagated when paintTo runs.
local function surfaceSize(bb)
    if bb and bb.getWidth and bb.getHeight then
        local w, h = bb:getWidth(), bb:getHeight()
        if w and h and w > 0 and h > 0 then return w, h end
    end
    return Screen:getWidth(), Screen:getHeight()
end

local function textSize(text, size, bold)
    local tw = TextWidget:new{
        text = tostring(text),
        face = Font:getFace("cfont", size),
        bold = bold and true or false,
        padding = 0,
    }
    local sz = tw:getSize()
    return sz.w, sz.h
end

local function drawText(bb, text, x, y, size, bold, color)
    if text == nil or text == "" then return 0, 0 end
    local tw = TextWidget:new{
        text = tostring(text),
        face = Font:getFace("cfont", size),
        bold = bold and true or false,
        fgcolor = color or Blitbuffer.COLOR_BLACK,
        padding = 0,
    }
    local sz = tw:getSize()
    tw:paintTo(bb, x, y)
    return sz.w, sz.h
end

local function drawTextRight(bb, text, right_x, y, size, bold, color)
    local w = textSize(text, size, bold)
    return drawText(bb, text, right_x - w, y, size, bold, color)
end

local function drawTextCenter(bb, text, center_x, y, size, bold, color)
    local w = textSize(text, size, bold)
    return drawText(bb, text, center_x - math.floor(w / 2), y, size, bold, color)
end

local function drawBox(bb, x, y, w, h, color)
    bb:paintRect(x, y, w, 1, color)
    bb:paintRect(x, y + h - 1, w, 1, color)
    bb:paintRect(x, y, 1, h, color)
    bb:paintRect(x + w - 1, y, 1, h, color)
end

local function drawLine(bb, x, y, w, color)
    bb:paintRect(x, y, w, 1, color)
end

local function httpJson(url, reqfn, timeout)
    local sink = {}
    local request_table = { url = url, sink = ltn12.sink.table(sink) }
    socketutil:set_timeout(timeout or 5, (timeout or 5) * 3)
    local code = socket.skip(1, reqfn(request_table))
    socketutil:reset_timeout()
    local body = table.concat(sink)
    if code ~= 200 or body == "" then return nil, code end
    local ok, data = pcall(JSON.decode, body)
    if not ok then return nil, code end
    return data, code
end

-- Build Basic Auth headers from config. Returns a headers table (possibly
-- empty) that can be merged into any socket request.
local function authHeaders(cfg)
    local headers = {}
    if cfg.auth_user and cfg.auth_user ~= "" then
        local ok, mime = pcall(require, "mime")
        if ok and mime.b64 then
            local raw = cfg.auth_user .. ":" .. (cfg.auth_password or "")
            headers["Authorization"] = "Basic " .. mime.b64(raw)
        else
            logger.warn("DeskDash: mime module unavailable, Basic Auth skipped")
        end
    end
    return headers
end

-- Request JSON from the DeskDash host. Uses the same HTTPS-first / HTTP-
-- fallback strategy as the weather call so a stale Kindle CA store does not
-- break the todo sync. `method` / `body` turn it into a POST.
local function hostJson(cfg, path, opts)
    opts = opts or {}
    local base = cfg.service_base
    if not base or base == "" then return nil, "no service_base" end
    local headers = authHeaders(cfg)
    if opts.body then
        headers["Content-Type"] = "application/json"
        headers["Content-Length"] = tostring(#opts.body)
    end

    local function attempt(url, reqfn)
        local sink = {}
        local request_table = {
            url = url,
            sink = ltn12.sink.table(sink),
            headers = headers,
        }
        if opts.body then
            request_table.method = opts.method or "POST"
            request_table.source = ltn12.source.string(opts.body)
        end
        socketutil:set_timeout(opts.timeout or 5, (opts.timeout or 5) * 3)
        local code = socket.skip(1, reqfn(request_table))
        socketutil:reset_timeout()
        local response = table.concat(sink)
        if code ~= 200 or response == "" then return nil, tostring(code) end
        local ok, data = pcall(JSON.decode, response)
        if not ok then return nil, "bad json" end
        return data, nil
    end

    local url = base .. path
    local err
    if base:match("^https://") then
        local ok_ssl, ssl = pcall(require, "ssl.https")
        if ok_ssl then
            local data
            data, err = attempt(url, ssl.request)
            if data then return data, nil end
        else
            err = "no ssl.https module"
        end
        if cfg.allow_http_fallback == false then return nil, err end
        local http_url = base:gsub("^https://", "http://")
        local data
        data, err = attempt(http_url .. path, require("socket.http").request)
        if data then return data, nil end
        return nil, err
    end
    return attempt(url, require("socket.http").request)
end

local DeskDashWidget = InputContainer:extend{
    name = "deskdash_widget",
}

function DeskDashWidget:init()
    self.config = self.config or loadConfig()
    self.cache = self.cache or {}
    self.hitboxes = {}
    -- UIManager:show(widget, "full") already flashed once at creation time.
    self.last_full_refresh = os.time()
    local w, h = surfaceSize(nil)
    self.dimen = Geom:new{ x = 0, y = 0, w = w, h = h }
    self:registerTouchZones({
        {
            id = "deskdash_tap",
            ges = "tap",
            screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
            handler = function(ges) return self:onTap(nil, ges) end,
        },
        {
            id = "deskdash_swallow_swipe",
            ges = "swipe",
            screen_zone = { ratio_x = 0, ratio_y = 0, ratio_w = 1, ratio_h = 1 },
            handler = function() return true end,
        },
    })
end

-- Mark the board dirty with a non-flashing "ui" refresh, except once every
-- FULL_REFRESH_INTERVAL seconds, where a flashing "full" refresh clears any
-- ghosting. "ui" is deliberately used instead of "partial": KOReader auto-
-- promotes "partial" to full every FULL_REFRESH_COUNT (default 6) repaints,
-- which would flash far more often than our own five-minute cadence.
function DeskDashWidget:markDirty()
    local now = os.time()
    if now - (self.last_full_refresh or 0) >= FULL_REFRESH_INTERVAL then
        self.last_full_refresh = now
        UIManager:setDirty(self, "full")
    else
        UIManager:setDirty(self, "ui")
    end
end

function DeskDashWidget:computeLayout(bb)
    local W, H = surfaceSize(bb)
    local M = 36
    local gap = 26
    local header_h = 138
    local left_w = math.floor((W - 2 * M - gap) * 0.34)
    local right_x = M + left_w + gap
    local right_w = W - M - right_x

    local bar_h = 54
    local bar_y = H - M - bar_h
    local body_top = M + header_h
    local body_bottom = bar_y - gap
    local body_h = body_bottom - body_top

    -- The calendar takes the full height of the left column.
    local cal_h = body_h

    local todo_h = math.floor(body_h * 0.68)
    local fc_y = body_top + todo_h + gap
    local fc_h = body_bottom - fc_y

    return {
        W = W, H = H, M = M, gap = gap,
        left_x = M, left_w = left_w,
        right_x = right_x, right_w = right_w,
        header_y = M, header_h = header_h,
        cal_y = body_top, cal_h = cal_h,
        todo_y = body_top, todo_h = todo_h,
        fc_y = fc_y, fc_h = fc_h,
        bar_y = bar_y, bar_h = bar_h,
    }
end

function DeskDashWidget:paintTo(bb, x, y)
    local L = self:computeLayout(bb)
    self.hitboxes = {}
    bb:fill(Blitbuffer.COLOR_WHITE)

    local sh = shanghaiNow()
    local clock = string.format("%02d:%02d", sh.hour, sh.min)

    -- Header: big clock on the left; date + weekday to its RIGHT (not below,
    -- where the tall CJK ascender kept overlapping it); weather far right.
    -- Measure the clock's real width so the date starts just past it.
    local clock_size = 64
    drawText(bb, clock, L.M, L.header_y, clock_size, true)
    local clock_w = textSize(clock, clock_size, true)
    drawText(bb, fmtDate(sh), L.M + clock_w + 18, L.header_y + 28, 20, false)
    local weather = self.cache.weather or {}
    local cur = weather.current or {}
    local temp = cur.temperature_2m
    local code = cur.weather_code
    local wtxt = temp and (math.floor(temp + 0.5) .. "° " .. (WMO[code] or "")) or "天气暂无"
    drawTextRight(bb, "上海  " .. wtxt, L.W - L.M, L.header_y + 6, 24, true)
    local daily = weather.daily or {}
    if daily.time and daily.time[1] then
        local lo = daily.temperature_2m_min and daily.temperature_2m_min[1]
        local hi = daily.temperature_2m_max and daily.temperature_2m_max[1]
        if lo and hi then
            drawTextRight(bb, string.format("今日 %d° ~ %d°", math.floor(lo + 0.5), math.floor(hi + 0.5)),
                L.W - L.M, L.header_y + 62, 18, false)
        end
    end
    drawLine(bb, L.M, L.header_y + L.header_h - 12, L.W - 2 * L.M, Blitbuffer.COLOR_BLACK)

    -- Calendar (Sunday-first, matching the header row).
    local cx, cy, cw = L.left_x, L.cal_y, L.left_w
    drawBox(bb, cx, cy, cw, L.cal_h, Blitbuffer.COLOR_BLACK)
    drawText(bb, string.format("%d年%02d月", sh.year, sh.month), cx + 14, cy + 10, 21, true)
    local pad = 12
    local cell_w = math.floor((cw - 2 * pad) / 7)
    local week_y = cy + 54
    local grid_y = week_y + 26
    local cell_h = math.floor((L.cal_h - (grid_y - cy) - 10) / 6)
    for i = 1, 7 do
        drawTextCenter(bb, WEEK_CN[i], cx + pad + (i - 1) * cell_w + math.floor(cell_w / 2),
            week_y, 14, false, Blitbuffer.COLOR_DARK_GRAY)
    end
    -- day 1 of this month; wday is 1=Sunday, matching the 日一二三四五六 header.
    -- Keep os.time and os.date on the SAME clock (local, hour=12 avoids DST/date
    -- rollover). The previous "!*t" + local os.time mix shifted this a full week.
    local first_wday = os.date("*t", os.time({ year = sh.year, month = sh.month, day = 1, hour = 12, min = 0, sec = 0 })).wday
    local dim = daysInMonth(sh.year, sh.month)
    for day = 1, dim do
        local idx = first_wday + day - 1
        local row = math.floor((idx - 1) / 7)
        local col = (idx - 1) % 7
        local px = cx + pad + col * cell_w
        local py = grid_y + row * cell_h
        local num = tostring(day)
        local nw, nh = textSize(num, 17, day == sh.day)
        local nx = px + math.floor((cell_w - nw) / 2)
        local ny = py + math.floor((cell_h - nh) / 2)
        if day == sh.day then
            bb:paintRect(nx - 4, ny - 3, nw + 8, nh + 6, Blitbuffer.COLOR_BLACK)
            drawText(bb, num, nx, ny, 17, true, Blitbuffer.COLOR_WHITE)
        else
            drawText(bb, num, nx, ny, 17, false)
        end
    end

    -- Todos: six tap rows.
    local tx, ty, tw, th = L.right_x, L.todo_y, L.right_w, L.todo_h
    drawBox(bb, tx, ty, tw, th, Blitbuffer.COLOR_BLACK)
    local todos = self.cache.todos or {}
    local done_count = 0
    for _, t in ipairs(todos) do if t.done then done_count = done_count + 1 end end
    drawText(bb, "待办 · 点一下打钩", tx + 14, ty + 12, 21, true)
    drawTextRight(bb, done_count .. " / 6", tx + tw - 14, ty + 12, 21, true)
    local list_top = ty + 48
    local row_h = math.floor((th - 48) / 6)
    local box_size = 26
    for i = 1, 6 do
        local t = todos[i] or { text = "", done = false }
        local ry = list_top + (i - 1) * row_h
        local bx2 = tx + 18
        local by2 = ry + math.floor((row_h - box_size) / 2)
        if t.done then
            bb:paintRect(bx2, by2, box_size, box_size, Blitbuffer.COLOR_BLACK)
            drawText(bb, "✓", bx2 + 3, by2 - 3, 19, true, Blitbuffer.COLOR_WHITE)
        else
            drawBox(bb, bx2, by2, box_size, box_size, Blitbuffer.COLOR_BLACK)
        end
        local txt = t.text or ""
        local _, th_txt = textSize(txt, 20, false)
        local ty_txt = ry + math.floor((row_h - th_txt) / 2) - 2
        if t.done then
            drawText(bb, txt, bx2 + box_size + 14, ty_txt, 20, false, Blitbuffer.COLOR_DARK_GRAY)
        else
            drawText(bb, txt, bx2 + box_size + 14, ty_txt, 20, false)
        end
        if i < 6 then
            drawLine(bb, tx + 12, ry + row_h - 2, tw - 24, Blitbuffer.COLOR_LIGHT_GRAY)
        end
        table.insert(self.hitboxes, { x = tx + 6, y = ry, w = tw - 12, h = row_h,
            action = function() self:toggleTodo(i) end })
    end

    -- Three-day forecast.
    local fx, fy, fw, fh = L.right_x, L.fc_y, L.right_w, L.fc_h
    drawBox(bb, fx, fy, fw, fh, Blitbuffer.COLOR_BLACK)
    drawText(bb, "未来三天", fx + 14, fy + 10, 16, false, Blitbuffer.COLOR_DARK_GRAY)
    local cells = 3
    local cellw = math.floor(fw / cells)
    for i = 2, 4 do
        local dtime = daily.time and daily.time[i]
        local code_i = daily.weather_code and daily.weather_code[i]
        local lo = daily.temperature_2m_min and daily.temperature_2m_min[i]
        local hi = daily.temperature_2m_max and daily.temperature_2m_max[i]
        -- dtime is a fixed-width ISO date "2026-11-20". Slice characters
        -- 6..10 for "11-20": a Lua pattern can't be used here because "-"
        -- is a quantifier and produced the broken "11---" label. Append the
        -- weekday so the forecast shows a concrete day, not just a month.
        local md = (dtime and #dtime >= 10) and dtime:sub(6, 10) or "--"
        local label = md .. " " .. weekdayOfISO(dtime)
        local cx2 = fx + (i - 2) * cellw + math.floor(cellw / 2)
        drawTextCenter(bb, label, cx2, fy + 38, 19, true)
        drawTextCenter(bb, WMO[code_i] or "--", cx2, fy + 70, 17, false)
        local temps = (hi and lo) and string.format("%d° / %d°", math.floor(hi + 0.5), math.floor(lo + 0.5)) or "--° / --°"
        drawTextCenter(bb, temps, cx2, fy + 100, 19, false)
    end
    if self.cache.weather_error then
        drawText(bb, "天气取数失败：" .. tostring(self.cache.weather_error), fx + 14, fy + fh - 26, 13,
            false, Blitbuffer.COLOR_DARK_GRAY)
    end

    -- Bottom action bar.
    local by3, bh3 = L.bar_y, L.bar_h
    local b1w = 210
    local b1x = L.W - L.M - b1w
    drawBox(bb, b1x, by3, b1w, bh3, Blitbuffer.COLOR_BLACK)
    drawTextCenter(bb, "进入微信读书", b1x + math.floor(b1w / 2), by3 + 15, 20, true)
    table.insert(self.hitboxes, { x = b1x, y = by3, w = b1w, h = bh3,
        action = function() self.onExit() end })
    local b2w = 150
    local b2x = b1x - 20 - b2w
    drawBox(bb, b2x, by3, b2w, bh3, Blitbuffer.COLOR_BLACK)
    drawTextCenter(bb, "刷新数据", b2x + math.floor(b2w / 2), by3 + 15, 20, false)
    table.insert(self.hitboxes, { x = b2x, y = by3, w = b2w, h = bh3,
        action = function() self.onRefresh() end })
    -- Data timestamp + host connection status on the left of the bottom bar.
    local status_x = L.M
    local src = self.cache.weather_fetched_at or self.cache.state_fetched_at
    if src then
        local stamp = tostring(src):match("T(%d%d:%d%d)")
        if stamp then
            local ttext = "数据 " .. stamp
            drawText(bb, ttext, status_x, by3 + 18, 14, false, Blitbuffer.COLOR_DARK_GRAY)
            status_x = status_x + textSize(ttext, 14, false) + 18
        end
    end
    local connected = self.cache.host_connected == true
    local conn_text = connected and "● 已连接" or "○ 断连"
    drawText(bb, conn_text, status_x, by3 + 18, 14, false,
        connected and Blitbuffer.COLOR_BLACK or Blitbuffer.COLOR_DARK_GRAY)

    -- Battery level: device-local, no network or Mac required.
    local battery_text = "电量 --"
    local ok_cap, cap = pcall(function()
        if not Device:hasBattery() then return nil end
        return Device:getPowerDevice():getCapacity()
    end)
    if ok_cap and cap then
        local charging = false
        local ok_chg, chg = pcall(function()
            local pd = Device:getPowerDevice()
            return pd.isCharging and pd:isCharging() or false
        end)
        if ok_chg then charging = chg end
        battery_text = (charging and "充电中 " or "电量 ") .. tostring(cap) .. "%"
    end
    drawTextCenter(bb, battery_text, L.W / 2, by3 + 15, 20, false)
end

function DeskDashWidget:onTap(arg, ges)
    if not ges or not ges.pos then return true end
    local x, y = ges.pos.x, ges.pos.y
    for _, h in ipairs(self.hitboxes) do
        if x >= h.x and x <= h.x + h.w and y >= h.y and y <= h.y + h.h then
            h.action()
            return true
        end
    end
    return true
end

function DeskDashWidget:toggleTodo(idx)
    local todos = self.cache.todos or {}
    local t = todos[idx]
    if not t then return end
    t.done = not t.done
    writeJsonFile(CACHE_FILE, self.cache)
    self:markDirty()
    self:postTodo(idx, t.done)
end

function DeskDashWidget:postTodo(idx, done)
    local body = JSON.encode({ id = idx, done = done })
    local ok, data, err = pcall(hostJson, self.config, "/api/todos",
        { body = body, method = "POST", timeout = 3 })
    if not ok then
        logger.warn("DeskDash: todo POST error", data)
    elseif not data then
        logger.warn("DeskDash: todo POST failed", err)
    end
end

function DeskDashWidget:fetchWeather()
    local cfg = self.config
    local base = cfg.weather_url or "https://api.open-meteo.com/v1/forecast"
    local query = string.format("?latitude=%s&longitude=%s&current=temperature_2m,weather_code,apparent_temperature&daily=weather_code,temperature_2m_max,temperature_2m_min&forecast_days=4&timezone=Asia%%2FShanghai",
        cfg.weather_lat, cfg.weather_lon)

    -- Try HTTPS first. Old Kindle firmware often has a stale CA store, so
    -- fall back to Open-Meteo's HTTP endpoint (no redirect, verified) when
    -- the TLS request fails. Weather data is not sensitive.
    local function attempt(url, reqfn)
        local ok, data, code = pcall(httpJson, url, reqfn, 8)
        if ok and data and data.current then return data end
        return nil, tostring(code or (ok and "no data" or data))
    end

    local data, err = attempt(base .. query, require("ssl.https").request)
    if not data then
        local http_base = base:gsub("^https://", "http://")
        if http_base ~= base then
            local d2, err2 = attempt(http_base .. query, require("socket.http").request)
            if d2 then data = d2 else err = err .. " / http:" .. tostring(err2) end
        end
    end

    if data then
        self.cache.weather = data
        self.cache.weather_fetched_at = os.date("!%FT%T", os.time() + 8 * 3600)
        self.cache.weather_error = nil
        logger.info("DeskDash: weather fetched")
    else
        self.cache.weather_error = err
        logger.warn("DeskDash: weather fetch failed", err)
    end
    writeJsonFile(CACHE_FILE, self.cache)
    self:markDirty()
end

function DeskDashWidget:fetchState()
    local ok, data = pcall(hostJson, self.config, "/api/state", { timeout = 3 })
    if ok and data and type(data.todos) == "table" then
        self.cache.todos = data.todos
        self.cache.state_fetched_at = os.date("!%FT%T", os.time() + 8 * 3600)
        self.cache.host_connected = true
        writeJsonFile(CACHE_FILE, self.cache)
        -- Host is back: resume the wake lock so the board keeps refreshing.
        setDashboardKeepAlive(true)
        self:markDirty()
    else
        -- Host unreachable: release the wake lock so Kindle may suspend and
        -- show its screensaver instead of draining battery on a stale board.
        -- The 30s tick keeps retrying, so a returning host restores it.
        self.cache.host_connected = false
        setDashboardKeepAlive(false)
        writeJsonFile(CACHE_FILE, self.cache)
        self:markDirty()
    end
end

local DeskDash = WidgetContainer:extend{
    name = "deskdash",
    is_doc_only = false,
}

-- KOReader creates one plugin instance for FileManager (bookshelf) and a
-- SECOND instance for ReaderUI (every opened book). These are module-level
-- so both instances share them: a dashboard dismissed in one must stay
-- dismissed in the other. Reset only on a fresh KOReader process (module
-- reload) or via the explicit main-menu entry.
local user_closed = false

function DeskDash:init()
    self.config = loadConfig()
    if self.ui and self.ui.menu then
        self.ui.menu:registerToMainMenu(self)
    end
    if self.config.boot_dashboard then
        -- MiuRead's desktop mode schedules its bookshelf at ~0.65s. Pop the
        -- dashboard earlier so it becomes the first visible screen, then a
        -- watchdog (in showDashboard) re-asserts top position in case the
        -- bookshelf is shown again afterwards.
        -- A newly-created ReaderUI instance also runs init() when a book is
        -- opened; skip its boot pop if the user already dismissed the board.
        UIManager:scheduleIn(0.3, function()
            if not user_closed then self:showDashboard() end
        end)
    end
end

-- Re-register the dashboard every time the reader/filemanager surface becomes
-- ready (e.g. returning from MiuRead), so "boot dashboard" stays true to its
-- name even if the bookshelf grabbed the foreground after we first showed.
function DeskDash:onReaderReady()
    -- The user may have deliberately dismissed the dashboard (点"进入微信读书").
    -- Never resurrect it when a bookshelf/reader surface becomes ready again.
    -- Shared across FileManager & ReaderUI instances; a fresh KOReader boot
    -- resets it, and the main-menu entry can always reopen it explicitly.
    if user_closed then return end
    if self.config and self.config.boot_dashboard and not self.widget then
        UIManager:scheduleIn(0.2, function()
            if not user_closed and not self.widget then self:showDashboard() end
        end)
    end
end

function DeskDash:addToMainMenu(menu_items)
    menu_items.deskdash = {
        text = _("桌面看板"),
        sorting_hint = "more_tools",
        -- Explicit menu open must work even after the user exited to reading.
        callback = function() user_closed = false; self:showDashboard() end,
    }
end

function DeskDash:showDashboard()
    if self.widget then return end
    -- Shared across instances: after a deliberate exit, no automatic path
    -- may reopen the board (the menu entry clears this flag first).
    if user_closed then return end
    self.old_rotation = Screen:getRotationMode()
    UIManager:broadcastEvent(Event:new("SetRotationMode", 1))
    local cache = readJsonFile(CACHE_FILE) or {}
    local widget = DeskDashWidget:new{
        config = self.config,
        cache = cache,
        onExit = function() self:closeDashboard() end,
        onRefresh = function()
            widget:fetchWeather()
            widget:fetchState()
            widget:markDirty()
        end,
    }
    -- Only stay awake if the host was reachable last time. fetchState (0.4s
    -- later) confirms and flips this either way, so a disconnected host never
    -- keeps the device lit. First run (no cached flag yet) stays awake.
    setDashboardKeepAlive(cache.host_connected ~= false)
    self.widget = widget
    UIManager:show(widget, "full")

    -- Foreground watchdog: MiuRead may (re-)show its bookshelf a moment after
    -- boot. For the first ~10s, keep re-raising our widget to the top so the
    -- dashboard really is the first screen. Stops afterwards so it never
    -- interferes with normal tap/reading interaction.
    local guard_left = 10
    local function keep_on_top()
        if self.widget ~= widget or guard_left <= 0 then return end
        guard_left = guard_left - 1
        local top = nil
        if UIManager.getNthTopWidget then
            top = UIManager:getNthTopWidget(1)
        end
        if top ~= widget then
            UIManager:show(widget, "full")
        end
        self.guard_timer = UIManager:scheduleIn(1, keep_on_top)
    end
    self.guard_timer = UIManager:scheduleIn(0.6, keep_on_top)

    local last_weather = cache.weather_fetched_at or ""
    local weather_due = true
    if last_weather ~= "" then
        local y, mo, d, hh, mm, ss = last_weather:match("(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
        if y then
            local t = os.time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(hh), min = tonumber(mm), sec = tonumber(ss) })
            weather_due = (os.time() - t + 8 * 3600) > self.config.weather_interval
        end
    end
    if weather_due then
        UIManager:scheduleIn(0.2, function() if self.widget == widget then widget:fetchWeather() end end)
    end

    UIManager:scheduleIn(0.4, function() if self.widget == widget then widget:fetchState() end end)

    local function tick()
        if self.widget ~= widget then return end
        widget:markDirty()
        local t = os.time() + 8 * 3600
        local last = widget.cache.state_fetched_at or ""
        local y, mo, d, hh, mm, ss = last:match("(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
        local due = true
        if y then
            local st = os.time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(hh), min = tonumber(mm), sec = tonumber(ss) })
            due = (t - st) > self.config.state_interval
        end
        if due then widget:fetchState() end
        self.tick_timer = UIManager:scheduleIn(30, tick)
    end
    self.tick_timer = UIManager:scheduleIn(30, tick)

    -- Minute-boundary clock refresh. The 30s data tick can leave the displayed
    -- minute up to 30s stale; repaint just after each whole minute so the
    -- clock flips within ~1s of the real boundary. Uses markDirty -> the
    -- non-flashing "ui" refresh. os.time() % 60 is epoch seconds (timezone
    -- independent), so 60 - it + a small margin lands just past the minute.
    local function minuteTick()
        if self.widget ~= widget then return end
        widget:markDirty()
        self.minute_timer = UIManager:scheduleIn(60 - (os.time() % 60) + 0.3, minuteTick)
    end
    self.minute_timer = UIManager:scheduleIn(60 - (os.time() % 60) + 0.3, minuteTick)
end

function DeskDash:closeDashboard()
    -- Remember the deliberate exit so neither instance's onReaderReady nor
    -- a newly opened book's init() will pop the dashboard back up.
    user_closed = true
    if self.tick_timer then
        UIManager:unschedule(self.tick_timer)
        self.tick_timer = nil
    end
    if self.minute_timer then
        UIManager:unschedule(self.minute_timer)
        self.minute_timer = nil
    end
    if self.guard_timer then
        UIManager:unschedule(self.guard_timer)
        self.guard_timer = nil
    end
    if self.widget then
        UIManager:close(self.widget, "full")
        self.widget = nil
    end
    if self.old_rotation then
        UIManager:broadcastEvent(Event:new("SetRotationMode", self.old_rotation))
        self.old_rotation = nil
    end
    setDashboardKeepAlive(false)
    UIManager:setDirty("all", "full")
end

return DeskDash
