--[[
    Pulse Check (called Mobs to Level before 2.9.0)
    Version 2.9.0
    WoW Forever - Interface 16001

    What's new in 2.9.0
    - The addon, its folder and its saved data are now named PulseCheck.
      Settings and statistics saved by MobsToLevel are copied over the first
      time each character logs in. /mtl and /pulse still work, and party
      messages are unchanged, so 2.3.0 and later still see each other.

    What's new in 2.3.0
    - Party members are identified by character GUID instead of name (protocol
      2). WoW Forever's first/last names and realms made names unreliable.
      Every party client must run 2.3.0 or later to see each other.
    - /mtl party log opens a window with a copyable diagnostics report
      (names, ids, known addon users, counters and the last 60 events).

    What's new in 2.2.2
    - Party messaging hardened: handles throttling with growing back-off
      instead of dropping messages, pauses while the game locks addon chat,
      ignores hidden ("secret") chat values, and rate-limits each sender.
    - /mtl party log keeps the last 60 party events even with debug off;
      /mtl party hello re-introduces you; /mtl party notices hides the
      "X is using Pulse Check" lines.
    - Saved data now carries a schema version for safe future upgrades.

    What's new in 2.2.0
    - Party statistics sharing (Phase 3): level, XP, kills, gold earned and
      session time are shared with other Pulse Check users in your party,
      subject to per-category permissions (/mtl party share).
    - Shared counters are cumulative, so every client computes party rates
      over the same 15-minute window; new members only count from joining.
    - Core exposes a read-only GetPartySnapshot() for the party modules.

    What's new in 2.1.2
    - Party detection recovers after /reload: a hello is always sent when the
      party module starts, plus a slow discovery beacon (with backoff) while
      someone in the party hasn't been identified.

    What's new in 2.1.0
    - Party communication foundation (Phase 1/2 of Leveling Party): detects
      other Pulse Check users in your party, exchanges a version/sharing
      handshake, and keeps a heartbeat. No statistics are sent yet.
    - Throttled, coalescing message queue; nothing is sent outside a party.
    - /mtl party shows detected members and message counts.
    - /pulse works as an alias for /mtl.

    What's new in 2.0.0
    - XP/hour no longer overstates the rate (first entry's XP is excluded
      from the rate, since it was earned before the measured interval).
    - Rested-XP aware mobs-to-level estimate (base XP + remaining rested pool).
    - Optional "last N kills" averaging as an alternative to the time window.
    - Quest / bonus XP can be included, excluded, or spread over the window.
    - Non-kill XP (exploration, etc.) is detected from XP bar changes.
    - Pause now freezes the clock; optional "ignore idle gaps" mode.
    - Leveling up keeps your XP/hour history and shows the last known
      averages (marked "(last)") until new data arrives.
    - Per-character, per-level time-per-mob statistics.
    - Gold tracking split into loot, vendor sales, quests, purchases,
      repairs and other; vendor value of looted items per hour.
    - New rows: ETA clock time, level progress, rested XP, session XP,
      loot value per hour. Hover the window for a detailed tooltip.
    - Rows compact when disabled; optional auto-height window.
    - Window is anchored by its top-left corner (resizes/minimizes cleanly).
    - Max-level handling, Escape closes options, locale-aware XP parsing.
    - Rolling history uses O(1) running sums (no per-second table scans).

    Slash commands:
    /mtl                 show / hide
    /mtl options
    /mtl 10              set a 10-minute rolling window
    /mtl reset           reset kill / XP / combat statistics
    /mtl resetgold       reset the gold session
    /mtl pause | resume
    /mtl lock
]]

local TITLE = "Pulse Check"

-- State shared between the main window and the Party tab.
local PartyView = { tab = "me", showing = false, offset = 0, height = 0 }

PulseCheckDB = PulseCheckDB or {}
local DB = PulseCheckDB

local floor, max, min = math.floor, math.max, math.min


--------------------------------------------------
-- CONSTANTS
--------------------------------------------------

local MIN_RATE_SECONDS = 30          -- minimum measured span before an XP/hr rate is shown
local MIN_GOLD_SECONDS = 60          -- minimum span before gold/hr is shown
local MAX_RETENTION = 1440 * 60      -- history is never kept longer than 24 hours
local IDLE_GAP = 120                 -- gaps longer than this are shortened in "ignore idle" mode
local RECONCILE_DELAY = 1.0          -- seconds to wait before attributing unexplained XP
local STALE = " (last)"

local MIN_WIDTH, MAX_WIDTH = 180, 600
local MIN_HEIGHT, MAX_HEIGHT = 100, 450
local ROW_TOP, ROW_HEIGHT = 26, 16
local MINIMIZED_HEIGHT_WITH_ROW = 48
local MINIMIZED_HEIGHT_EMPTY = 28
local MIN_AUTO_HEIGHT = 48


--------------------------------------------------
-- SMALL HELPERS
--------------------------------------------------

local function Clamp(value, low, high)
    if value < low then return low end
    if value > high then return high end
    return value
end

local function OneOf(value, ...)
    for i = 1, select("#", ...) do
        if value == select(i, ...) then
            return true
        end
    end
    return false
end

local function Print(message)
    print("|cff66ccffPulse Check:|r " .. message)
end


--------------------------------------------------
-- DEFAULT SETTINGS
--------------------------------------------------

local defaults = {
    windowMinutes = 10,
    locked = false,
    visible = true,
    minimized = false,
    minimizedRow = "mobs",

    width = 240,
    height = 165,
    windowOpacity = 0.94,

    averageMode = "window",      -- "window" or "lastN"
    lastN = 10,
    questXPMode = "include",     -- "include", "exclude" or "spread"
    ignoreIdle = false,
    autoHeight = false,
    trackOtherXP = true,
    expandDirection = "up",      -- "up" or "down"

    charStats = {},

    party = {
        enabled = true,          -- master switch for all party communication
        debug = false,           -- print every party message sent / received
        notices = true,          -- show "X is using Pulse Check" lines
        share = {                -- what this player allows to be transmitted (Phase 3)
            xp = true,
            kills = true,
            gold = false,
            session = true,
        },
    },

    position = {
        point = "CENTER",
        relativePoint = "CENTER",
        x = 0,
        y = 150,
    },

    display = {
        mobs = true,
        time = true,
        kills = true,
        averageXP = true,
        averageTime = true,
        remainingXP = true,
        xpPerHour = true,
        goldPerHour = true,
        goldSession = true,

        -- New in 2.0.0 (off by default so existing layouts are unchanged)
        eta = false,
        progress = false,
        rested = false,
        sessionXP = false,
        lootValue = false,
    },
}

local function CopyDefault(value)
    if type(value) ~= "table" then
        return value
    end

    local copy = {}
    for k, v in pairs(value) do
        copy[k] = CopyDefault(v)
    end
    return copy
end

local function MergeDefaults(target, source)
    for key, value in pairs(source) do
        if target[key] == nil then
            target[key] = CopyDefault(value)
        elseif type(value) == "table" and type(target[key]) == "table" then
            MergeDefaults(target[key], value)
        end
    end
end

local function InitializeDatabase()

    MergeDefaults(DB, defaults)

    DB.width = Clamp(tonumber(DB.width) or 240, MIN_WIDTH, MAX_WIDTH)
    DB.height = Clamp(tonumber(DB.height) or 165, MIN_HEIGHT, MAX_HEIGHT)
    DB.windowMinutes = Clamp(floor(tonumber(DB.windowMinutes) or 10), 1, 1440)
    DB.windowOpacity = Clamp(tonumber(DB.windowOpacity) or 0.94, 0.20, 1.00)
    DB.lastN = Clamp(floor(tonumber(DB.lastN) or 10), 3, 100)

    if not OneOf(DB.averageMode, "window", "lastN") then
        DB.averageMode = "window"
    end

    if not OneOf(DB.expandDirection, "up", "down") then
        DB.expandDirection = "up"
    end

    if not OneOf(DB.questXPMode, "include", "exclude", "spread") then
        DB.questXPMode = "include"
    end

    DB.minimized = DB.minimized and true or false
    DB.ignoreIdle = DB.ignoreIdle and true or false
    DB.autoHeight = DB.autoHeight and true or false
    DB.trackOtherXP = DB.trackOtherXP and true or false

    DB.party.enabled = DB.party.enabled and true or false
    DB.party.debug = DB.party.debug and true or false
    DB.party.notices = DB.party.notices and true or false

    for _, category in ipairs({ "xp", "kills", "gold", "session" }) do
        DB.party.share[category] = DB.party.share[category] and true or false
    end
    DB.minimizedRow = tostring(DB.minimizedRow or "mobs")

    -- Saved-data versioning. When the layout changes, raise CURRENT_SCHEMA and
    -- add a conversion step here, so updates never wipe a player's data.
    local CURRENT_SCHEMA = 2

    DB.schema = max(tonumber(DB.schema) or 1, CURRENT_SCHEMA)

end

InitializeDatabase()

-- Before 2.9.0 this addon was called MobsToLevel, and the game keeps saved data
-- in files named after the addon. The small MobsToLevel folder that comes with
-- this addon only makes the game load that old data, so it can be copied here.
-- The old data is never changed.
local function ImportOldData()

    if type(MobsToLevelDB) == "table" and not PulseCheckDB.importedMobsToLevel then
        PulseCheckDB = CopyDefault(MobsToLevelDB)
        PulseCheckDB.importedMobsToLevel = true
    end

    if type(PulseCheckCharDB) ~= "table" and type(MobsToLevelCharDB) == "table" then
        PulseCheckCharDB = CopyDefault(MobsToLevelCharDB)
        Print("Your Mobs to Level settings and statistics were carried over.")
    end

end

-- If the full old addon is still installed, both would run at once. Hide its
-- window and switch it off for this character only, so that other characters
-- can still have their data copied.
local oldAddonHandled = false

local function SwitchOffOldAddon()

    if oldAddonHandled or not MobsToLevelFrame then
        return
    end

    oldAddonHandled = true

    MobsToLevelFrame:HookScript("OnShow", function(self) self:Hide() end)
    MobsToLevelFrame:Hide()

    local disable = C_AddOns and C_AddOns.DisableAddOn
    local guid = UnitGUID("player")

    if disable and guid then
        pcall(disable, "MobsToLevel", guid)
    end

    Print("This replaces Mobs to Level, which is now switched off for this character. Type /reload to finish.")

end

-- Settings are stored per character in PulseCheckCharDB. The old account-wide
-- PulseCheckDB is only read, to give each character its starting settings.
local function LoadCharacterDatabase()

    ImportOldData()
    SwitchOffOldAddon()

    if type(PulseCheckCharDB) ~= "table" then

        local account = type(PulseCheckDB) == "table" and PulseCheckDB or {}
        local copy = CopyDefault(account)

        -- Take only this character's combat stats.
        local key = (UnitName("player") or "Unknown") .. "-" .. (GetRealmName() or "Realm")
        local own = type(copy.charStats) == "table" and copy.charStats[key]
        copy.charStats = { [key] = own or nil }

        -- Very old account-wide totals go to the first character only.
        account.combatTotalKills = nil
        account.combatTotalSeconds = nil

        PulseCheckCharDB = copy

    end

    DB = PulseCheckCharDB
    InitializeDatabase()

end


--------------------------------------------------
-- DISPLAY ROW DEFINITIONS
--------------------------------------------------

local displayRows = {
    { key = "mobs",        label = "Mobs to Level",       option = "Mobs remaining" },
    { key = "time",        label = "Time to Level",       option = "Time to level" },
    { key = "eta",         label = "Level ETA",           option = "Level ETA (clock time)" },
    { key = "progress",    label = "Level Progress",      option = "Level progress %" },
    { key = "kills",       label = "Kills in Window",     option = "Kills in window" },
    { key = "averageXP",   label = "Average XP / Kill",   option = "Average XP / kill" },
    { key = "averageTime", label = "Average Time / Mob",  option = "Average time / mob" },
    { key = "remainingXP", label = "XP Remaining",        option = "XP remaining" },
    { key = "rested",      label = "Rested XP",           option = "Rested XP" },
    { key = "xpPerHour",   label = "XP per Hour",         option = "XP per hour" },
    { key = "sessionXP",   label = "XP this Session",     option = "XP this session" },
    { key = "goldPerHour", label = "Gold per Hour",       option = "Gold per hour" },
    { key = "goldSession", label = "Gold this Session",   option = "Gold this session" },
    { key = "lootValue",   label = "Loot Value / Hour",   option = "Loot value per hour" },
}

local validMinimizedRows = { none = true }
for _, data in ipairs(displayRows) do
    validMinimizedRows[data.key] = true
end

if not validMinimizedRows[DB.minimizedRow] then
    DB.minimizedRow = "mobs"
end


--------------------------------------------------
-- ROLLING SERIES (O(1) running sums)
--------------------------------------------------
-- A series stores chronological entries in parallel arrays.
--   head .. tail   : entries retained (up to 24 hours)
--   whead .. tail  : entries inside the current tracking window
--   wx / wb        : running sums over the window (total XP / base XP)
-- Entries are only ever removed from the front, so advancing a window is
-- amortized O(1) and nothing is rescanned each second.

local function NewSeries()
    return {
        t = {}, x = {}, b = {},
        head = 1, tail = 0, whead = 1,
        wx = 0, wb = 0,
    }
end

local function SeriesClear(s)
    wipe(s.t)
    wipe(s.x)
    wipe(s.b)
    s.head, s.tail, s.whead = 1, 0, 1
    s.wx, s.wb = 0, 0
end

local function SeriesPush(s, time, xp, base)
    local i = s.tail + 1
    base = base or xp

    s.tail = i
    s.t[i], s.x[i], s.b[i] = time, xp, base
    s.wx = s.wx + xp
    s.wb = s.wb + base
end

local function SeriesCompact(s)
    local shift = s.head - 1
    if shift <= 0 then
        return
    end

    local t, x, b = s.t, s.x, s.b
    local last = s.tail

    for i = s.head, last do
        local j = i - shift
        t[j], x[j], b[j] = t[i], x[i], b[i]
    end

    for i = last - shift + 1, last do
        t[i], x[i], b[i] = nil, nil, nil
    end

    s.head = 1
    s.whead = s.whead - shift
    s.tail = last - shift
end

local function SeriesAdvance(s, now, windowSeconds)
    local t = s.t

    -- Move the window start forward past expired entries.
    local cutoff = now - windowSeconds
    while s.whead <= s.tail and t[s.whead] < cutoff do
        s.wx = s.wx - s.x[s.whead]
        s.wb = s.wb - s.b[s.whead]
        s.whead = s.whead + 1
    end

    if s.whead > s.tail then
        s.wx, s.wb = 0, 0
    end

    -- Drop entries that are both outside the window and past retention.
    local retentionCutoff = now - MAX_RETENTION
    while s.head < s.whead and t[s.head] < retentionCutoff do
        t[s.head], s.x[s.head], s.b[s.head] = nil, nil, nil
        s.head = s.head + 1
    end

    if s.head > 512 and s.head > (s.tail - s.head + 1) then
        SeriesCompact(s)
    end
end

-- Used when the tracking window length changes.
local function SeriesRecompute(s, now, windowSeconds)
    s.whead = s.head
    s.wx, s.wb = 0, 0

    for i = s.head, s.tail do
        s.wx = s.wx + s.x[i]
        s.wb = s.wb + s.b[i]
    end

    SeriesAdvance(s, now, windowSeconds)
end

local function SeriesCount(s)
    return s.tail - s.whead + 1
end

local function SeriesFirst(s)
    if s.whead <= s.tail then
        return s.t[s.whead], s.x[s.whead]
    end
end


--------------------------------------------------
-- TRACKING STATE
--------------------------------------------------

local killSeries = NewSeries()      -- monster kills (total XP, base XP)
local questSeries = NewSeries()     -- quest XP
local otherSeries = NewSeries()     -- exploration and other non-kill XP

local lastValidXPPerHour
local lastValidAvgXP
local lastValidBaseXP

local sessionXP = 0
local trackStart = 0

-- Session counters used by the party modules. The id changes whenever the
-- session is reset, so other clients know to restart their baselines.
local session = {
    kills = 0,
    startPC = 0,
    id = math.random(1, 999999999),
}

-- Pause / idle clock state
local paused = false
local pausedAt
local pausedTotal = 0
local idleTotal = 0
local lastActivityPC

-- XP reconciliation (non-kill XP detection)
local snapXP, snapMax
local pendingDelta = 0
local accountedXP = 0
local reconcilePending = false

-- Combat statistics (per character, per level)
local stats
local combatStartedAt
local combatSessionKills = 0

local updateElapsed = 0
local initialized = false

-- UI dirty flags (set here, consumed by the UI code below)
local layoutDirty = true
local labelsDirty = true


--------------------------------------------------
-- CLOCKS
--------------------------------------------------
-- PauseClock: real time with paused periods removed.
-- Clock:      PauseClock with long idle gaps shortened (if enabled).

local function PauseClock()
    return (pausedAt or GetTime()) - pausedTotal
end

local function Clock()
    local clock = PauseClock()

    if DB.ignoreIdle then
        clock = clock - idleTotal

        if lastActivityPC then
            local openGap = PauseClock() - lastActivityPC
            if openGap > IDLE_GAP then
                clock = clock - (openGap - IDLE_GAP)
            end
        end
    end

    return clock
end

local function NoteActivity()
    local pc = PauseClock()

    if lastActivityPC then
        local gap = pc - lastActivityPC
        if gap > IDLE_GAP then
            idleTotal = idleTotal + (gap - IDLE_GAP)
        end
    end

    lastActivityPC = pc
end


--------------------------------------------------
-- FORMATTING
--------------------------------------------------

local function FormatNumber(number)

    number = floor(number or 0)

    local formatted = tostring(number)

    while true do
        local result, count = formatted:gsub("^(-?%d+)(%d%d%d)", "%1,%2")
        formatted = result
        if count == 0 then
            break
        end
    end

    return formatted

end

-- Exact amount using gold, silver and copper; zero shows as 0c.
local function FormatGold(copper)
    copper = tonumber(copper) or 0

    local amount = floor(math.abs(copper) + 0.5)
    local sign = copper < 0 and "-" or ""

    local g = floor(amount / 10000)
    local s = floor((amount % 10000) / 100)
    local c = amount % 100

    local parts = {}

    if g > 0 then parts[#parts + 1] = g .. "g" end
    if s > 0 then parts[#parts + 1] = s .. "s" end
    if c > 0 or #parts == 0 then parts[#parts + 1] = c .. "c" end

    return sign .. table.concat(parts, " ")
end

local function FormatDuration(seconds)

    if not seconds or seconds < 0 then
        return "--"
    end

    seconds = floor(seconds)

    local days = floor(seconds / 86400)
    local hours = floor((seconds % 86400) / 3600)
    local minutes = floor((seconds % 3600) / 60)

    if days > 0 then
        return string.format("%dd %dh", days, hours)
    end

    if hours > 0 then
        return string.format("%dh %02dm", hours, minutes)
    end

    if minutes > 0 then
        return string.format("%dm %02ds", minutes, seconds % 60)
    end

    return string.format("%ds", seconds)

end

local function FormatETA(seconds)
    local target = time() + seconds
    local text

    if seconds >= 86400 then
        text = date("%a %I:%M %p", target)
    else
        text = date("%I:%M %p", target)
    end

    text = text:gsub("^0(%d)", "%1")
    text = text:gsub(" 0(%d)", " %1")

    return text
end


--------------------------------------------------
-- XP HELPERS
--------------------------------------------------

local function GetXPRemaining()
    local maximum = UnitXPMax("player") or 0
    local current = UnitXP("player") or 0
    return max(0, maximum - current)
end

-- Returns true plus a short reason when XP progress is not applicable.
local function IsAtMaxLevel()
    local maximum = UnitXPMax("player") or 0

    if maximum <= 0 then
        return true, "Max level"
    end

    if IsXPUserDisabled and IsXPUserDisabled() then
        return true, "XP disabled"
    end

    local maxLevel = (GetMaxPlayerLevel and GetMaxPlayerLevel()) or MAX_PLAYER_LEVEL
    if maxLevel and (UnitLevel("player") or 0) >= maxLevel then
        return true, "Max level"
    end

    return false
end

-- Estimate kills needed, taking the rested pool into account.
-- While rested XP lasts each kill is worth roughly 2x base XP.
local function EstimateMobs(remaining, base, pool)
    if remaining <= 0 then
        return 0
    end

    if base <= 0 then
        return nil
    end

    if pool and pool > 0 then
        if remaining <= 2 * pool then
            return math.ceil(remaining / (2 * base))
        end

        return math.ceil((remaining - pool) / base)
    end

    return math.ceil(remaining / base)
end

-- XP per hour over the tracking window.
-- The first entry's XP is excluded: it was earned at the start of the
-- measured interval, so counting it would overstate the rate.
local function ComputeXPPerHour(now, windowSeconds)

    local mode = DB.questXPMode
    local rate = 0

    local killT, killX = SeriesFirst(killSeries)

    if mode == "include" then

        local firstT, firstX = killT, killX
        local total = killSeries.wx + questSeries.wx + otherSeries.wx

        local questT, questX = SeriesFirst(questSeries)
        if questT and (not firstT or questT < firstT) then
            firstT, firstX = questT, questX
        end

        local otherT, otherX = SeriesFirst(otherSeries)
        if otherT and (not firstT or otherT < firstT) then
            firstT, firstX = otherT, otherX
        end

        if firstT then
            local elapsed = now - firstT
            local xp = total - firstX

            if elapsed >= MIN_RATE_SECONDS and xp > 0 then
                rate = xp / elapsed * 3600
            end
        end

    else

        if killT then
            local elapsed = now - killT
            local xp = killSeries.wx - killX

            if elapsed >= MIN_RATE_SECONDS and xp > 0 then
                rate = xp / elapsed * 3600
            end
        end

        if mode == "spread" then
            local lump = questSeries.wx + otherSeries.wx

            if lump > 0 then
                local span = min(windowSeconds, max(now - trackStart, 0))

                if span >= MIN_RATE_SECONDS then
                    rate = rate + lump / span * 3600
                end
            end
        end

    end

    return rate

end

local function AdvanceAllSeries(now, windowSeconds)
    SeriesAdvance(killSeries, now, windowSeconds)
    SeriesAdvance(questSeries, now, windowSeconds)
    SeriesAdvance(otherSeries, now, windowSeconds)
end

local function ClearHistories()
    SeriesClear(killSeries)
    SeriesClear(questSeries)
    SeriesClear(otherSeries)

    lastValidXPPerHour, lastValidAvgXP, lastValidBaseXP = nil, nil, nil

    idleTotal = 0
    lastActivityPC = nil
    pendingDelta, accountedXP = 0, 0
    trackStart = Clock()
end

local function SetWindowMinutes(value)
    DB.windowMinutes = Clamp(floor(value), 1, 1440)

    local now = Clock()
    local windowSeconds = DB.windowMinutes * 60

    SeriesRecompute(killSeries, now, windowSeconds)
    SeriesRecompute(questSeries, now, windowSeconds)
    SeriesRecompute(otherSeries, now, windowSeconds)
end


--------------------------------------------------
-- RECORDING XP
--------------------------------------------------

local function AddMonsterXP(total, bonus)

    if paused or not total or total <= 0 then
        return false
    end

    bonus = bonus or 0

    -- "base" is the XP the kill would have given without a bonus.
    local base = max(1, total - bonus)

    NoteActivity()
    SeriesPush(killSeries, Clock(), total, base)

    sessionXP = sessionXP + total
    accountedXP = accountedXP + total
    session.kills = session.kills + 1

    if combatStartedAt then
        combatSessionKills = combatSessionKills + 1
    end

    return true

end

local function AddQuestXP(amount)

    amount = tonumber(amount)

    if paused or not amount or amount <= 0 then
        return false
    end

    NoteActivity()
    SeriesPush(questSeries, Clock(), amount)

    sessionXP = sessionXP + amount
    accountedXP = accountedXP + amount

    return true

end

-- Attribute XP that no kill message or quest explained (exploration etc.).
local function ReconcileXP()

    reconcilePending = false

    local delta, accounted = pendingDelta, accountedXP
    pendingDelta, accountedXP = 0, 0

    if paused or not DB.trackOtherXP then
        return
    end

    local other = delta - accounted

    if other >= 5 and other >= delta * 0.03 then
        NoteActivity()
        SeriesPush(otherSeries, Clock(), other)
        sessionXP = sessionXP + other
    end

end

local function OnPlayerXPUpdate()

    local current = UnitXP("player") or 0
    local maximum = UnitXPMax("player") or 0

    if snapXP ~= nil and not paused and C_Timer then

        local delta

        if maximum == snapMax then
            delta = current - snapXP
        else
            -- Level-up rollover.
            delta = (snapMax - snapXP) + current
        end

        if delta > 0 then
            pendingDelta = pendingDelta + delta

            if not reconcilePending then
                reconcilePending = true
                C_Timer.After(RECONCILE_DELAY, ReconcileXP)
            end
        end

    end

    snapXP, snapMax = current, maximum

end


--------------------------------------------------
-- XP MESSAGE DETECTION (locale-aware)
--------------------------------------------------

local function BuildPattern(fmt, anchorEnd)

    if type(fmt) ~= "string" or fmt:find("%$") then
        return nil
    end

    local pattern = fmt:gsub("([%^%$%(%)%.%[%]%*%+%-%?])", "%%%1")
    pattern = pattern:gsub("%%s", "(.+)")
    pattern = pattern:gsub("%%d", "(%%d+)")

    return "^" .. pattern .. (anchorEnd and "$" or "")

end

local function ArgIndex(fmt, kind)
    local n = 0

    for token in fmt:gmatch("%%([sd])") do
        n = n + 1
        if token == kind then
            return n
        end
    end
end

local xpPatterns = {}

do
    local fmt = COMBATLOG_XPGAIN_FIRSTPERSON

    if type(fmt) == "string" then
        local pattern = BuildPattern(fmt, false)
        local arg = ArgIndex(fmt, "d")

        if pattern and arg then
            xpPatterns[#xpPatterns + 1] = { pattern = pattern, arg = arg }
        end
    end

    -- English fallback.
    xpPatterns[#xpPatterns + 1] = {
        pattern = "^(.+) dies, you gain (%d[%d,]*) experience",
        arg = 2,
    }
end

-- Returns total XP and the bonus portion (rested/group bonus; negative for
-- penalties) from a kill message, or nil.
local function ParseXPMessage(message)

    if type(message) ~= "string" then
        return nil
    end

    for _, entry in ipairs(xpPatterns) do

        local s, e, c1, c2, c3 = message:find(entry.pattern)

        if s then

            local number = select(entry.arg, c1, c2, c3)
            number = tonumber((tostring(number):gsub(",", "")))

            if number and number > 0 then

                local bonus = 0
                local sign, amount = message:sub(e + 1):match("%(([%+%-]?)(%d[%d,]*)")

                if amount then
                    amount = tonumber((amount:gsub(",", "")))
                    if amount then
                        bonus = (sign == "-") and -amount or amount
                    end
                end

                return number, bonus

            end

        end

    end

end


--------------------------------------------------
-- COMBAT SESSION TRACKING (per character, per level)
--------------------------------------------------

local function GetCharStats()

    local key = (UnitName("player") or "Unknown") .. "-" .. (GetRealmName() or "Realm")
    local level = UnitLevel("player") or 0
    local entry = DB.charStats[key]

    if not entry then

        entry = { level = level, seconds = 0, kills = 0 }

        -- Seed from the old account-wide totals once.
        local legacyKills = tonumber(DB.combatTotalKills) or 0
        local legacySeconds = tonumber(DB.combatTotalSeconds) or 0

        if legacyKills > 0 then
            entry.seconds = legacySeconds
            entry.kills = legacyKills
        end

        DB.combatTotalKills = nil
        DB.combatTotalSeconds = nil

        DB.charStats[key] = entry

    end

    -- Mob XP and fight length change with level, so start fresh each level.
    if entry.level ~= level then
        entry.level, entry.seconds, entry.kills = level, 0, 0
    end

    return entry

end

local function StartCombatTracking()
    if paused then
        return
    end

    combatStartedAt = GetTime()
    combatSessionKills = 0
end

local function FinishCombatTracking()

    if combatStartedAt then

        if combatSessionKills > 0 and stats then
            stats.seconds = stats.seconds + (GetTime() - combatStartedAt)
            stats.kills = stats.kills + combatSessionKills

            -- Keep the average responsive by decaying very old data.
            if stats.kills > 300 then
                stats.seconds = stats.seconds * 0.5
                stats.kills = stats.kills * 0.5
            end
        end

    end

    combatStartedAt = nil
    combatSessionKills = 0

end

local function GetAverageTimePerMob()
    if stats and stats.kills > 0 then
        return stats.seconds / stats.kills
    end
end

-- Seconds between kills including downtime (looting, resting, travel).
local function GetPaceSecondsPerKill()
    local count = SeriesCount(killSeries)

    if count >= 2 then
        local span = killSeries.t[killSeries.tail] - killSeries.t[killSeries.whead]
        return span / (count - 1)
    end
end

local function ResetTracking()
    ClearHistories()
    sessionXP = 0

    session.kills = 0
    session.startPC = PauseClock()
    session.id = math.random(1, 999999999)

    if stats then
        stats.seconds, stats.kills = 0, 0
    end

    combatStartedAt = nil
    combatSessionKills = 0
end


--------------------------------------------------
-- GOLD TRACKING
--------------------------------------------------

local gold = {
    id = 0,          -- changes on every gold session reset
    startMoney = nil,
    startClock = nil,
    lastMoney = nil,

    loot = 0,        -- coin looted from monsters / containers
    vendor = 0,      -- sold to vendors
    quest = 0,       -- quest rewards
    spent = 0,       -- vendor purchases
    repairs = 0,     -- repair costs
    other = 0,       -- mail, auction house, trade, trainers, flights...
    lootValue = 0,   -- vendor value of items looted (not coin)
}

local goldContext = { merchant = false, mail = false, trade = false, auction = false }
local questMoneyExpected = 0
local questMoneyExpires = 0
local repairUntil = 0

local function StartGoldSession()
    local money = GetMoney() or 0

    gold.startMoney = money
    gold.lastMoney = money
    gold.startClock = PauseClock()
    gold.id = math.random(1, 999999999)

    gold.loot, gold.vendor, gold.quest = 0, 0, 0
    gold.spent, gold.repairs, gold.other = 0, 0, 0
    gold.lootValue = 0

    questMoneyExpected = 0
end

-- Returns net gold, gold/hr, loot value/hr (nil until enough time has passed).
local function GetGoldSessionData()

    if not gold.startMoney then
        return 0, nil, nil
    end

    local elapsed = PauseClock() - gold.startClock
    local net = (GetMoney() or 0) - gold.startMoney

    if elapsed >= MIN_GOLD_SECONDS then
        return net, net / elapsed * 3600, gold.lootValue / elapsed * 3600
    end

    return net, nil, nil

end

local function OnMoneyChanged()

    local money = GetMoney() or 0
    local previous = gold.lastMoney

    gold.lastMoney = money

    if not previous or not gold.startMoney then
        return
    end

    local delta = money - previous

    if delta == 0 then
        return
    end

    -- Money changes while paused are ignored entirely.
    if paused then
        gold.startMoney = gold.startMoney + delta
        return
    end

    local now = GetTime()

    if goldContext.merchant then

        if delta > 0 then
            gold.vendor = gold.vendor + delta
        elseif now <= repairUntil then
            gold.repairs = gold.repairs - delta
        else
            gold.spent = gold.spent - delta
        end

    elseif goldContext.mail or goldContext.trade or goldContext.auction then

        gold.other = gold.other + delta

    elseif delta > 0 then

        local questPart = 0

        if questMoneyExpected > 0 and now <= questMoneyExpires then
            questPart = min(delta, questMoneyExpected)
            questMoneyExpected = questMoneyExpected - questPart
        end

        gold.quest = gold.quest + questPart
        gold.loot = gold.loot + (delta - questPart)

    else

        gold.other = gold.other + delta

    end

end

local function NoteQuestMoney(amount)
    amount = tonumber(amount)

    if amount and amount > 0 then
        questMoneyExpected = questMoneyExpected + amount
        questMoneyExpires = GetTime() + 5
    end
end

-- Looted item value (vendor sell price x count).
local lootPatterns = {}

do
    local function AddLootPattern(fmt, fallback, hasCount)
        local pattern = BuildPattern(fmt, true)

        lootPatterns[#lootPatterns + 1] = {
            pattern = pattern or fallback,
            hasCount = hasCount,
        }
    end

    -- Multiple-item message first, otherwise the single pattern would also match it.
    AddLootPattern(LOOT_ITEM_SELF_MULTIPLE, "^You receive loot: (.+)x(%d+)%.$", true)
    AddLootPattern(LOOT_ITEM_SELF, "^You receive loot: (.+)%.$", false)
end

-- Newer clients moved GetItemInfo into C_Item; support both.
local getItemInfo = (C_Item and C_Item.GetItemInfo) or GetItemInfo

local function OnLootMessage(message)

    if paused or type(message) ~= "string" then
        return
    end

    for _, entry in ipairs(lootPatterns) do

        local link, count = message:match(entry.pattern)

        if link then

            if link:find("|Hitem:", 1, true) then

                count = entry.hasCount and tonumber(count) or 1

                if getItemInfo then

                    -- pcall so an unexpected client difference can never raise an
                    -- error; the sell price is the 11th return after pcall's flag.
                    local sellPrice = select(12, pcall(getItemInfo, link))

                    if type(sellPrice) == "number" and sellPrice > 0 then
                        gold.lootValue = gold.lootValue + sellPrice * count
                    end

                end

            end

            return

        end

    end

end

if hooksecurefunc and RepairAllItems then
    hooksecurefunc("RepairAllItems", function()
        repairUntil = GetTime() + 3
    end)
end


--------------------------------------------------
-- PAUSE
--------------------------------------------------

local UpdateTitle   -- defined with the UI below

local function SetPaused(state)

    state = state and true or false

    if state == paused then
        return
    end

    if state then

        paused = true
        pausedAt = GetTime()
        combatStartedAt = nil
        combatSessionKills = 0

    else

        pausedTotal = pausedTotal + (GetTime() - (pausedAt or GetTime()))
        pausedAt = nil
        paused = false

        -- Don't count XP gained while paused.
        snapXP, snapMax = UnitXP("player") or 0, UnitXPMax("player") or 0
        pendingDelta, accountedXP = 0, 0
        lastActivityPC = PauseClock()

    end

    if UpdateTitle then
        UpdateTitle()
    end

end


--------------------------------------------------
-- PARTY SNAPSHOT (read-only view for the party modules)
--------------------------------------------------
-- The party code only ever reads through this function, never the core's
-- internals. Fill the table you pass in to avoid creating garbage.
--   gold = gold EARNED (loot + vendor sales + quests); it never goes down
--          when you spend, so it is safe to turn into a rate.

local function GetPartySnapshot(out)

    out = out or {}

    local now = PauseClock()

    out.level = UnitLevel("player") or 0
    out.xp = UnitXP("player") or 0
    out.xpMax = UnitXPMax("player") or 0
    out.xpTotal = sessionXP
    out.kills = session.kills
    out.gold = gold.loot + gold.vendor + gold.quest
    out.sessionSeconds = max(0, floor(now - session.startPC))
    out.idleSeconds = lastActivityPC and max(0, floor(now - lastActivityPC)) or out.sessionSeconds
    out.sid = session.id
    out.gid = gold.id
    out.paused = paused

    -- Same estimate as your own window; nil until a kill has been seen.
    out.mobs = nil

    if lastValidBaseXP and out.xpMax > 0 then
        out.mobs = EstimateMobs(max(0, out.xpMax - out.xp), lastValidBaseXP, GetXPExhaustion() or 0)
    end

    return out

end


--------------------------------------------------
-- MAIN WINDOW
--------------------------------------------------

local main = CreateFrame("Frame", "PulseCheckFrame", UIParent)

main:SetSize(DB.width, DB.height)
main:SetFrameStrata("MEDIUM")
main:SetClampedToScreen(true)
main:EnableMouse(true)
main:SetMovable(true)

main.background = main:CreateTexture(nil, "BACKGROUND")
main.background:SetAllPoints()

-- Forward declarations for the window controls.
local optionsButton
local minimizeButton

local function ApplyWindowOpacity()
    main.background:SetColorTexture(0.035, 0.035, 0.045, DB.windowOpacity)

    if optionsButton then
        optionsButton:SetAlpha(DB.windowOpacity)
    end

    if minimizeButton then
        minimizeButton:SetAlpha(DB.windowOpacity)
    end
end

ApplyWindowOpacity()

-- Four separate edge textures create a crisp, one-physical-pixel border.
local borderSize = 1 / UIParent:GetEffectiveScale()

local function CreateBorderEdge(point1, relativePoint1, point2, relativePoint2)
    local edge = main:CreateTexture(nil, "BORDER")
    edge:SetColorTexture(0.35, 0.35, 0.4, 0.9)
    edge:SetPoint(point1, main, relativePoint1)

    if point2 then
        edge:SetPoint(point2, main, relativePoint2)
    end

    return edge
end

main.borderTop = CreateBorderEdge("TOPLEFT", "TOPLEFT", "TOPRIGHT", "TOPRIGHT")
main.borderTop:SetHeight(borderSize)

main.borderBottom = CreateBorderEdge("BOTTOMLEFT", "BOTTOMLEFT", "BOTTOMRIGHT", "BOTTOMRIGHT")
main.borderBottom:SetHeight(borderSize)

main.borderLeft = CreateBorderEdge("TOPLEFT", "TOPLEFT", "BOTTOMLEFT", "BOTTOMLEFT")
main.borderLeft:SetWidth(borderSize)

main.borderRight = CreateBorderEdge("TOPRIGHT", "TOPRIGHT", "BOTTOMRIGHT", "BOTTOMRIGHT")
main.borderRight:SetWidth(borderSize)


--------------------------------------------------
-- TITLE
--------------------------------------------------

main.title = main:CreateFontString(nil, "OVERLAY", "GameFontNormal")
main.title:SetPoint("TOP", main, "TOP", 0, -7)
main.title:SetText(TITLE)
main.title:SetTextColor(0.4, 0.85, 1)

UpdateTitle = function()
    if paused then
        main.title:SetText(TITLE .. " (paused)")
        main.title:SetTextColor(1, 0.65, 0.2)
    else
        main.title:SetText(TITLE)
        main.title:SetTextColor(0.4, 0.85, 1)
    end
end


--------------------------------------------------
-- DISPLAY ROWS
--------------------------------------------------

main.rows = {}

for _, data in ipairs(displayRows) do

    local row = {}

    row.label = main:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    row.label:SetJustifyH("LEFT")
    row.label:SetWordWrap(false)
    row.label:SetWidth(150)
    row.label:SetText(data.label .. ":")

    row.value = main:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
    row.value:SetJustifyH("RIGHT")

    main.rows[data.key] = row

end


--------------------------------------------------
-- MANUAL RESIZE HANDLE
--------------------------------------------------

local resizeGrip = CreateFrame("Button", nil, main)

resizeGrip:SetSize(16, 16)
resizeGrip:SetPoint("BOTTOMRIGHT", main, "BOTTOMRIGHT", -2, 2)
resizeGrip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
resizeGrip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
resizeGrip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")

local resizing = false
local resizeStartX, resizeStartY = 0, 0
local resizeStartWidth, resizeStartHeight = 0, 0

-- Only attached while the mouse button is held down.
local function ResizeOnUpdate()

    if not resizing or DB.locked then
        return
    end

    local cursorX, cursorY = GetCursorPosition()
    local scale = UIParent:GetEffectiveScale()

    cursorX = cursorX / scale
    cursorY = cursorY / scale

    local newWidth = Clamp(resizeStartWidth + (cursorX - resizeStartX), MIN_WIDTH, MAX_WIDTH)
    local newHeight = main:GetHeight()

    if not DB.autoHeight and not PartyView.showing then
        newHeight = Clamp(resizeStartHeight - (cursorY - resizeStartY),
            MIN_HEIGHT + PartyView.offset, MAX_HEIGHT + PartyView.offset)
    end

    main:SetSize(newWidth, newHeight)

end

local function StopResizing()
    resizing = false
    resizeGrip:SetScript("OnUpdate", nil)
end

resizeGrip:SetScript("OnMouseDown", function(self, button)

    if button ~= "LeftButton" or DB.locked then
        return
    end

    local cursorX, cursorY = GetCursorPosition()
    local scale = UIParent:GetEffectiveScale()

    resizeStartX = cursorX / scale
    resizeStartY = cursorY / scale
    resizeStartWidth = main:GetWidth()
    resizeStartHeight = main:GetHeight()

    -- Hold the top-left still while dragging so the grip follows the cursor.
    local left, top = main:GetLeft(), main:GetTop()

    if left and top then
        main:ClearAllPoints()
        main:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", left, top)
    end

    resizing = true
    self:SetScript("OnUpdate", ResizeOnUpdate)

end)

resizeGrip:SetScript("OnMouseUp", function()

    StopResizing()

    DB.width = floor(main:GetWidth())

    if not DB.autoHeight and not PartyView.showing then
        DB.height = floor(main:GetHeight() - PartyView.offset)
    end

    -- Save the new bottom edge (defined further down, so go through the frame).
    main:GetScript("OnDragStop")(main)

end)

local function UpdateGrip()

    local canResize = (not DB.locked) and (not DB.minimized)

    resizeGrip:SetShown(not DB.minimized)
    resizeGrip:EnableMouse(canResize)
    resizeGrip:SetAlpha(canResize and 1 or 0.35)

    if not canResize then
        StopResizing()
    end

end


--------------------------------------------------
-- WINDOW POSITION AND LOCKING
--------------------------------------------------
-- DB.expandDirection picks the edge that stays still on minimize, restore and
-- auto-height: "up" anchors the bottom-left corner, "down" the top-left.

local function SavePosition()

    local point = DB.expandDirection == "down" and "TOPLEFT" or "BOTTOMLEFT"
    local left = main:GetLeft()
    local edge

    if point == "TOPLEFT" then
        edge = main:GetTop()
    else
        edge = main:GetBottom()
    end

    if not left or not edge then
        return
    end

    DB.position.point = point
    DB.position.relativePoint = "BOTTOMLEFT"
    DB.position.left = left
    DB.position.top = point == "TOPLEFT" and edge or nil
    DB.position.bottom = point == "BOTTOMLEFT" and edge or nil

    -- Moving and resizing leave other anchors behind, so re-anchor.
    main:ClearAllPoints()
    main:SetPoint(point, UIParent, "BOTTOMLEFT", left, edge)

end

local function ApplyPosition()

    local pos = DB.position

    main:ClearAllPoints()

    if pos.left ~= nil and pos.bottom ~= nil then

        main:SetPoint("BOTTOMLEFT", UIParent, "BOTTOMLEFT", pos.left, pos.bottom)

    elseif pos.left ~= nil and pos.top ~= nil then

        -- Top anchor. One saved by an older version is converted once the
        -- window has its real size (see PLAYER_ENTERING_WORLD).
        main:SetPoint("TOPLEFT", UIParent, "BOTTOMLEFT", pos.left, pos.top)

    else

        main:SetPoint(
            pos.point or "CENTER",
            UIParent,
            pos.relativePoint or "CENTER",
            pos.x or 0,
            pos.y or 150
        )

    end

end

local function UpdateLock()

    if DB.locked then
        main:RegisterForDrag()
    else
        main:RegisterForDrag("LeftButton")
    end

    UpdateGrip()

end


--------------------------------------------------
-- WINDOW LAYOUT (compact rows, minimized, auto-height)
--------------------------------------------------

local function PlaceRow(row, index)

    local y = -ROW_TOP - PartyView.offset - index * ROW_HEIGHT

    row.label:ClearAllPoints()
    row.value:ClearAllPoints()

    row.label:SetPoint("TOPLEFT", main, "TOPLEFT", 10, y)
    row.value:SetPoint("TOPRIGHT", main, "TOPRIGHT", -10, y)

end

local function ApplyWindowLayout()

    layoutDirty = false
    labelsDirty = true

    -- The tab strip takes one line, only while the tabs are offered.
    PartyView.offset = (PartyView.available and not DB.minimized) and 18 or 0

    if DB.minimized then

        local selected = DB.minimizedRow
        local hasRow = selected ~= "none"

        main:SetSize(DB.width, hasRow and MINIMIZED_HEIGHT_WITH_ROW or MINIMIZED_HEIGHT_EMPTY)

        for _, data in ipairs(displayRows) do

            local row = main.rows[data.key]
            local showRow = hasRow and data.key == selected

            PlaceRow(row, 0)

            row.label:SetShown(showRow)
            row.value:SetShown(showRow)

        end

    else

        local visible = 0

        for _, data in ipairs(displayRows) do

            local row = main.rows[data.key]
            local showRow = (row.enabled and not PartyView.showing) and true or false

            if showRow then
                PlaceRow(row, visible)
                visible = visible + 1
            end

            row.label:SetShown(showRow)
            row.value:SetShown(showRow)

        end

        local height = DB.height

        if DB.autoHeight then
            height = max(MIN_AUTO_HEIGHT, ROW_TOP + visible * ROW_HEIGHT + 10)
        end

        height = height + PartyView.offset

        if PartyView.showing then
            height = PartyView.height    -- the Party tab always fits its rows
        end

        main:SetSize(DB.width, height)

    end

    if PartyView.Draw then
        PartyView.Draw()
    end

    UpdateGrip()

    if minimizeButton then
        minimizeButton:SetText(DB.minimized and "+" or "-")
        minimizeButton:SetAlpha(DB.windowOpacity)
    end

end

main:SetScript("OnDragStart", function(self)
    if not DB.locked then
        self:StartMoving()
    end
end)

main:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
    SavePosition()
end)

main:SetScript("OnSizeChanged", function(self, width, height)

    DB.width = floor(width)

    if not DB.minimized and not DB.autoHeight and not PartyView.showing then
        DB.height = floor(height - PartyView.offset)
    end

    labelsDirty = true

end)

ApplyPosition()
UpdateLock()


--------------------------------------------------
-- ROW HELPERS
--------------------------------------------------

local function SetRow(key, text, enabled, signedValue)

    local row = main.rows[key]

    if not row then
        return
    end

    enabled = enabled and true or false

    if row.enabled ~= enabled then
        row.enabled = enabled
        layoutDirty = true
    end

    if row.text ~= text then
        row.text = text
        row.value:SetText(text)
        labelsDirty = true
    end

    local colorKey = 0

    if signedValue ~= nil then
        if signedValue > 0 then
            colorKey = 1
        elseif signedValue < 0 then
            colorKey = -1
        else
            colorKey = 2
        end
    end

    if row.colorKey ~= colorKey then

        row.colorKey = colorKey

        if colorKey == 1 then
            row.value:SetTextColor(0.2, 1, 0.2)
        elseif colorKey == -1 then
            row.value:SetTextColor(1, 0.3, 0.3)
        else
            row.value:SetTextColor(1, 1, 1)
        end

    end

end

-- Labels are truncated (never overlapped) when the window is narrow.
local function FitLabels()

    labelsDirty = false

    local width = main:GetWidth() or DB.width

    for _, data in ipairs(displayRows) do
        local row = main.rows[data.key]
        row.label:SetWidth(max(30, width - 26 - row.value:GetStringWidth()))
    end

end


--------------------------------------------------
-- TOOLTIP
--------------------------------------------------

local function ShowMainTooltip()

    GameTooltip:SetOwner(main, "ANCHOR_RIGHT")

    GameTooltip:AddLine(paused and (TITLE .. " (paused)") or TITLE, 0.4, 0.85, 1)

    local averaging = DB.averageMode == "lastN"
        and ("last " .. DB.lastN .. " kills")
        or (DB.windowMinutes .. " min window")

    local questMode = DB.questXPMode == "include" and "included"
        or (DB.questXPMode == "exclude" and "excluded" or "spread over window")

    GameTooltip:AddLine("Averages: " .. averaging, 0.8, 0.8, 0.8)
    GameTooltip:AddLine("Quest/bonus XP in rates: " .. questMode, 0.8, 0.8, 0.8)

    if DB.ignoreIdle then
        GameTooltip:AddLine("Idle gaps over " .. IDLE_GAP .. "s are ignored", 0.8, 0.8, 0.8)
    end

    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("XP in window", 1, 0.82, 0)
    GameTooltip:AddDoubleLine("Monsters", FormatNumber(killSeries.wx), 1, 1, 1, 1, 1, 1)
    GameTooltip:AddDoubleLine("Quests", FormatNumber(questSeries.wx), 1, 1, 1, 1, 1, 1)
    GameTooltip:AddDoubleLine("Other (exploration, etc.)", FormatNumber(otherSeries.wx), 1, 1, 1, 1, 1, 1)

    local pace = GetPaceSecondsPerKill()
    local combatTime = GetAverageTimePerMob()

    GameTooltip:AddDoubleLine(
        "Time per kill (incl. downtime)",
        pace and FormatDuration(pace) or "--",
        1, 1, 1, 1, 1, 1
    )

    GameTooltip:AddDoubleLine(
        "Combat time per mob",
        combatTime and FormatDuration(combatTime) or "--",
        1, 1, 1, 1, 1, 1
    )

    local pool = GetXPExhaustion() or 0

    if pool > 0 then
        GameTooltip:AddDoubleLine("Rested XP", FormatNumber(pool), 1, 1, 1, 0.5, 0.7, 1)
    end

    GameTooltip:AddLine(" ")
    GameTooltip:AddLine("Gold this session", 1, 0.82, 0)

    local function Line(label, amount)
        local r, g, b = 1, 1, 1

        if amount > 0 then
            r, g, b = 0.2, 1, 0.2
        elseif amount < 0 then
            r, g, b = 1, 0.3, 0.3
        end

        GameTooltip:AddDoubleLine(label, FormatGold(amount), 1, 1, 1, r, g, b)
    end

    Line("Loot (coin)", gold.loot)
    Line("Vendor sales", gold.vendor)
    Line("Quest rewards", gold.quest)
    Line("Vendor purchases", -gold.spent)
    Line("Repairs", -gold.repairs)
    Line("Other (mail, AH, trainers...)", gold.other)

    local net = GetGoldSessionData()
    Line("Net", net)

    GameTooltip:AddDoubleLine(
        "Looted items (vendor value)",
        FormatGold(gold.lootValue),
        0.7, 0.7, 0.7, 0.7, 0.7, 0.7
    )

    GameTooltip:Show()

end

main:SetScript("OnEnter", ShowMainTooltip)

main:SetScript("OnLeave", function()
    GameTooltip:Hide()
end)


--------------------------------------------------
-- DISPLAY UPDATE
--------------------------------------------------

local function UpdateDisplay()

    local now = Clock()
    local windowSeconds = DB.windowMinutes * 60

    AdvanceAllSeries(now, windowSeconds)

    local show = DB.display
    local currentXP = UnitXP("player") or 0
    local maxXP = UnitXPMax("player") or 0
    local remainingXP = GetXPRemaining()
    local atMax, maxReason = IsAtMaxLevel()
    local pool = GetXPExhaustion() or 0

    ------------------------------------------------
    -- Monster averages
    ------------------------------------------------

    local windowKills = SeriesCount(killSeries)
    local sumX, sumB, count = 0, 0, 0

    if DB.averageMode == "lastN" then

        local from = max(killSeries.head, killSeries.tail - DB.lastN + 1)

        for i = from, killSeries.tail do
            sumX = sumX + killSeries.x[i]
            sumB = sumB + killSeries.b[i]
        end

        count = max(0, killSeries.tail - from + 1)

    else

        sumX, sumB, count = killSeries.wx, killSeries.wb, windowKills

    end

    local averageXP, baseXP, staleAverage = 0, 0, false

    if count > 0 then
        averageXP, baseXP = sumX / count, sumB / count
        lastValidAvgXP, lastValidBaseXP = averageXP, baseXP
    elseif lastValidBaseXP then
        averageXP, baseXP, staleAverage = lastValidAvgXP, lastValidBaseXP, true
    end

    local averageSuffix = staleAverage and STALE or ""

    ------------------------------------------------
    -- Mobs to level
    ------------------------------------------------

    local mobsText

    if atMax then
        mobsText = maxReason
    else
        local mobs = EstimateMobs(remainingXP, baseXP, pool)
        mobsText = mobs and (FormatNumber(mobs) .. averageSuffix) or "Collecting data"
    end

    ------------------------------------------------
    -- XP rate, time to level, ETA
    ------------------------------------------------

    local xpPerHour = ComputeXPPerHour(now, windowSeconds)
    local staleRate = false

    if xpPerHour > 0 then
        lastValidXPPerHour = xpPerHour
    elseif lastValidXPPerHour then
        xpPerHour = lastValidXPPerHour
        staleRate = true
    end

    local rateSuffix = staleRate and STALE or ""
    local timeText, etaText

    if atMax then
        timeText, etaText = maxReason, maxReason
    elseif xpPerHour > 0 then
        local seconds = remainingXP / xpPerHour * 3600
        timeText = FormatDuration(seconds) .. rateSuffix
        etaText = FormatETA(seconds) .. rateSuffix
    else
        timeText, etaText = "Collecting data", "Collecting data"
    end

    ------------------------------------------------
    -- Other values
    ------------------------------------------------

    local averageTime = GetAverageTimePerMob()

    local progressText = "--"
    if atMax then
        progressText = maxReason
    elseif maxXP > 0 then
        progressText = string.format("%.1f%%", currentXP / maxXP * 100)
    end

    local restedText = "None"
    if atMax or maxXP <= 0 then
        restedText = "--"
    elseif pool > 0 then
        restedText = string.format("%s (%d%%)", FormatNumber(pool), floor(pool / maxXP * 100 + 0.5))
    end

    local net, goldPerHour, lootPerHour = GetGoldSessionData()

    ------------------------------------------------
    -- Rows
    ------------------------------------------------

    SetRow("mobs", mobsText, show.mobs)
    SetRow("time", timeText, show.time)
    SetRow("eta", etaText, show.eta)
    SetRow("progress", progressText, show.progress)
    SetRow("kills", FormatNumber(windowKills), show.kills)

    SetRow(
        "averageXP",
        averageXP > 0 and (FormatNumber(averageXP) .. averageSuffix) or "Collecting data",
        show.averageXP
    )

    SetRow(
        "averageTime",
        averageTime and FormatDuration(averageTime) or "Collecting data",
        show.averageTime
    )

    SetRow("remainingXP", atMax and maxReason or FormatNumber(remainingXP), show.remainingXP)
    SetRow("rested", restedText, show.rested)

    SetRow(
        "xpPerHour",
        xpPerHour > 0 and (FormatNumber(xpPerHour) .. rateSuffix) or "Collecting data",
        show.xpPerHour
    )

    SetRow("sessionXP", FormatNumber(sessionXP), show.sessionXP)

    SetRow(
        "goldPerHour",
        goldPerHour and (FormatGold(goldPerHour) .. "/hr") or "--",
        show.goldPerHour,
        goldPerHour or 0
    )

    SetRow("goldSession", FormatGold(net), show.goldSession, net)

    SetRow(
        "lootValue",
        lootPerHour and (FormatGold(lootPerHour) .. "/hr") or "--",
        show.lootValue
    )

    if PartyView.Update and PartyView.Update() then
        layoutDirty = true
    end

    if layoutDirty then
        ApplyWindowLayout()
    end

    if labelsDirty then
        FitLabels()
    end

    if GameTooltip:IsShown() and GameTooltip:GetOwner() == main then
        ShowMainTooltip()
    end

end


--------------------------------------------------
-- OPTIONS WINDOW
--------------------------------------------------

local OPTIONS_WIDTH, OPTIONS_HEIGHT = 440, 690

local options = CreateFrame("Frame", "PulseCheckOptions", UIParent)

options:SetSize(OPTIONS_WIDTH, OPTIONS_HEIGHT)
options:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
options:SetFrameStrata("DIALOG")
options:SetClampedToScreen(true)
options:EnableMouse(true)
options:SetMovable(true)
options:RegisterForDrag("LeftButton")

options.background = options:CreateTexture(nil, "BACKGROUND")
options.background:SetAllPoints()
options.background:SetColorTexture(0.04, 0.04, 0.05, 0.98)

options.title = options:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
options.title:SetPoint("TOP", 0, -15)
options.title:SetText("Pulse Check Options")
options.title:SetTextColor(0.4, 0.85, 1)

options:SetScript("OnDragStart", function(self)
    self:StartMoving()
end)

options:SetScript("OnDragStop", function(self)
    self:StopMovingOrSizing()
end)

-- Escape closes the options window.
tinsert(UISpecialFrames, "PulseCheckOptions")

local close = CreateFrame("Button", nil, options, "UIPanelCloseButton")
close:SetPoint("TOPRIGHT", -3, -3)

local optionRefreshers = {}

local function CreateOptionLabel(text, y, x)
    local label = options:CreateFontString(nil, "OVERLAY", "GameFontNormal")
    label:SetPoint("TOPLEFT", x or 18, y)
    label:SetText(text)
    return label
end

local function CreateCheckbox(x, y, text, getter, setter)

    local checkbox = CreateFrame("CheckButton", nil, options, "UICheckButtonTemplate")

    checkbox:SetSize(24, 24)
    checkbox:SetPoint("TOPLEFT", x, y)

    local label = checkbox:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
    label:SetPoint("LEFT", checkbox, "RIGHT", 2, 0)
    label:SetText(text)

    checkbox:SetScript("OnClick", function(self)
        setter(self:GetChecked() and true or false)
    end)

    local function Refresh()
        checkbox:SetChecked(getter())
    end

    optionRefreshers[#optionRefreshers + 1] = Refresh
    Refresh()

    return checkbox

end

local function CreateDropdown(name, y, width, choices, getter, setter)

    local dropdown = CreateFrame("Frame", name, options, "UIDropDownMenuTemplate")
    dropdown:SetPoint("TOPLEFT", options, "TOPLEFT", 2, y)
    UIDropDownMenu_SetWidth(dropdown, width)

    local function Refresh()
        local selected = getter()

        UIDropDownMenu_SetSelectedValue(dropdown, selected)

        for _, choice in ipairs(choices) do
            if choice.key == selected then
                UIDropDownMenu_SetText(dropdown, choice.label)
            end
        end
    end

    local function OnSelect(_, key)
        setter(key)
        Refresh()
    end

    UIDropDownMenu_Initialize(dropdown, function(self, level)
        for _, choice in ipairs(choices) do
            local info = UIDropDownMenu_CreateInfo()

            info.text = choice.label
            info.value = choice.key
            info.arg1 = choice.key
            info.checked = getter() == choice.key
            info.func = OnSelect

            UIDropDownMenu_AddButton(info, level)
        end
    end)

    optionRefreshers[#optionRefreshers + 1] = Refresh
    Refresh()

    return dropdown

end

local function CreateNumberBox(point, relativeTo, relativePoint, x, y, width, maxLetters, getter)

    local box = CreateFrame("EditBox", nil, options, "InputBoxTemplate")

    box:SetSize(width, 24)
    box:SetPoint(point, relativeTo, relativePoint, x, y)
    box:SetAutoFocus(false)
    box:SetNumeric(true)
    box:SetMaxLetters(maxLetters)

    local function Refresh()
        box:SetText(tostring(getter()))
    end

    optionRefreshers[#optionRefreshers + 1] = Refresh
    Refresh()

    return box

end

local function CreateApplyButton(anchor, text, width, onClick)
    local button = CreateFrame("Button", nil, options, "UIPanelButtonTemplate")

    button:SetSize(width or 70, 24)
    button:SetPoint("LEFT", anchor, "RIGHT", 10, 0)
    button:SetText(text or "Apply")
    button:SetScript("OnClick", onClick)

    return button
end

--------------------------------------------------
-- DISPLAY OPTIONS (two columns)
--------------------------------------------------

CreateOptionLabel("Window Information", -42)

for i, data in ipairs(displayRows) do

    local column = (i <= 7) and 0 or 1
    local rowIndex = (i - 1) % 7

    CreateCheckbox(
        14 + column * 212,
        -62 - rowIndex * 24,
        data.option,
        function() return DB.display[data.key] end,
        function(value)
            DB.display[data.key] = value
            layoutDirty = true
            UpdateDisplay()
        end
    )

end

--------------------------------------------------
-- MINIMIZED DISPLAY OPTION
--------------------------------------------------

CreateOptionLabel("When minimized, show:", -238)

do
    local choices = { { key = "none", label = "None" } }

    for _, data in ipairs(displayRows) do
        choices[#choices + 1] = { key = data.key, label = data.label }
    end

    CreateDropdown(
        "PulseCheckMinimizedRowDropdown", -250, 190, choices,
        function() return DB.minimizedRow end,
        function(key)
            DB.minimizedRow = key
            layoutDirty = true
            UpdateDisplay()
        end
    )
end

--------------------------------------------------
-- TRACKING PERIOD
--------------------------------------------------

CreateOptionLabel("Tracking Period (minutes)", -292)

local periodBox = CreateNumberBox(
    "TOPLEFT", options, "TOPLEFT", 20, -312, 70, 4,
    function() return DB.windowMinutes end
)

CreateApplyButton(periodBox, "Apply", 85, function()

    local value = tonumber(periodBox:GetText())

    if value and value >= 1 and value <= 1440 then
        SetWindowMinutes(value)
        UpdateDisplay()
    else
        periodBox:SetText(tostring(DB.windowMinutes))
    end

    periodBox:ClearFocus()

end)

--------------------------------------------------
-- AVERAGING MODE
--------------------------------------------------

CreateOptionLabel("Average XP based on:", -346)
CreateOptionLabel("Last N kills (3-100):", -346, 250)

CreateDropdown(
    "PulseCheckAverageModeDropdown", -358, 150,
    {
        { key = "window", label = "Rolling window" },
        { key = "lastN", label = "Last N kills" },
    },
    function() return DB.averageMode end,
    function(key)
        DB.averageMode = key
        UpdateDisplay()
    end
)

local lastNBox = CreateNumberBox(
    "TOPLEFT", options, "TOPLEFT", 254, -364, 55, 3,
    function() return DB.lastN end
)

CreateApplyButton(lastNBox, "Apply", 70, function()

    local value = tonumber(lastNBox:GetText())

    if value and value >= 3 and value <= 100 then
        DB.lastN = floor(value)
        UpdateDisplay()
    else
        lastNBox:SetText(tostring(DB.lastN))
    end

    lastNBox:ClearFocus()

end)

--------------------------------------------------
-- QUEST / BONUS XP
--------------------------------------------------

CreateOptionLabel("Quest & bonus XP in XP/hour:", -400)

CreateDropdown(
    "PulseCheckQuestModeDropdown", -412, 190,
    {
        { key = "include", label = "Include when earned" },
        { key = "exclude", label = "Exclude" },
        { key = "spread", label = "Spread over window" },
    },
    function() return DB.questXPMode end,
    function(key)
        DB.questXPMode = key
        UpdateDisplay()
    end
)

--------------------------------------------------
-- EXPAND DIRECTION
--------------------------------------------------

CreateOptionLabel("Window expands:", -400, 250)

CreateDropdown(
    "PulseCheckExpandDropdown", -412, 100,
    {
        { key = "up", label = "Up" },
        { key = "down", label = "Down" },
    },
    function() return DB.expandDirection end,
    function(key)
        DB.expandDirection = key
        SavePosition()    -- same place on screen, new fixed edge
    end
):SetPoint("TOPLEFT", options, "TOPLEFT", 236, -412)

--------------------------------------------------
-- BEHAVIOR TOGGLES
--------------------------------------------------

CreateCheckbox(
    14, -452, "Ignore idle gaps over 2 minutes in rates",
    function() return DB.ignoreIdle end,
    function(value)
        DB.ignoreIdle = value
        ClearHistories()
        UpdateDisplay()
        Print("Clock mode changed - kill and XP history was cleared.")
    end
)

CreateCheckbox(
    14, -476, "Auto-fit window height to visible rows",
    function() return DB.autoHeight end,
    function(value)
        DB.autoHeight = value
        layoutDirty = true
        UpdateDisplay()
    end
)

CreateCheckbox(
    14, -500, "Track non-kill XP (exploration, etc.)",
    function() return DB.trackOtherXP end,
    function(value)
        DB.trackOtherXP = value
    end
)

--------------------------------------------------
-- WINDOW SIZE OPTIONS
--------------------------------------------------

CreateOptionLabel("Window Size (width / height)", -532)

local widthBox = CreateNumberBox(
    "TOPLEFT", options, "TOPLEFT", 20, -552, 65, 3,
    function() return DB.width end
)

local heightBox = CreateNumberBox(
    "LEFT", widthBox, "RIGHT", 25, 0, 65, 3,
    function() return DB.height end
)

CreateApplyButton(heightBox, "Apply", 85, function()

    local width = tonumber(widthBox:GetText())
    local height = tonumber(heightBox:GetText())

    if width and height
        and width >= MIN_WIDTH and width <= MAX_WIDTH
        and height >= MIN_HEIGHT and height <= MAX_HEIGHT then

        DB.width = width
        DB.height = height
        layoutDirty = true
        UpdateDisplay()

    else

        widthBox:SetText(tostring(DB.width))
        heightBox:SetText(tostring(DB.height))

    end

    widthBox:ClearFocus()
    heightBox:ClearFocus()

end)

--------------------------------------------------
-- WINDOW OPACITY
--------------------------------------------------

CreateOptionLabel("Window Opacity", -586)

local opacityValue = options:CreateFontString(nil, "OVERLAY", "GameFontHighlight")
opacityValue:SetPoint("TOPRIGHT", options, "TOPRIGHT", -22, -586)
opacityValue:SetText(string.format("%d%%", floor(DB.windowOpacity * 100 + 0.5)))

local opacitySlider = CreateFrame("Slider", nil, options)
opacitySlider:SetPoint("TOPLEFT", options, "TOPLEFT", 20, -610)
opacitySlider:SetSize(250, 16)
opacitySlider:SetOrientation("HORIZONTAL")
opacitySlider:SetMinMaxValues(20, 100)
opacitySlider:SetValueStep(1)
opacitySlider:SetObeyStepOnDrag(true)
opacitySlider:SetThumbTexture("Interface\\Buttons\\UI-SliderBar-Button-Horizontal")

local sliderThumb = opacitySlider:GetThumbTexture()
if sliderThumb then
    sliderThumb:SetSize(16, 20)
end

local sliderTrack = opacitySlider:CreateTexture(nil, "BACKGROUND")
sliderTrack:SetColorTexture(0.15, 0.15, 0.17, 1)
sliderTrack:SetPoint("LEFT", opacitySlider, "LEFT", 0, 0)
sliderTrack:SetPoint("RIGHT", opacitySlider, "RIGHT", 0, 0)
sliderTrack:SetHeight(4)

local opacityLow = options:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
opacityLow:SetPoint("TOPLEFT", opacitySlider, "BOTTOMLEFT", 0, -5)
opacityLow:SetText("20%")

local opacityHigh = options:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
opacityHigh:SetPoint("TOPRIGHT", opacitySlider, "BOTTOMRIGHT", 0, -5)
opacityHigh:SetText("100%")

opacitySlider:SetScript("OnValueChanged", function(self, value)
    value = Clamp(floor(value + 0.5), 20, 100)
    DB.windowOpacity = value / 100
    opacityValue:SetText(string.format("%d%%", value))
    ApplyWindowOpacity()
end)

opacitySlider:SetValue(floor(DB.windowOpacity * 100 + 0.5))

optionRefreshers[#optionRefreshers + 1] = function()
    opacitySlider:SetValue(floor(DB.windowOpacity * 100 + 0.5))
end

--------------------------------------------------
-- RESET BUTTONS
--------------------------------------------------

local resetStatsButton = CreateFrame("Button", nil, options, "UIPanelButtonTemplate")
resetStatsButton:SetSize(150, 24)
resetStatsButton:SetPoint("BOTTOMLEFT", options, "BOTTOMLEFT", 20, 14)
resetStatsButton:SetText("Reset XP / Kill Stats")

resetStatsButton:SetScript("OnClick", function()
    ResetTracking()
    UpdateDisplay()
    Print("Kill, XP and combat tracking statistics reset.")
end)

local resetGoldButton = CreateFrame("Button", nil, options, "UIPanelButtonTemplate")
resetGoldButton:SetSize(150, 24)
resetGoldButton:SetPoint("LEFT", resetStatsButton, "RIGHT", 10, 0)
resetGoldButton:SetText("Reset Gold Session")

resetGoldButton:SetScript("OnClick", function()
    StartGoldSession()
    UpdateDisplay()
    Print("Gold session reset.")
end)

options:Hide()

local function ToggleOptions()

    if options:IsShown() then
        options:Hide()
        return
    end

    for _, refresh in ipairs(optionRefreshers) do
        refresh()
    end

    -- Shrink on small screens so the whole window stays reachable.
    options:SetScale(Clamp((UIParent:GetHeight() - 60) / OPTIONS_HEIGHT, 0.5, 1))
    options:Show()

end


--------------------------------------------------
-- MINIMIZE / RESTORE BUTTON
--------------------------------------------------

minimizeButton = CreateFrame("Button", nil, main, "UIPanelButtonTemplate")

minimizeButton:SetSize(18, 18)
minimizeButton:SetPoint("TOPLEFT", main, "TOPLEFT", 5, -4)
minimizeButton:SetFrameLevel(main:GetFrameLevel() + 5)
minimizeButton:SetText(DB.minimized and "+" or "-")
minimizeButton:SetAlpha(DB.windowOpacity)

minimizeButton:SetScript("OnClick", function()
    DB.minimized = not DB.minimized
    layoutDirty = true
    UpdateDisplay()
end)

minimizeButton:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_TOP")
    GameTooltip:SetText(DB.minimized and "Restore window" or "Minimize window", 1, 1, 1)
    GameTooltip:Show()
end)

minimizeButton:SetScript("OnLeave", function()
    GameTooltip:Hide()
end)


--------------------------------------------------
-- MAIN WINDOW OPTIONS BUTTON
--------------------------------------------------

optionsButton = CreateFrame("Button", nil, main)
optionsButton:SetSize(18, 18)
optionsButton:SetPoint("TOPRIGHT", main, "TOPRIGHT", -5, -4)
optionsButton:SetFrameLevel(main:GetFrameLevel() + 5)
optionsButton:EnableMouse(true)

-- Blizzard's familiar settings cog artwork.
optionsButton:SetNormalTexture("Interface\\Buttons\\UI-OptionsButton")
optionsButton:SetHighlightTexture("Interface\\Buttons\\ButtonHilight-Square", "ADD")

local optionsButtonTexture = optionsButton:GetNormalTexture()
if optionsButtonTexture then
    optionsButtonTexture:SetAllPoints(optionsButton)
end

optionsButton:SetScript("OnClick", function()
    ToggleOptions()
end)

optionsButton:SetScript("OnEnter", function(self)
    GameTooltip:SetOwner(self, "ANCHOR_TOP")
    GameTooltip:SetText("Pulse Check Options", 1, 1, 1)
    GameTooltip:AddLine("Click to open settings", 0.8, 0.8, 0.8)
    GameTooltip:Show()
end)

optionsButton:SetScript("OnLeave", function()
    GameTooltip:Hide()
end)

ApplyWindowOpacity()
ApplyWindowLayout()


--------------------------------------------------
-- PARTY COMMUNICATION AND STATISTICS SHARING
--------------------------------------------------
-- Phase 2: detection, version handshake, roster, heartbeat.
-- Phase 3: sharing of level / XP / kills / gold / session statistics.
--
-- Protocol v2 (prefix "MTLParty", PARTY / INSTANCE_CHAT, ":" delimited;
-- "|" is avoided because chat can treat it as an escape character).
-- Every message carries the sender's character GUID, because names can be
-- ambiguous (first and last names, realms) while a GUID identifies exactly
-- one character:
--   H:guid:proto:flags:isReply:version:name       hello (flags = sharing bitmask)
--   K:guid:seq                                    keepalive (nothing changed)
--   U:guid:seq:sid:gid:lvl:xp:xpMax:xpTotal:kills:gold:sess:idle:mobs   statistics update
--   B:guid                                        goodbye
-- Fields in U that the sender does not share are sent empty, so disabling a
-- category stops the data from being transmitted at all.
-- Counters (xpTotal, kills, gold) are cumulative since the sender's session
-- started; receivers compute rates over their own 15-minute window. sid / gid
-- change when the sender resets their session, so receivers restart baselines.
-- Unknown message types are ignored so newer versions can add more.
--
-- Everything lives in its own function: it reads DB, Print and
-- GetPartySnapshot from the core, and the core never depends on it, so a
-- communication failure cannot affect personal tracking.

local PartyCommand   -- assigned inside the function below

-- The module runs inside its own function so its locals count against that
-- function's limit (200) instead of the main chunk's.
;(function()

    local PREFIX = "MTLParty"            -- registered addon message prefix (max 16 chars)
    local PROTO = 2                      -- protocol version; must match to interoperate
    local ADDON_VERSION = "2.9.0"

    local SEND_INTERVAL = 1.0            -- prefix allowance regains 1 message per second
    local KEEPALIVE_INTERVAL = 30        -- seconds between periodic updates
    local STALE_AFTER = 95               -- about three missed intervals
    local HELLO_DELAY_MIN, HELLO_DELAY_MAX = 3, 6      -- after joining / reloading
    local REPLY_DELAY_MIN, REPLY_DELAY_MAX = 0.5, 3    -- staggered replies
    local DISCOVERY_MIN, DISCOVERY_MAX = 60, 600       -- re-introduction beacon backoff (seconds)
    local UPDATE_MIN_GAP = 5             -- minimum seconds between immediate updates
    local RATE_WINDOW = 900              -- 15-minute window for party rates
    local MIN_RATE_SPAN = 120            -- seconds of history needed before showing a rate
    local MAX_SAMPLES = 60
    local TICK = 0.25
    local MAX_QUEUE = 20
    local MAX_BACKOFF = 30               -- longest wait after the game throttles us (seconds)
    local LOCKDOWN_HOLD = 30             -- wait after the game locks addon messages
    local RATE_LIMIT_PER_MIN = 40        -- messages accepted from one sender per minute
    local LOG_MAX = 60                   -- recent events kept for /mtl party log

    local FLAG_XP, FLAG_KILLS, FLAG_GOLD, FLAG_SESSION = 1, 2, 4, 8

    local sendFn = (C_ChatInfo and C_ChatInfo.SendAddonMessage) or SendAddonMessage
    local registerFn = (C_ChatInfo and C_ChatInfo.RegisterAddonMessagePrefix) or RegisterAddonMessagePrefix

    if registerFn then
        pcall(registerFn, PREFIX)
    end

    local myGuid            -- this character's GUID (identity is by GUID, never by name)
    local active = false

    -- member: { proto, version, flags, firstSeen, lastSeen, lastSeq, compatible,
    --           sid, gid, level, xp, xpMax, xpTotal, kills, gold, sess, idle,
    --           updatedAt, levelUpAt, samples, name, sender }
    -- All three tables below are keyed by character GUID.
    local members = {}
    local roster = {}       -- guid -> unit token ("party1"...)
    local rosterNames = {}  -- guid -> display name
    local prevRoster = {}
    local strangers = {}    -- names heard on the party channel that are not in our roster

    local queue = {}        -- outgoing FIFO: { text, key, tries }
    local nextSendAt = 0
    local helloAt, replyAt
    local lastHelloAt = 0
    local nextKeepalive = 0
    local keepSeq = 0
    local nextDiscovery = 0
    local discoveryInterval = DISCOVERY_MIN

    local updateDue
    local lastUpdateAt = 0
    local lastChangeKey
    local levelOverride     -- level from PLAYER_LEVEL_UP while UnitLevel still lags

    local snap = {}                       -- reused buffer for GetPartySnapshot
    local selfRec = { samples = {} }      -- our own samples, for party totals

    local holdUntil = 0         -- nothing is sent before this time (throttle / lockdown)
    local backoff = 0           -- current wait after a throttle; doubles up to MAX_BACKOFF
    local chatLockAt            -- when the game last warned that addon chat is about to lock
    local lastSentAt = 0
    local lastResult = "nothing sent yet"
    local lastCode              -- raw code of the last send the game did not accept
    local heardRate = {}        -- name key -> { start, count } for per-sender rate limiting
    local logLines = {}         -- recent events, kept even when debug printing is off

    local stats = { sent = 0, received = 0, ignored = 0, throttled = 0, dropped = 0, refused = 0 }
    local sentSince = 0

    local partyFrame = CreateFrame("Frame")


    --------------------------------------------------
    -- HELPERS
    --------------------------------------------------

    -- Every event is recorded (so /mtl party log works after the fact);
    -- debug mode also prints it as it happens.
    local function Dbg(fmt, ...)
        local text = string.format(fmt, ...)

        logLines[#logLines + 1] = date("%H:%M:%S") .. " " .. text

        if #logLines > LOG_MAX then
            table.remove(logLines, 1)
        end

        if DB.party and DB.party.debug then
            print("|cff888888Pulse Check party:|r " .. text)
        end
    end

    -- Lines the module says on its own (not in answer to a command); the
    -- player can switch them off with /mtl party notices off.
    local function Notice(text)
        if DB.party.notices then
            Print(text)
        end
    end

    -- Newer clients hide some chat values while addon chat is restricted;
    -- touching one raises an error, so check before using any.
    local function IsSecret(value)
        return issecretvalue ~= nil and issecretvalue(value) or false
    end

    local function ValidGuid(guid)
        return type(guid) == "string" and #guid >= 6 and #guid <= 48 and not guid:find("[^%w%-]")
    end

    -- Names are for display only; strip anything that could break a message.
    local function CleanName(text)
        text = tostring(text or "?"):gsub("[:|%c]", "")
        text = text:sub(1, 30)

        if text == "" then
            text = "?"
        end

        return text
    end

    local function GetMyGuid()
        if not myGuid then
            local guid = UnitGUID("player")

            if ValidGuid(guid) then
                myGuid = guid
            end
        end

        return myGuid
    end

    local function GetMyDisplay()
        local name, realm = UnitName("player")

        if type(realm) == "string" and realm ~= "" then
            name = tostring(name) .. "-" .. realm
        end

        return CleanName(name)
    end

    local function RandomBetween(low, high)
        return low + math.random() * (high - low)
    end

    local function N(value)
        return tostring(floor(tonumber(value) or 0))
    end

    -- Parse a numeric field; empty or invalid fields become nil.
    local function ToNumber(text, low, high)
        if text == nil or text == "" then
            return nil
        end

        local value = tonumber(text)

        if not value or value ~= value or value < low or value > high then
            return nil
        end

        return floor(value)
    end

    local function BuildFlags()
        local share = DB.party.share

        return (share.xp and FLAG_XP or 0)
            + (share.kills and FLAG_KILLS or 0)
            + (share.gold and FLAG_GOLD or 0)
            + (share.session and FLAG_SESSION or 0)
    end

    local function FlagText(flags)
        local parts = {}

        if bit.band(flags, FLAG_XP) ~= 0 then parts[#parts + 1] = "xp" end
        if bit.band(flags, FLAG_KILLS) ~= 0 then parts[#parts + 1] = "kills" end
        if bit.band(flags, FLAG_GOLD) ~= 0 then parts[#parts + 1] = "gold" end
        if bit.band(flags, FLAG_SESSION) ~= 0 then parts[#parts + 1] = "session" end

        if #parts == 0 then
            return "nothing"
        end

        return table.concat(parts, ", ")
    end

    local function BuildHello(isReply)
        local guid = GetMyGuid()

        if not guid then
            return nil
        end

        return string.format("H:%s:%d:%d:%d:%s:%s", guid, PROTO, BuildFlags(), isReply and 1 or 0,
            ADDON_VERSION, GetMyDisplay())
    end


    --------------------------------------------------
    -- SENDING (throttled queue)
    --------------------------------------------------

    -- Normal parties only for now: raids are ignored.
    local function GetChatType()

        if IsInRaid() then
            return nil
        end

        if LE_PARTY_CATEGORY_INSTANCE and IsInGroup(LE_PARTY_CATEGORY_INSTANCE) then
            return "INSTANCE_CHAT"
        end

        if IsInGroup() then
            return "PARTY"
        end

        return nil

    end

    -- Returns "ok", "throttled", "locked", "nogroup" or "refused".
    -- Codes: 0 ok, 3 / 8 throttled, 5 not in a group, 11 addon chat locked.
    -- Anything else is a refusal (for example some restricted accounts).
    local function TrySend(text)

        local chatType = GetChatType()

        if not chatType or not sendFn then
            return "nogroup"
        end

        lastCode = nil

        -- Some clients return a boolean, newer ones a result code, and an
        -- older wrapper puts the code second; accept all of them.
        local ok, first, second = pcall(sendFn, PREFIX, text, chatType)

        if not ok then
            lastCode = "error"
            return "refused"
        end

        local result = second
        if result == nil then
            result = first
        end

        if result == nil or result == true or result == 0 then
            return "ok"
        end

        lastCode = result

        if result == false or result == 3 or result == 8 then
            return "throttled"
        end

        if result == 11 then
            return "locked"
        end

        if result == 5 then
            return "nogroup"
        end

        return "refused"

    end

    -- Messages with the same key replace each other, so the queue can never
    -- hold more than one pending hello, reply, update or keepalive.
    local function Enqueue(text, key)

        for i = 1, #queue do
            if queue[i].key == key then
                queue[i].text = text
                return
            end
        end

        if #queue >= MAX_QUEUE then
            stats.dropped = stats.dropped + 1
            return
        end

        queue[#queue + 1] = { text = text, key = key, tries = 0 }

    end

    -- Used for the goodbye, which must not wait in the queue.
    local function SendNow(text)

        if TrySend(text) == "ok" then
            stats.sent = stats.sent + 1
            Dbg("-> %s", text)
        end

    end

    local function SendGoodbye()
        local guid = GetMyGuid()

        if guid then
            SendNow("B:" .. guid)
        end
    end

    -- True while the game says addon chat is locked (newer clients lock it
    -- during some encounters and matches).
    local function IsLocked(now)

        if chatLockAt and now - chatLockAt < 15 then
            return true
        end

        if C_ChatInfo and C_ChatInfo.InChatMessagingLockdown then
            local ok, locked = pcall(C_ChatInfo.InChatMessagingLockdown)

            if ok and locked == true then
                return true
            end
        end

        return false

    end

    -- The game told us we're sending too fast: wait 1s, 2s, 4s ... up to 30s.
    -- The queued message is kept (a newer one of the same kind replaces it).
    local function NoteThrottle(now)

        stats.throttled = stats.throttled + 1
        backoff = backoff > 0 and min(backoff * 2, MAX_BACKOFF) or 1
        holdUntil = max(holdUntil, now + backoff)
        lastResult = "throttled by the game"

        Dbg("throttled; waiting %ds", backoff)

    end

    local function ProcessQueue(now)

        if #queue == 0 or now < nextSendAt or now < holdUntil then
            return
        end

        if IsLocked(now) then
            holdUntil = now + 5
            lastResult = "addon chat is locked right now"
            return
        end

        local entry = queue[1]
        local status = TrySend(entry.text)

        lastSentAt = now

        if status == "ok" then

            table.remove(queue, 1)
            stats.sent = stats.sent + 1
            nextSendAt = now + SEND_INTERVAL
            backoff = 0
            lastResult = "ok"
            Dbg("-> %s", entry.text)

        elseif status == "throttled" then

            NoteThrottle(now)

        elseif status == "locked" then

            holdUntil = now + LOCKDOWN_HOLD
            lastResult = "addon chat is locked right now"
            Dbg("addon chat locked; waiting %ds", LOCKDOWN_HOLD)

        elseif status == "nogroup" then

            table.remove(queue, 1)
            stats.dropped = stats.dropped + 1
            lastResult = "not in a group"

        else

            table.remove(queue, 1)
            stats.refused = stats.refused + 1
            lastResult = "refused by the game"
            Dbg("refused by the game (code %s)", tostring(lastCode))

        end

    end


    --------------------------------------------------
    -- SAMPLES AND RATES (receiver side)
    --------------------------------------------------
    -- Each record keeps a short list of { t, x, k, g } samples (xp total,
    -- kills, gold earned). A rate is the change across the most recent
    -- 15 minutes of samples, so everyone is measured over the same window and
    -- a member only counts from the moment we first heard from them.

    local function PushSample(rec, now, x, k, g)

        if x == nil and k == nil and g == nil then
            return
        end

        local s = rec.samples
        s[#s + 1] = { t = now, x = x, k = k, g = g }

        local cutoff = now - RATE_WINDOW

        while #s > 2 and s[2].t <= cutoff do
            table.remove(s, 1)
        end

        while #s > MAX_SAMPLES do
            table.remove(s, 1)
        end

    end

    -- field is "x", "k" or "g". Returns units per hour, or nil while history
    -- is still building.
    local function WindowRate(rec, field)

        local s = rec.samples
        local last

        for i = #s, 1, -1 do
            if s[i][field] ~= nil then
                last = s[i]
                break
            end
        end

        if not last then
            return nil
        end

        local cutoff = last.t - RATE_WINDOW
        local base

        for i = 1, #s do

            local entry = s[i]

            if entry ~= last and entry[field] ~= nil then

                if entry.t <= cutoff then
                    base = entry
                else
                    if not base then
                        base = entry
                    end
                    break
                end

            end

        end

        if not base or last.t - base.t < MIN_RATE_SPAN then
            return nil
        end

        local delta = last[field] - base[field]

        if delta < 0 then
            return nil
        end

        return delta / (last.t - base.t) * 3600

    end

    local function PushSelfSample(now)

        if selfRec.sid ~= snap.sid or selfRec.gid ~= snap.gid then
            wipe(selfRec.samples)
            selfRec.sid, selfRec.gid = snap.sid, snap.gid
        end

        PushSample(selfRec, now, snap.xpTotal, snap.kills, snap.gold)

    end


    --------------------------------------------------
    -- BUILDING AND QUEUEING UPDATES (privacy is enforced here)
    --------------------------------------------------

    -- Returns a "stable" string (used for change detection; excludes the
    -- ever-changing session/idle seconds) and the full payload. A category the
    -- player has not enabled is never put into the message at all.
    local function BuildUpdate()

        GetPartySnapshot(snap)

        local share = DB.party.share
        local level = snap.level

        if levelOverride then
            if level >= levelOverride then
                levelOverride = nil
            else
                level = levelOverride
            end
        end

        local lvl, xp, xpMax, xpTotal = "", "", "", ""
        local kills, goldValue, sess, idle = "", "", "", ""
        local mobs = ""

        if share.xp then
            lvl, xp, xpMax, xpTotal = N(level), N(snap.xp), N(snap.xpMax), N(snap.xpTotal)

            if snap.mobs then
                mobs = N(snap.mobs)
            end
        end

        if share.kills then
            kills = N(snap.kills)
        end

        if share.gold then
            goldValue = N(snap.gold)
        end

        if share.session then
            sess, idle = N(snap.sessionSeconds), N(snap.idleSeconds)
        end

        local stable = table.concat({ N(snap.sid), N(snap.gid), lvl, xp, xpMax, xpTotal, kills, goldValue }, ":")

        return stable .. ":" .. mobs, stable .. ":" .. sess .. ":" .. idle .. ":" .. mobs

    end

    local function HasPeers()

        for _, member in pairs(members) do
            if member.compatible then
                return true
            end
        end

        return false

    end

    -- Sends a full update when something changed (or when forced); otherwise
    -- just a tiny keepalive.
    local function QueueUpdate(force)

        local guid = GetMyGuid()

        if not guid then
            return
        end

        local now = GetTime()
        local stable, payload = BuildUpdate()

        PushSelfSample(now)

        lastUpdateAt = now
        keepSeq = keepSeq + 1

        if force or stable ~= lastChangeKey then
            lastChangeKey = stable
            Enqueue("U:" .. guid .. ":" .. keepSeq .. ":" .. payload, "U")
        else
            Enqueue("K:" .. guid .. ":" .. keepSeq, "K")
        end

    end

    local function ScheduleUpdate(delay)

        local at = GetTime() + delay

        if not updateDue or at < updateDue then
            updateDue = at
        end

    end


    --------------------------------------------------
    -- PERIODIC TICK (only runs while in a party)
    --------------------------------------------------

    local tickElapsed = 0

    local function OnTick(self, elapsed)

        tickElapsed = tickElapsed + elapsed

        if tickElapsed < TICK then
            return
        end

        tickElapsed = 0

        local now = GetTime()

        if helloAt and now >= helloAt then
            helloAt = nil
            lastHelloAt = now
            local hello = BuildHello(false)

            if hello then
                Enqueue(hello, "H")
                Dbg("hello queued")
            end
        end

        if replyAt and now >= replyAt then
            replyAt = nil
            local reply = BuildHello(true)

            if reply then
                Enqueue(reply, "HR")
            end
        end

        -- Periodic update (also the heartbeat). Nothing is sent unless at
        -- least one compatible peer is known.
        if now >= nextKeepalive then
            nextKeepalive = now + KEEPALIVE_INTERVAL

            if HasPeers() then
                QueueUpdate(false)
            end
        end

        -- Immediate update (level-up, new peer, sharing change), rate limited.
        if updateDue and now >= updateDue then

            if not HasPeers() then
                updateDue = nil
            elseif now - lastUpdateAt >= UPDATE_MIN_GAP then
                updateDue = nil
                QueueUpdate(true)
            else
                updateDue = lastUpdateAt + UPDATE_MIN_GAP
            end

        end

        -- Discovery: if the party has more members than peers we know about,
        -- re-introduce ourselves now and then (with backoff). This recovers
        -- from reloads and missed hellos; a member without the addon costs
        -- only a rare tiny message.
        if now >= nextDiscovery then
            nextDiscovery = now + discoveryInterval

            local known = 0

            for _ in pairs(members) do
                known = known + 1
            end

            if GetNumSubgroupMembers() > known and not helloAt then
                helloAt = now + RandomBetween(REPLY_DELAY_MIN, REPLY_DELAY_MAX)
                discoveryInterval = min(discoveryInterval * 2, DISCOVERY_MAX)
            end
        end

        ProcessQueue(now)

    end


    --------------------------------------------------
    -- ROSTER AND ACTIVATION
    --------------------------------------------------

    local function ScanRoster()

        wipe(roster)
        wipe(rosterNames)

        if not IsInGroup() or IsInRaid() then
            return
        end

        for i = 1, GetNumSubgroupMembers() do

            local unit = "party" .. i

            if UnitExists(unit) then
                local guid = UnitGUID(unit)

                if ValidGuid(guid) then
                    local name = UnitName(unit)

                    roster[guid] = unit
                    rosterNames[guid] = (name and name ~= UNKNOWNOBJECT) and name or "?"
                end
            end

        end

    end

    local function Activate()

        if active then
            return
        end

        active = true
        sentSince = GetTime()
        stats.sent, stats.received, stats.ignored = 0, 0, 0
        stats.throttled, stats.dropped, stats.refused = 0, 0, 0
        wipe(strangers)

        holdUntil, backoff = 0, 0
        Dbg("party module active (v%s)", ADDON_VERSION)

        nextKeepalive = GetTime() + KEEPALIVE_INTERVAL + RandomBetween(0, 5)
        discoveryInterval = DISCOVERY_MIN
        nextDiscovery = GetTime() + DISCOVERY_MIN
        tickElapsed = 0

        lastChangeKey = nil
        wipe(selfRec.samples)
        selfRec.sid, selfRec.gid = nil, nil

        partyFrame:SetScript("OnUpdate", OnTick)

    end

    local function Deactivate()

        partyFrame:SetScript("OnUpdate", nil)

        active = false
        helloAt, replyAt, updateDue = nil, nil, nil

        wipe(queue)
        wipe(members)
        wipe(roster)
        wipe(rosterNames)
        wipe(prevRoster)
        wipe(heardRate)

    end

    local function OnGroupChanged()

        if not DB.party.enabled or not IsInGroup() or IsInRaid() then
            Deactivate()
            return
        end

        wipe(prevRoster)

        for name in pairs(roster) do
            prevRoster[name] = true
        end

        ScanRoster()

        local newcomer = false

        for name in pairs(roster) do
            if not prevRoster[name] then
                newcomer = true
            end
        end

        -- Forget members who are not on the roster AND have gone quiet. A member
        -- who is still sending is in the party, even if their name hasn't
        -- resolved in the roster yet.
        local now = GetTime()

        for name, member in pairs(members) do
            if not roster[name] and now - member.lastSeen > STALE_AFTER then
                Dbg("forgot %s (not in party and silent)", name)
                members[name] = nil
            end
        end

        local wasActive = active

        Dbg("group changed: %d on roster, %d known addon users", (function()
            local n = 0
            for _ in pairs(roster) do n = n + 1 end
            return n
        end)(), (function()
            local n = 0
            for _ in pairs(members) do n = n + 1 end
            return n
        end)())

        Activate()

        -- Introduce ourselves when someone new appears, and always on the first
        -- activation of this session (login, reload or joining a party), even
        -- if member names haven't loaded yet.
        if (newcomer or not wasActive) and not helloAt then
            helloAt = GetTime() + RandomBetween(HELLO_DELAY_MIN, HELLO_DELAY_MAX)
        end

        if newcomer then
            discoveryInterval = DISCOVERY_MIN
            nextDiscovery = GetTime() + DISCOVERY_MIN
        end

    end


    --------------------------------------------------
    -- RECEIVING
    --------------------------------------------------

    -- A peer we never heard a hello from (for example after our reload):
    -- introduce ourselves so they answer.
    local function MaybeIntroduce(now)
        if not helloAt and now - lastHelloAt > 20 then
            helloAt = now + RandomBetween(REPLY_DELAY_MIN, REPLY_DELAY_MAX)
        end
    end

    local function OnHello(guid, a, b, c, d, e, now, sender)

        local proto = tonumber(a)
        local flags = tonumber(b)

        if not proto or not flags
            or proto < 1 or proto ~= math.floor(proto)
            or flags < 0 or flags > 15 or flags ~= math.floor(flags) then
            stats.ignored = stats.ignored + 1
            Dbg("ignored malformed hello from %s", tostring(sender))
            return
        end

        local display = CleanName((e ~= nil and e ~= "") and e or sender)

        local version = tostring(d or "?"):gsub("[^%w%.%-]", ""):sub(1, 12)

        if version == "" then
            version = "?"
        end

        local isReply = (c == "1")
        local member = members[guid]
        local isNew = member == nil

        if isNew then
            member = { name = display, firstSeen = now, lastSeq = 0, samples = {} }
            members[guid] = member
            Dbg("added %s (%s)", display, guid)
        end

        member.name = display
        member.sender = sender

        member.proto = proto
        member.version = version
        member.lastSeen = now
        member.compatible = (proto == PROTO)

        -- If they stopped sharing a category, forget what they sent for it.
        if member.flags and member.flags ~= flags then
            if bit.band(flags, FLAG_XP) == 0 then
                member.level, member.xp, member.xpMax, member.xpTotal = nil, nil, nil, nil
            end

            if bit.band(flags, FLAG_KILLS) == 0 then
                member.kills = nil
            end

            if bit.band(flags, FLAG_GOLD) == 0 then
                member.gold = nil
            end

            if bit.band(flags, FLAG_SESSION) == 0 then
                member.sess, member.idle = nil, nil
            end
        end

        member.flags = flags

        if isNew then
            discoveryInterval = DISCOVERY_MIN
            nextDiscovery = now + DISCOVERY_MIN

            if member.compatible then
                Notice(display .. " is using Pulse Check (v" .. version .. ").")
            else
                Notice(display .. " has an incompatible Pulse Check version (protocol "
                    .. proto .. ", yours is " .. PROTO .. "). Party features are unavailable with them.")
            end
        end

        -- Answer a first hello once (staggered). Replies are never answered,
        -- so two clients can't ping-pong.
        if not isReply and not replyAt then
            replyAt = now + RandomBetween(REPLY_DELAY_MIN, REPLY_DELAY_MAX)
        end

        -- Let the newcomer see our statistics soon.
        if member.compatible then
            ScheduleUpdate(RandomBetween(1, 4))
        end

    end

    local function OnStatsUpdate(guid, parts, now)

        local member = members[guid]

        if not member or not member.compatible then
            MaybeIntroduce(now)
            return
        end

        local sid = ToNumber(parts[4], 0, 2147483647)
        local gid = ToNumber(parts[5], 0, 2147483647)

        if not sid or not gid then
            stats.ignored = stats.ignored + 1
            Dbg("ignored malformed update from %s", member.name or guid)
            return
        end

        member.lastSeen = now
        member.lastSeq = ToNumber(parts[3], 0, 2147483647) or member.lastSeq
        member.updatedAt = now

        -- The sender reset their session: restart their baselines.
        if member.sid ~= sid or member.gid ~= gid then
            wipe(member.samples)
            member.sid, member.gid = sid, gid
        end

        local flags = member.flags or 0

        local level = ToNumber(parts[6], 1, 200)

        if level and member.level and level > member.level then
            member.levelUpAt = now
        end

        member.level = level
        member.xp = ToNumber(parts[7], 0, 1000000000000)
        member.xpMax = ToNumber(parts[8], 0, 1000000000000)
        member.xpTotal = ToNumber(parts[9], 0, 1000000000000)
        member.kills = ToNumber(parts[10], 0, 1000000000000)
        member.gold = ToNumber(parts[11], 0, 1000000000000)
        member.sess = ToNumber(parts[12], 0, 1000000000)
        member.idle = ToNumber(parts[13], 0, 1000000000)
        member.mobs = ToNumber(parts[14], 0, 1000000000)    -- absent from older versions

        PushSample(member, now, member.xpTotal, member.kills, member.gold)

    end

    local function OnAddonMessage(prefix, message, channel, sender)

        -- Hidden ("secret") values can't be compared or measured: skip them.
        if IsSecret(prefix) or IsSecret(message) or IsSecret(channel) or IsSecret(sender) then
            return
        end

        if prefix ~= PREFIX or not active then
            return
        end

        if type(message) ~= "string" or type(sender) ~= "string" or #message > 255 then
            return
        end

        if channel ~= "PARTY" and channel ~= "INSTANCE_CHAT" then
            return
        end

        local kind, guid, a, b, c, d, e = strsplit(":", message)

        if not ValidGuid(guid) then
            stats.ignored = stats.ignored + 1
            Dbg("ignored message without a valid id from %s: %s", sender, message)
            return
        end

        -- Our own messages come back to us: recognise them by GUID, not name.
        if guid == GetMyGuid() then
            return
        end

        -- A buggy or hostile peer can't make us do unlimited work: each
        -- sender gets RATE_LIMIT_PER_MIN messages a minute (normal is a few).
        local now = GetTime()
        local rate = heardRate[guid]

        if not rate then
            rate = { start = now, count = 0 }
            heardRate[guid] = rate
        elseif now - rate.start >= 60 then
            rate.start, rate.count = now, 0
        end

        rate.count = rate.count + 1

        if rate.count > RATE_LIMIT_PER_MIN then
            if rate.count == RATE_LIMIT_PER_MIN + 1 then
                Dbg("rate limit: ignoring further messages from %s this minute", sender)
            end

            stats.ignored = stats.ignored + 1
            return
        end

        stats.received = stats.received + 1
        Dbg("<- %s: %s", sender, message)

        if next(roster) and not roster[guid] then
            strangers[guid] = CleanName(sender)
        end

        if kind == "H" then

            OnHello(guid, a, b, c, d, e, now, sender)

        elseif kind == "U" then

            OnStatsUpdate(guid, { strsplit(":", message) }, now)

        elseif kind == "K" then

            local member = members[guid]

            if member then
                member.lastSeen = now
                member.lastSeq = tonumber(a) or member.lastSeq
            else
                MaybeIntroduce(now)
            end

        elseif kind == "B" then

            if members[guid] then
                Dbg("%s said goodbye", members[guid].name or guid)
            end

            members[guid] = nil

        else

            stats.ignored = stats.ignored + 1
            Dbg("ignored unknown message from %s", sender)

        end

    end


    --------------------------------------------------
    -- STATUS / SLASH SUBCOMMANDS
    --------------------------------------------------

    local function MemberStatus(name, unit)

        local member = members[name]

        if unit and UnitIsConnected and not UnitIsConnected(unit) then
            return "offline"
        end

        if not member then
            return "no addon"
        end

        if not member.compatible then
            return "incompatible"
        end

        if GetTime() - member.lastSeen > STALE_AFTER then
            return "stale"
        end

        return "active"

    end

    local function ShownName(guid)
        return rosterNames[guid] or (members[guid] and members[guid].name) or guid
    end

    -- One readable line of statistics. Rates are nil while history builds.
    local function Details(level, xp, xpMax, xpRate, killRate, goldRate, idle, buildingXP, mobs)

        local parts = {}

        if level then
            local text = "Lv " .. level

            if xp and xpMax and xpMax > 0 then
                text = text .. string.format(" (%d%%, %s to go)", floor(xp / xpMax * 100), FormatNumber(max(0, xpMax - xp)))
            end

            parts[#parts + 1] = text
        end

        if mobs then
            parts[#parts + 1] = FormatNumber(mobs) .. " mobs to level"
        end

        if xpRate then
            parts[#parts + 1] = FormatNumber(xpRate) .. " XP/hr"

            if xp and xpMax and xpRate > 0 then
                parts[#parts + 1] = FormatDuration(max(0, xpMax - xp) / xpRate * 3600) .. " to level"
            end
        elseif buildingXP then
            parts[#parts + 1] = "XP/hr: building history"
        end

        if killRate then
            parts[#parts + 1] = string.format("%.0f kills/hr", killRate)
        end

        if goldRate then
            parts[#parts + 1] = FormatGold(goldRate) .. "/hr"
        end

        if idle then
            parts[#parts + 1] = "idle " .. FormatDuration(idle)
        end

        if #parts == 0 then
            return "no statistics shared"
        end

        return table.concat(parts, ", ")

    end

    local function PrintShare()
        Print("You share: " .. FlagText(BuildFlags()))
    end

    local function PrintStatus()

        Print("Party features: " .. (DB.party.enabled and "enabled" or "disabled")
            .. " (protocol " .. PROTO .. ", v" .. ADDON_VERSION .. ")")
        PrintShare()

        if not DB.party.enabled then
            return
        end

        if IsInRaid() then
            Print("In a raid - party features only support normal parties.")
            return
        end

        if not IsInGroup() then
            Print("Not in a party.")
            return
        end

        ScanRoster()

        local now = GetTime()
        local totalX, countX, totalK, countK, totalG, countG = 0, 0, 0, 0, 0, 0

        local function AddTotals(xpRate, killRate, goldRate)
            if xpRate then totalX = totalX + xpRate; countX = countX + 1 end
            if killRate then totalK = totalK + killRate; countK = countK + 1 end
            if goldRate then totalG = totalG + goldRate; countG = countG + 1 end
        end

        -- Yourself.
        GetPartySnapshot(snap)

        local myX, myK, myG = WindowRate(selfRec, "x"), WindowRate(selfRec, "k"), WindowRate(selfRec, "g")

        Print("You: " .. Details(
            snap.level, snap.xp, snap.xpMax, myX, myK, myG,
            snap.idleSeconds, myX == nil and HasPeers(), snap.mobs
        ))

        AddTotals(myX, myK, myG)

        -- Other members.
        -- Everyone on the roster, plus anyone we have heard from who isn't
        -- matched to it (so a name mismatch can't hide a working peer).
        local ids, listed = {}, {}

        for guid in pairs(roster) do
            ids[#ids + 1] = guid
            listed[guid] = true
        end

        for guid in pairs(members) do
            if not listed[guid] then
                ids[#ids + 1] = guid
            end
        end

        table.sort(ids, function(x, y)
            return ShownName(x) < ShownName(y)
        end)

        if #ids == 0 then
            Print("No other party members found yet.")
        end

        for _, guid in ipairs(ids) do

            local member = members[guid]
            local status = MemberStatus(guid, roster[guid])
            local shown = ShownName(guid)
            local line = shown .. (roster[guid] and "" or " (not matched to your party list)") .. ": " .. status

            if member then
                line = line .. " - v" .. (member.version or "?")
                    .. ", shares " .. FlagText(member.flags or 0)

                if member.lastSeen then
                    line = line .. ", heard " .. floor(now - member.lastSeen) .. "s ago"
                end
            end

            Print(line)

            if member and status == "active" and member.compatible then

                local xr, kr, gr = WindowRate(member, "x"), WindowRate(member, "k"), WindowRate(member, "g")
                local idle = member.idle and (member.idle + (now - (member.updatedAt or now))) or nil

                Print("    " .. Details(
                    member.level, member.xp, member.xpMax, xr, kr, gr, idle,
                    member.xpTotal ~= nil and xr == nil, member.mobs
                ))

                AddTotals(xr, kr, gr)

            end

        end

        if countX > 0 then
            Print(string.format("Party XP/hr: %s total, %s average (%d reporting)",
                FormatNumber(totalX), FormatNumber(totalX / countX), countX))
        end

        if countK > 0 then
            Print(string.format("Party kills/hr: %.0f total (%d reporting)", totalK, countK))
        end

        if countG > 0 then
            Print(string.format("Party gold/hr: %s total (%d reporting)", FormatGold(totalG), countG))
        end

        local minutes = max((now - sentSince) / 60, 1 / 60)

        Print(string.format(
            "Messages: %d sent (%.1f/min), %d received, %d ignored, %d throttled, %d refused, %d dropped, %d queued",
            stats.sent, stats.sent / minutes, stats.received, stats.ignored,
            stats.throttled, stats.refused, stats.dropped, #queue
        ))

        local waiting = holdUntil - now
        local lastLine = "Last send: " .. lastResult

        if lastCode ~= nil then
            lastLine = lastLine .. " (code " .. tostring(lastCode) .. ")"
        end

        if waiting > 0 then
            lastLine = lastLine .. ", waiting " .. floor(waiting) .. "s"
        end

        Print(lastLine)

        if stats.refused > 0 then
            Print("The game refused some messages. Trial and some restricted accounts cannot send addon messages.")
        end

        if next(strangers) then
            local heard = {}

            for _, name in pairs(strangers) do
                heard[#heard + 1] = name
            end

            table.sort(heard)
            Print("Heard from names not in your party list: " .. table.concat(heard, ", "))
        end

    end

    --------------------------------------------------
    -- DIAGNOSTIC REPORT AND COPYABLE LOG WINDOW
    --------------------------------------------------

    -- Everything needed to diagnose a problem in one block of text: how this
    -- client names and identifies characters, who we know about, the
    -- counters, and the recent event log.
    local function BuildReport()

        local lines = {}

        local function Add(text)
            lines[#lines + 1] = text
        end

        local now = GetTime()

        Add("Pulse Check party report - addon v" .. ADDON_VERSION .. ", protocol " .. PROTO)
        Add("Local time: " .. date("%Y-%m-%d %H:%M:%S"))
        Add("")

        local name1, name2 = UnitName("player")

        Add("You: UnitName=" .. tostring(name1) .. " / " .. tostring(name2)
            .. "; GetUnitName=" .. tostring(GetUnitName and GetUnitName("player", true))
            .. "; GUID=" .. tostring(UnitGUID("player"))
            .. "; sending as: " .. GetMyDisplay())

        Add("Group: " .. (IsInRaid() and "raid" or (IsInGroup() and "party" or "none"))
            .. "; chat type: " .. tostring(GetChatType())
            .. "; party features: " .. (DB.party.enabled and "enabled" or "disabled")
            .. "; active: " .. tostring(active))

        Add("Party units:")

        local anyUnit = false

        for i = 1, 4 do
            local unit = "party" .. i

            if UnitExists(unit) then
                anyUnit = true

                local a, b = UnitName(unit)

                Add("  " .. unit .. ": UnitName=" .. tostring(a) .. " / " .. tostring(b)
                    .. "; GUID=" .. tostring(UnitGUID(unit))
                    .. "; connected=" .. tostring(UnitIsConnected(unit)))
            end
        end

        if not anyUnit then
            Add("  (none)")
        end

        Add("Known addon users:")

        local anyMember = false

        for guid, member in pairs(members) do
            anyMember = true

            Add(string.format("  %s guid=%s sender=%s version=%s protocol=%s compatible=%s shares=%s"
                .. " heard %ds ago, last seq %s, on roster=%s",
                tostring(member.name), guid, tostring(member.sender), tostring(member.version),
                tostring(member.proto), tostring(member.compatible), FlagText(member.flags or 0),
                floor(now - (member.lastSeen or now)), tostring(member.lastSeq), tostring(roster[guid] ~= nil)))
        end

        if not anyMember then
            Add("  (none)")
        end

        for guid, name in pairs(strangers) do
            Add("Heard from an id that is not on your party list: " .. name .. " (" .. guid .. ")")
        end

        Add("")
        Add("Settings: share=" .. FlagText(BuildFlags()) .. "; debug=" .. tostring(DB.party.debug)
            .. "; notices=" .. tostring(DB.party.notices))

        Add(string.format("Messages: %d sent, %d received, %d ignored, %d throttled, %d refused, %d dropped, %d queued",
            stats.sent, stats.received, stats.ignored, stats.throttled, stats.refused, stats.dropped, #queue))

        Add("Last send: " .. lastResult .. (lastCode ~= nil and (" (code " .. tostring(lastCode) .. ")") or "")
            .. (holdUntil > now and (", waiting " .. floor(holdUntil - now) .. "s") or ""))

        Add("")
        Add("Event log (oldest first):")

        if #logLines == 0 then
            Add("  (empty)")
        end

        for _, line in ipairs(logLines) do
            Add("  " .. line)
        end

        -- A pipe character is an escape code in some text boxes.
        return (table.concat(lines, "\n"):gsub("|", "/"))

    end

    local logFrame

    local function CreateLogFrame()

        local frame = CreateFrame("Frame", "PulseCheckPartyLog", UIParent)

        frame:SetSize(640, 420)
        frame:SetPoint("CENTER", UIParent, "CENTER", 0, 0)
        frame:SetFrameStrata("DIALOG")
        frame:SetClampedToScreen(true)
        frame:EnableMouse(true)
        frame:SetMovable(true)
        frame:RegisterForDrag("LeftButton")
        frame:SetScript("OnDragStart", frame.StartMoving)
        frame:SetScript("OnDragStop", frame.StopMovingOrSizing)

        local background = frame:CreateTexture(nil, "BACKGROUND")
        background:SetAllPoints()
        background:SetColorTexture(0.04, 0.04, 0.05, 0.98)

        local title = frame:CreateFontString(nil, "OVERLAY", "GameFontNormalLarge")
        title:SetPoint("TOP", 0, -14)
        title:SetText("Pulse Check - Party Report")
        title:SetTextColor(0.4, 0.85, 1)

        local hint = frame:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        hint:SetPoint("TOP", title, "BOTTOM", 0, -6)
        hint:SetText("Click in the text, press Ctrl+A to select all, then Ctrl+C to copy.")

        local close = CreateFrame("Button", nil, frame, "UIPanelCloseButton")
        close:SetPoint("TOPRIGHT", -3, -3)

        local scroll = CreateFrame("ScrollFrame", "PulseCheckPartyLogScroll", frame, "UIPanelScrollFrameTemplate")
        scroll:SetPoint("TOPLEFT", frame, "TOPLEFT", 14, -56)
        scroll:SetPoint("BOTTOMRIGHT", frame, "BOTTOMRIGHT", -34, 44)

        local edit = CreateFrame("EditBox", nil, scroll)
        edit:SetMultiLine(true)
        edit:SetAutoFocus(false)
        edit:SetFontObject(ChatFontNormal)
        edit:SetWidth(580)
        edit:SetHeight(300)
        edit:SetScript("OnEscapePressed", function(self)
            self:ClearFocus()
        end)

        scroll:SetScrollChild(edit)

        local function Refresh()

            local text = BuildReport()
            local lineCount = select(2, text:gsub("\n", "\n")) + 1

            edit:SetText(text)

            -- Room for every line, allowing for long lines that wrap.
            edit:SetHeight(max(300, (lineCount + floor(#text / 60)) * 16 + 40))
            scroll:UpdateScrollChildRect()

            edit:SetFocus()
            edit:HighlightText()

        end

        local refreshButton = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
        refreshButton:SetSize(100, 24)
        refreshButton:SetPoint("BOTTOMLEFT", frame, "BOTTOMLEFT", 16, 12)
        refreshButton:SetText("Refresh")
        refreshButton:SetScript("OnClick", Refresh)

        local selectButton = CreateFrame("Button", nil, frame, "UIPanelButtonTemplate")
        selectButton:SetSize(100, 24)
        selectButton:SetPoint("LEFT", refreshButton, "RIGHT", 10, 0)
        selectButton:SetText("Select all")
        selectButton:SetScript("OnClick", function()
            edit:SetFocus()
            edit:HighlightText()
        end)

        frame.Refresh = Refresh

        -- Escape closes the window.
        tinsert(UISpecialFrames, "PulseCheckPartyLog")

        return frame

    end

    local function ShowLogWindow()

        local ok = pcall(function()
            if not logFrame then
                logFrame = CreateLogFrame()
            end

            logFrame:Show()
            logFrame.Refresh()
        end)

        if not ok then
            -- Fall back to chat so the information is never lost.
            Print("Could not open the report window; printing it to chat instead.")

            for line in BuildReport():gmatch("[^\n]+") do
                print("|cff888888" .. line .. "|r")
            end
        end

    end

    local shareCategories = { xp = true, kills = true, gold = true, session = true }

    local function ShareCommand(rest)

        local category, state = rest:match("^(%S+)%s+(%S+)$")
        local value

        if state == "on" then
            value = true
        elseif state == "off" then
            value = false
        end

        if not category or value == nil or (category ~= "all" and not shareCategories[category]) then

            PrintShare()
            Print("Change with: /mtl party share <xp|kills|gold|session|all> <on|off>")
            return

        end

        if category == "all" then
            for key in pairs(shareCategories) do
                DB.party.share[key] = value
            end
        else
            DB.party.share[category] = value
        end

        PrintShare()

        -- Tell the party about the new permissions and resend right away;
        -- anything switched off is no longer put into outgoing messages.
        lastChangeKey = nil

        if active then
            if not helloAt then
                helloAt = GetTime() + 0.5
            end

            ScheduleUpdate(1.5)
        end

    end

    -- One entry per person for the Party tab, soonest level-up first.
    function PartyView.Collect()

        ScanRoster()
        GetPartySnapshot(snap)

        local now = GetTime()
        local list, totalRate, reporting = {}, 0, 0

        local function Add(name, note, mobs, xp, xpMax, rate)
            local seconds

            if rate and rate > 0 and xp and xpMax then
                seconds = max(0, xpMax - xp) / rate * 3600
            end

            if rate then
                totalRate, reporting = totalRate + rate, reporting + 1
            end

            list[#list + 1] = { name = name, note = note, mobs = mobs, seconds = seconds }
        end

        Add(UnitName("player") or "You", nil, snap.mobs, snap.xp, snap.xpMax, WindowRate(selfRec, "x"))

        for guid, unit in pairs(roster) do

            local member = members[guid]
            local status = MemberStatus(guid, unit)

            if status ~= "active" then
                Add(ShownName(guid), status)
            elseif member.xpTotal == nil then
                Add(ShownName(guid), "XP not shared")
            else
                Add(ShownName(guid), nil, member.mobs, member.xp, member.xpMax, WindowRate(member, "x"))
            end

        end

        table.sort(list, function(a, b)
            if (a.note == nil) ~= (b.note == nil) then return a.note == nil end
            if (a.seconds or math.huge) ~= (b.seconds or math.huge) then
                return (a.seconds or math.huge) < (b.seconds or math.huge)
            end
            if (a.mobs or math.huge) ~= (b.mobs or math.huge) then
                return (a.mobs or math.huge) < (b.mobs or math.huge)
            end
            return a.name < b.name
        end)

        local footer = "Group XP/hr: collecting"

        if reporting > 0 then
            footer = string.format("Group XP/hr: %s (%d of %d)", FormatNumber(totalRate), reporting, #list)
        end

        return list, footer

    end

    function PartyCommand(argument)

        local command, rest = (argument or ""):match("^(%S*)%s*(.-)%s*$")

        if command == "" or command == "status" then

            PrintStatus()

        elseif command == "on" then

            DB.party.enabled = true
            OnGroupChanged()

            Print("Party features enabled.")

        elseif command == "off" then

            if active then
                SendGoodbye()
            end

            DB.party.enabled = false
            Deactivate()

            Print("Party features disabled. Nothing will be sent.")

        elseif command == "share" then

            ShareCommand(rest)

        elseif command == "debug" then

            DB.party.debug = not DB.party.debug

            Print("Party debug output " .. (DB.party.debug and "on." or "off."))

        elseif command == "notices" then

            if rest == "on" then
                DB.party.notices = true
            elseif rest == "off" then
                DB.party.notices = false
            else
                DB.party.notices = not DB.party.notices
            end

            Print("Party notices " .. (DB.party.notices and "on." or "off."))

        elseif command == "env" then

            -- What this client offers, for diagnosing problems.
            local api = "none"

            if C_ChatInfo and C_ChatInfo.SendAddonMessage then
                api = "C_ChatInfo.SendAddonMessage"
            elseif SendAddonMessage then
                api = "SendAddonMessage"
            end

            local registered = "unknown"

            if C_ChatInfo and C_ChatInfo.IsAddonMessagePrefixRegistered then
                local ok, result = pcall(C_ChatInfo.IsAddonMessagePrefixRegistered, PREFIX)
                registered = ok and tostring(result) or "unknown"
            end

            Print("Send function: " .. api .. "; prefix " .. PREFIX .. " registered: " .. registered)
            Print("Lockdown check available: " .. tostring(C_ChatInfo ~= nil and C_ChatInfo.InChatMessagingLockdown ~= nil)
                .. "; locked now: " .. tostring(IsLocked(GetTime())))
            Print("Hidden-value API available: " .. tostring(issecretvalue ~= nil))
            Print("Group: " .. (IsInRaid() and "raid" or (IsInGroup() and "party" or "none"))
                .. "; chat type used: " .. tostring(GetChatType())
                .. "; your id: " .. tostring(GetMyGuid()))

        elseif command == "hello" then

            if active then
                helloAt = GetTime() + 0.5
                discoveryInterval = DISCOVERY_MIN
                Print("Introducing yourself to the party...")
            else
                Print("Party features are not active (not in a party, or switched off).")
            end

        elseif command == "log" or command == "report" then

            if rest == "chat" then

                if #logLines == 0 then
                    Print("The party log is empty.")
                else
                    Print("Last " .. #logLines .. " party events:")

                    for _, line in ipairs(logLines) do
                        print("|cff888888" .. line .. "|r")
                    end
                end

            else

                ShowLogWindow()

            end

        else

            Print("/mtl party - Show party status, statistics and message counts")
            Print("/mtl party share - Show or change what you share (xp, kills, gold, session)")
            Print("/mtl party on | off - Enable or disable party features")
            Print("/mtl party debug - Print every party message sent/received")
            Print("/mtl party log - Open a copyable report: names, ids, who is known, counters and the last 60 events")
            Print("/mtl party log chat - Print the event log to the chat window instead")
            Print("/mtl party hello - Introduce yourself to the party again")
            Print("/mtl party env - Show what this client supports (for troubleshooting)")
            Print("/mtl party notices on | off - Show or hide the 'X is using Pulse Check' lines")

        end

    end


    --------------------------------------------------
    -- EVENTS
    --------------------------------------------------

    local function SafeRegister(eventName)
        pcall(partyFrame.RegisterEvent, partyFrame, eventName)
    end

    SafeRegister("CHAT_MSG_ADDON")
    SafeRegister("GROUP_ROSTER_UPDATE")
    SafeRegister("PLAYER_ENTERING_WORLD")
    SafeRegister("PLAYER_LEVEL_UP")
    SafeRegister("PLAYER_LOGOUT")
    SafeRegister("ADDON_RESTRICTION_STATE_CHANGED")
    SafeRegister("CHAT_MSG_SYSTEM")

    partyFrame:SetScript("OnEvent", function(self, event, ...)

        if event == "CHAT_MSG_ADDON" then

            if DB.party.enabled then
                OnAddonMessage(...)
            end

        elseif event == "GROUP_ROSTER_UPDATE" then

            OnGroupChanged()

        elseif event == "PLAYER_ENTERING_WORLD" then

            myGuid = nil
            GetMyGuid()
            OnGroupChanged()

        elseif event == "PLAYER_LEVEL_UP" then

            -- Share the new level promptly. UnitLevel can lag behind this
            -- event, so remember the level it reports.
            levelOverride = tonumber((...))

            if active then
                ScheduleUpdate(1)
            end

        elseif event == "ADDON_RESTRICTION_STATE_CHANGED" then

            -- Some clients warn just before addon chat locks. Stop sending at
            -- once; the regular lockdown check decides when it ends.
            local restrictionType, state = ...

            if not IsSecret(restrictionType) and not IsSecret(state) then
                local chatType = Enum and Enum.AddOnRestrictionType and Enum.AddOnRestrictionType.Chat or 5

                if restrictionType == chatType then
                    chatLockAt = (state == 1 or state == 2) and GetTime() or nil
                    Dbg("addon chat restriction state %s", tostring(state))
                end
            end

        elseif event == "CHAT_MSG_SYSTEM" then

            -- The game's own "too many messages" notice, right after we sent.
            local text = ...

            if active and type(text) == "string" and not IsSecret(text)
                and ERR_CHAT_THROTTLED and text == ERR_CHAT_THROTTLED
                and GetTime() - lastSentAt < 3 then
                NoteThrottle(GetTime())
            end

        elseif event == "PLAYER_LOGOUT" then

            -- Best effort: tell the party we're leaving.
            if active then
                SendGoodbye()
            end

        end

    end)

end)()


--------------------------------------------------
-- ME / PARTY TABS
--------------------------------------------------

;(function()

    local tabs, lines = {}, {}
    local list, footer = {}, ""

    local function Line(index)

        local line = lines[index]

        if not line then
            line = {
                left = main:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"),
                right = main:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"),
            }
            line.left:SetJustifyH("LEFT")
            line.left:SetWordWrap(false)
            line.right:SetJustifyH("RIGHT")
            lines[index] = line
        end

        return line

    end

    local function CreateTab(key, text, point)

        local tab = CreateFrame("Button", nil, main)
        tab:SetSize(60, 16)
        tab:SetPoint(point, main, "TOP", 0, -23)

        tab.text = tab:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall")
        tab.text:SetPoint("CENTER")
        tab.text:SetText(text)

        tab.underline = tab:CreateTexture(nil, "ARTWORK")
        tab.underline:SetColorTexture(0.4, 0.85, 1, 1)
        tab.underline:SetPoint("BOTTOMLEFT", 8, 0)
        tab.underline:SetPoint("BOTTOMRIGHT", -8, 0)
        tab.underline:SetHeight(1)

        tab:SetScript("OnClick", function()
            PartyView.tab = key
            layoutDirty = true
            UpdateDisplay()
        end)

        tab:Hide()
        tabs[key] = tab

    end

    CreateTab("me", "Me", "TOPRIGHT")
    CreateTab("party", "Party", "TOPLEFT")

    -- Refreshes the data; returns true when the window needs a new layout.
    function PartyView.Update()

        local available = (DB.party.enabled and IsInGroup() and not IsInRaid()) and true or false

        if not available then
            PartyView.tab = "me"
        end

        local showing = available and not DB.minimized and PartyView.tab == "party"
        local height = 0

        if showing then
            list, footer = PartyView.Collect()
            height = ROW_TOP + 18 + (#list + 1) * ROW_HEIGHT + 10
        end

        local changed = available ~= PartyView.available
            or showing ~= PartyView.showing
            or height ~= PartyView.height

        PartyView.available, PartyView.showing, PartyView.height = available, showing, height

        if showing and not changed then
            PartyView.Draw()
        end

        return changed

    end

    function PartyView.Draw()

        for key, tab in pairs(tabs) do
            local selected = PartyView.tab == key
            tab:SetShown(PartyView.available and not DB.minimized)
            tab.underline:SetShown(selected)
            tab.text:SetTextColor(1, 1, 1, selected and 1 or 0.55)
        end

        local count = PartyView.showing and (#list + 1) or 0
        local width = main:GetWidth() or DB.width

        for index = 1, max(count, #lines) do

            local line = Line(index)
            local shown = index <= count

            line.left:SetShown(shown)
            line.right:SetShown(shown)

            if shown then

                local entry = list[index]
                local y = -ROW_TOP - PartyView.offset - (index - 1) * ROW_HEIGHT
                local left, right, shade = footer, "", 0.8

                if entry then
                    left = entry.name
                    shade = entry.note and 0.55 or 1

                    if entry.note then
                        right = entry.note
                    else
                        local mobs = entry.mobs and (FormatNumber(entry.mobs) .. " mobs")
                        local timeLeft = entry.seconds and FormatDuration(entry.seconds)

                        if mobs and timeLeft then
                            right = mobs .. ", " .. timeLeft
                        else
                            right = mobs or timeLeft or "collecting"
                        end
                    end
                end

                line.left:ClearAllPoints()
                line.right:ClearAllPoints()
                line.left:SetPoint("TOPLEFT", main, "TOPLEFT", 10, y)
                line.right:SetPoint("TOPRIGHT", main, "TOPRIGHT", -10, y)

                line.right:SetText(right)
                line.left:SetText(left)
                line.left:SetWidth(max(30, width - 26 - line.right:GetStringWidth()))
                line.left:SetTextColor(shade, shade, shade)
                line.right:SetTextColor(shade, shade, shade)

            end

        end

    end

end)()


--------------------------------------------------
-- SLASH COMMANDS
--------------------------------------------------

SLASH_PULSECHECK1 = "/mtl"
SLASH_PULSECHECK2 = "/pulse"
SLASH_PULSECHECK3 = "/pulsecheck"

SlashCmdList["PULSECHECK"] = function(message)

    message = strtrim(message or ""):lower()

    if message == "" then

        if main:IsShown() then
            main:Hide()
            DB.visible = false
        else
            main:Show()
            DB.visible = true
            UpdateDisplay()
        end

    elseif message == "options" then

        ToggleOptions()

    elseif message == "reset" then

        ResetTracking()
        UpdateDisplay()

        Print("Kill, XP and combat tracking statistics reset.")

    elseif message == "resetgold" then

        StartGoldSession()
        UpdateDisplay()

        Print("Gold session reset.")

    elseif message == "pause" then

        SetPaused(true)
        UpdateDisplay()

        Print("Tracking paused. The clock is frozen until you resume.")

    elseif message == "resume" then

        SetPaused(false)
        UpdateDisplay()

        Print("Tracking resumed.")

    elseif message == "lock" then

        DB.locked = not DB.locked
        UpdateLock()

        Print(DB.locked and "Window locked." or "Window unlocked.")

    elseif message == "show" then

        main:Show()
        DB.visible = true
        UpdateDisplay()

    elseif message == "hide" then

        main:Hide()
        DB.visible = false

    elseif message:match("^%d+$") then

        local value = tonumber(message)

        if value >= 1 and value <= 1440 then

            SetWindowMinutes(value)
            UpdateDisplay()

            Print("Rolling tracking window set to " .. DB.windowMinutes .. " minutes.")

        else

            Print("Tracking period must be between 1 and 1440 minutes.")

        end

    elseif message == "party" or message:find("^party ") then

        PartyCommand(message:match("^party%s*(.*)$"))

    elseif message == "help" then

        Print("/mtl - Show or hide window")
        Print("/mtl options - Open configuration")
        Print("/mtl 10 - Set a 10-minute rolling window")
        Print("/mtl reset - Reset kill, XP and combat statistics")
        Print("/mtl resetgold - Reset the gold session")
        Print("/mtl pause - Pause tracking (freezes the clock)")
        Print("/mtl resume - Resume tracking")
        Print("/mtl lock - Lock or unlock window")
        Print("/mtl party - Party status (try /mtl party help)")
        Print("/mtl show - Show window")
        Print("/mtl hide - Hide window")
        Print("Use the - / + button to minimize or restore the window.")
        Print("Hover the window for a detailed XP and gold breakdown.")

    else

        Print("Unknown command. Type /mtl help.")

    end

end


--------------------------------------------------
-- EVENTS
--------------------------------------------------

local events = CreateFrame("Frame")

-- Events that only toggle a "which vendor-like window is open" flag.
local contextEvents = {
    MERCHANT_SHOW = { "merchant", true },
    MERCHANT_CLOSED = { "merchant", false },
    MAIL_SHOW = { "mail", true },
    MAIL_CLOSED = { "mail", false },
    TRADE_SHOW = { "trade", true },
    TRADE_CLOSED = { "trade", false },
    AUCTION_HOUSE_SHOW = { "auction", true },
    AUCTION_HOUSE_CLOSED = { "auction", false },
}

-- pcall so an event name that does not exist in this client can't error.
local function SafeRegister(eventName)
    pcall(events.RegisterEvent, events, eventName)
end

SafeRegister("CHAT_MSG_COMBAT_XP_GAIN")
SafeRegister("CHAT_MSG_LOOT")
SafeRegister("PLAYER_XP_UPDATE")
SafeRegister("PLAYER_MONEY")
SafeRegister("QUEST_TURNED_IN")
SafeRegister("PLAYER_LEVEL_UP")
SafeRegister("PLAYER_ENTERING_WORLD")
SafeRegister("PLAYER_REGEN_DISABLED")
SafeRegister("PLAYER_REGEN_ENABLED")
SafeRegister("PLAYER_LOGOUT")

for eventName in pairs(contextEvents) do
    SafeRegister(eventName)
end

events:SetScript("OnEvent", function(self, event, ...)

    local context = contextEvents[event]

    if context then
        goldContext[context[1]] = context[2]
        return
    end

    if event == "CHAT_MSG_COMBAT_XP_GAIN" then

        local total, bonus = ParseXPMessage((...))

        if total and AddMonsterXP(total, bonus) then
            UpdateDisplay()
        end

    elseif event == "PLAYER_XP_UPDATE" then

        OnPlayerXPUpdate()
        UpdateDisplay()

    elseif event == "PLAYER_MONEY" then

        OnMoneyChanged()
        UpdateDisplay()

    elseif event == "CHAT_MSG_LOOT" then

        OnLootMessage((...))

    elseif event == "QUEST_TURNED_IN" then

        -- QUEST_TURNED_IN supplies the XP and money actually awarded.
        -- Quest XP is kept out of monster kill history and averages.
        local questID, xpReward, moneyReward = ...

        AddQuestXP(xpReward)
        NoteQuestMoney(moneyReward)
        UpdateDisplay()

    elseif event == "PLAYER_REGEN_DISABLED" then

        StartCombatTracking()

    elseif event == "PLAYER_REGEN_ENABLED" then

        FinishCombatTracking()
        UpdateDisplay()

    elseif event == "PLAYER_LEVEL_UP" then

        local newLevel = ...

        -- Mob XP changes with level, so the kill history starts over.
        -- XP/hour history and the last known averages are kept, so the
        -- display keeps working (marked "(last)") until new kills arrive.
        SeriesClear(killSeries)

        if stats then
            stats.level = tonumber(newLevel) or stats.level
            stats.seconds, stats.kills = 0, 0
        end

        UpdateDisplay()

        Print("Level gained! Kill history reset; XP/hour history kept.")

    elseif event == "PLAYER_ENTERING_WORLD" then

        LoadCharacterDatabase()

        if not initialized then
            initialized = true
            StartGoldSession()
            trackStart = Clock()
            session.startPC = PauseClock()
        end

        stats = GetCharStats()

        snapXP, snapMax = UnitXP("player") or 0, UnitXPMax("player") or 0
        pendingDelta, accountedXP = 0, 0

        ApplyWindowOpacity()
        UpdateTitle()
        ApplyPosition()
        UpdateLock()

        layoutDirty = true

        if DB.visible then
            main:Show()
        else
            main:Hide()
        end

        UpdateDisplay()

        -- Converts a top-anchored or default position to a bottom anchor.
        SavePosition()

    elseif event == "PLAYER_LOGOUT" then

        SavePosition()

    end

end)


--------------------------------------------------
-- PERIODIC UPDATE
--------------------------------------------------

main:SetScript("OnUpdate", function(self, elapsed)

    updateElapsed = updateElapsed + elapsed

    if updateElapsed >= 1 then
        updateElapsed = 0
        UpdateDisplay()
    end

end)


--------------------------------------------------
-- INITIALIZATION
--------------------------------------------------

main:Hide()
options:Hide()

print("|cff66ccffPulse Check|r loaded. Type /mtl to open.")
