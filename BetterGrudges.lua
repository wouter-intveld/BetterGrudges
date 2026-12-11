local ADDON = ...
local TITLE = "|cffcda552Better|rGrudges"

local DEFAULTS = {
    quiet = false, -- don't print new entries to chat
    realms = {},   -- realm -> player name -> record (see Record)
    minimap = {},  -- LibDBIcon's position and hide flag
    marksFrames = true,   -- marks on the target and focus frames
    marksPlates = true,   -- marks beside nameplates
    marksGrudge = true,   -- open grudges get a mark
    marksKindness = true, -- kindnesses get a mark
    markSize = 22,
}

local settingsCategory -- Options > AddOns > BetterGrudges, see RegisterSettings
local SetMinimapShown -- defined with the minimap button below

-- Entry kinds. A grudge stays open until a matching win settles it.
local KIND = {
    killedMe = { grudge = true, settledBy = "killedThem", text = "killed you" },
    duelLost = { grudge = true, settledBy = "duelWon", text = "bested you in a duel" },
    killedThem = { text = "fell to you" },
    duelWon = { text = "lost a duel to you" },
    rez = { kind = true, text = "offered you a resurrection" },
    buff = { kind = true, text = "buffed you with %s" },
    note = { text = "%s" },
    grudgeNote = { grudge = true, settledBy = "killedThem", text = "%s" },
    kindNote = { kind = true, text = "%s" },
}

local db
local myName -- set at login
local lastRez = {} -- name -> time, so a recast isn't noted twice
local RefreshBook -- the book window, defined below; redrawn whenever the book changes
local UpdateMarks -- marks on unit frames and nameplates, defined below

local function Print(msg)
    print(TITLE .. ": " .. msg)
end

-- This client hides some values from addons, often in combat ("secret"
-- values): reading or testing one is an error, so check before using them.
local issecret = issecretvalue or function() return false end

-- A unit test's answer, with a hidden one counted as no.
local function Yes(value)
    return not issecret(value) and value
end

-- A unit's name as the book keys it ("Name", or "Name-Realm" for another
-- realm), or nil when the game hides it.
local function UnitBookName(unit)
    local name = GetUnitName(unit, true)
    if not name or issecret(name) then return nil end
    return Ambiguate(name, "none")
end

local function Notify(msg)
    if not db.quiet then Print(msg) end
end

local function Book()
    local realm = GetRealmName()
    db.realms[realm] = db.realms[realm] or {}
    return db.realms[realm]
end

-- The player's record, created on first meeting. name is "Name" on your own
-- realm and "Name-Realm" for others.
local function Record(name, guid)
    local book = Book()
    local p = book[name]
    if not p then
        p = { entries = {} }
        book[name] = p
    end
    if guid and not (p.class and p.race) then
        local _, class, _, race, sex = GetPlayerInfoByGUID(guid)
        p.class, p.race, p.sex = class or p.class, race or p.race, sex or p.sex
    end
    return p
end

-- A level as the game shows it: -1 is a player too far above you to tell.
local function LevelText(level)
    return level == -1 and "??" or tostring(level)
end

local function Describe(e)
    local text = KIND[e.k].text:format(e.s or "")
    if e.busy then text = text .. " while you were fighting something else" end
    if e.z and e.z ~= "" then text = text .. " in " .. e.z end
    -- Who you were and the levels on both sides; older entries don't have them.
    local who = {}
    if e.l then who[#who + 1] = "level " .. LevelText(e.l) end
    if e.me then
        who[#who + 1] = "you: " .. e.me .. (e.ml and (", level " .. LevelText(e.ml)) or "")
    end
    if #who > 0 then text = text .. " (" .. table.concat(who, "; ") .. ")" end
    return text
end

-- Units that can be checked by name: what you're looking at, and every nameplate.
local function EachUnit(fn)
    for _, unit in ipairs({ "target", "focus", "mouseover" }) do fn(unit) end
    for i = 1, 40 do fn("nameplate" .. i) end
end

-- The level of the player with this book name, read from a unit that is
-- them (in sight or in your group), or nil when none is or the game hides it.
local function LevelByName(name)
    local level
    local function Check(unit)
        if level or not Yes(UnitExists(unit)) or UnitBookName(unit) ~= name then return end
        local l = UnitLevel(unit)
        if not issecret(l) and l and l ~= 0 then level = l end
    end
    EachUnit(Check)
    local group = IsInRaid() and "raid" or "party"
    for i = 1, GetNumGroupMembers() do Check(group .. i) end
    return level
end

local function Add(name, guid, kind, extra)
    name = Ambiguate(name, "none")
    local p = Record(name, guid)
    local myLevel = UnitLevel("player")
    local e = { t = time(), k = kind, z = GetZoneText(), me = myName, l = LevelByName(name),
        ml = not issecret(myLevel) and myLevel or nil }
    for key, value in pairs(extra or {}) do e[key] = value end
    p.entries[#p.entries + 1] = e
    p.seen = e.t

    -- A win settles the oldest open grudge of its kind.
    for _, old in ipairs(p.entries) do
        local def = KIND[old.k]
        if def.settledBy == kind and not old.done then
            old.done = e.t
            e.avenged = true
            break
        end
    end
    RefreshBook()
    return p, e
end

local function Counts(p)
    local open, settled, kindness = 0, 0, 0
    for _, e in ipairs(p.entries) do
        local def = KIND[e.k]
        if def.grudge then
            if e.done then settled = settled + 1 else open = open + 1 end
        elseif def.kind then
            kindness = kindness + 1
        end
    end
    return open, settled, kindness
end

-- Colours: bright for chat and tooltips, ink for the book's parchment.
local CHAT = { grudge = "ffff5050", kind = "ff50ff50", settled = "ff999999" }
-- On parchment only a short tag carries the colour; the text stays dark ink.
local INK = { grudge = "ff8a1008", kind = "ff0b4210", settled = "ff6e5e4a", plain = "ff140c06", kindCount = "ff140c06" }

-- short: leave settled grudges out, for the one-line tally in the book's list.
local function Summary(p, colours, short)
    colours = colours or CHAT
    local open, settled, kindness = Counts(p)
    local parts = {}
    if open > 0 then parts[#parts + 1] = ("|c%s%d grudge%s|r"):format(colours.grudge, open, open == 1 and "" or "s") end
    if settled > 0 and not short then parts[#parts + 1] = ("|c%s%d settled|r"):format(colours.settled, settled) end
    if kindness > 0 then parts[#parts + 1] = ("|c%s%d kindness%s|r"):format(colours.kindCount or colours.kind, kindness, kindness == 1 and "" or "es") end
    return #parts > 0 and table.concat(parts, ", ") or nil
end

-- One entry as a coloured line: open grudges red, kindnesses green, settled grey.
local function EntryLine(e)
    local line = date("%Y-%m-%d", e.t) .. "  " .. Describe(e)
    if e.done then return "|c" .. INK.settled .. line .. " [settled]|r" end
    local def = KIND[e.k]
    -- The same medallions as the marks on unit frames, inline.
    local tag = def.grudge and "|TInterface\\AddOns\\BetterGrudges\\mark-grudge:16:16|t "
        or def.kind and "|TInterface\\AddOns\\BetterGrudges\\mark-kind:16:16|t " or ""
    return ("|c%s%s|r  %s|c%s%s|r"):format(INK.plain, date("%Y-%m-%d", e.t), tag, INK.plain, Describe(e))
end

-- The book list's filter and order, chosen in its menu (db.listShow, db.listSort).
local LIST_SHOW = {
    { key = "all", text = "Everyone" },
    { key = "grudge", text = "Open grudges" },
    { key = "kind", text = "Kindnesses" },
}
local LIST_SORT = {
    { key = "grudges", text = "Open grudges first" },
    { key = "seen", text = "Last met" },
    { key = "name", text = "Name" },
}

-- Everyone in the book whose name contains filter and who passes show, in
-- sort order: open grudges first (then the most recently met), last met, or name.
local function SortedPages(filter, colours, short, show, sort)
    local list = {}
    for name, p in pairs(Book()) do
        local open, _, kindness = Counts(p)
        if (filter == "" or name:lower():find(filter, 1, true))
            and (show ~= "grudge" or open > 0) and (show ~= "kind" or kindness > 0) then
            local summary = Summary(p, colours, short) or (#p.entries > 0 and "notes" or "empty page")
            list[#list + 1] = { name = name, open = open, seen = p.seen or 0, summary = summary }
        end
    end
    table.sort(list, function(a, b)
        if sort == "name" then return a.name < b.name end
        if sort ~= "seen" and a.open ~= b.open then return a.open > b.open end
        if a.seen ~= b.seen then return a.seen > b.seen end
        return a.name < b.name
    end)
    return list
end

local function Forgive(name)
    local n = 0
    for _, e in ipairs(Book()[name].entries) do
        if KIND[e.k].grudge and not e.done then
            e.done, n = time(), n + 1
        end
    end
    RefreshBook()
    Print(n > 0 and ("%s: %d grudge%s forgiven. Generous."):format(name, n, n == 1 and "" or "s")
        or (name .. " has no open grudges."))
end

local function Remove(name)
    Book()[name] = nil
    RefreshBook()
    Print(name .. "'s page is torn out of the book.")
end

---------------------------------------------------------------------------
-- Recording. This client keeps the combat log from addons, so everything
-- here comes from unit state, your own buffs and chat messages.
---------------------------------------------------------------------------

-- Your killer is the hostile player who had you targeted when you died; a
-- creature with you targeted too means you were busy with it.
local function OnPlayerDead()
    local killers, seen, busy = {}, {}, nil
    EachUnit(function(unit)
        if not (Yes(UnitExists(unit)) and Yes(UnitIsUnit(unit .. "target", "player"))
            and Yes(UnitCanAttack("player", unit))) then return end
        if Yes(UnitIsPlayer(unit)) then
            local guid = UnitGUID(unit)
            local name = UnitBookName(unit)
            if name and guid and not issecret(guid) and not seen[guid] then
                seen[guid] = true
                killers[#killers + 1] = { name = name, guid = guid }
            end
        else
            busy = true
        end
    end)
    for _, k in ipairs(killers) do
        local p = Add(k.name, k.guid, "killedMe", { busy = busy })
        Notify(("%s killed you. Noted in the book (%s)."):format(k.name, Summary(p)))
    end
end

-- Buffs other players put on you, in the open world only and once a day per
-- player: cities and dungeons would fill the book.
local function OnPlayerAura(_, info)
    if not info or issecret(info.addedAuras) or not info.addedAuras or IsInInstance() then return end
    for _, aura in ipairs(info.addedAuras) do
        local src = aura.sourceUnit
        local readable = not (issecret(src) or issecret(aura.isHelpful) or issecret(aura.name))
        local name = readable and aura.isHelpful and src and UnitIsPlayer(src) and not UnitIsUnit(src, "player")
            and not UnitCanAttack("player", src) and UnitBookName(src)
        if name then
            local guid = UnitGUID(src)
            local p = Record(name, guid)
            local today = date("%Y-%m-%d")
            if p.buffDay ~= today then
                p.buffDay = today
                Add(name, guid, "buff", { s = aura.name })
            end
        end
    end
end

-- "%1$s has defeated %2$s in a duel" -> a pattern, and which argument each capture is.
local function GlobalPattern(fmt)
    local order = {}
    local pat = fmt:gsub("%%(%d*)%$?[sd]", function(n)
        order[#order + 1] = n ~= "" and tonumber(n) or #order + 1
        return "\0"
    end)
    pat = pat:gsub("[%(%)%.%+%-%*%?%[%]%^%$]", "%%%0"):gsub("%z", "(.+)")
    return "^" .. pat .. "$", order
end

-- "Name dies, honorable kill Rank: ...": a player you or your group killed.
local HONOR_PATTERNS = {}
for _, fmt in ipairs({ COMBATLOG_HONORGAIN, COMBATLOG_HONORGAIN_NO_RANK }) do
    if fmt then HONOR_PATTERNS[#HONOR_PATTERNS + 1] = { GlobalPattern(fmt) } end
end

local function OnHonorGain(msg)
    if issecret(msg) then return end
    for _, h in ipairs(HONOR_PATTERNS) do
        local caps = { msg:match(h[1]) }
        if caps[1] then
            local args = {}
            for i, n in ipairs(h[2]) do args[n] = caps[i] end
            local victim = args[1]
            local _, e = Add(victim, nil, "killedThem")
            if e.avenged then Notify(victim .. ": grudge avenged!") end
            return
        end
    end
end

local DUEL_PATTERNS = {}
for _, fmt in ipairs({ DUEL_WINNER_KNOCKOUT, DUEL_WINNER_RETREAT }) do
    if fmt then
        local pat, order = GlobalPattern(fmt)
        DUEL_PATTERNS[#DUEL_PATTERNS + 1] = { pat = pat, order = order }
    end
end

local function OnSystemMessage(msg)
    if issecret(msg) then return end
    for _, d in ipairs(DUEL_PATTERNS) do
        local caps = { msg:match(d.pat) }
        if caps[1] then
            local args = {}
            for i, n in ipairs(d.order) do args[n] = caps[i] end
            local winner, loser = args[1], args[2] -- both formats: %1 wins, %2 loses
            if winner == myName and loser then
                local _, e = Add(loser, nil, "duelWon")
                if e.avenged then Notify(loser .. ": duel grudge settled!") end
            elseif loser == myName and winner then
                Add(winner, nil, "duelLost")
                Notify(winner .. " bested you in a duel. Noted in the book.")
            end
            return
        end
    end
end

local function OnResurrectRequest(name)
    if not name or issecret(name) or (lastRez[name] and GetTime() - lastRez[name] < 60) then return end
    lastRez[name] = GetTime()
    Add(name, nil, "rez")
    Notify(name .. " offered you a resurrection. You owe them one.")
end

---------------------------------------------------------------------------
-- Tooltip: one line on players in the book
---------------------------------------------------------------------------
local function OnUnitTooltip(tooltip)
    local _, unit = tooltip:GetUnit()
    -- The unit token itself can be hidden, and passing it on is an error.
    if not unit or issecret(unit) or not Yes(UnitIsPlayer(unit)) or Yes(UnitIsUnit(unit, "player")) then return end
    local name = UnitBookName(unit)
    local p = name and Book()[name]
    if p and not p.race then Record(name, UnitGUID(unit)) end -- added by name: learn race and class now
    local summary = p and Summary(p)
    if summary then tooltip:AddLine("Grudges: " .. summary) end
end

---------------------------------------------------------------------------
-- Slash commands
---------------------------------------------------------------------------
-- A name typed in any case, or "target", to the key it has in the book.
local function FindName(arg)
    if arg:lower() == "target" then
        if Yes(UnitIsPlayer("target")) and UnitBookName("target") then return UnitBookName("target"), UnitGUID("target") end
        return nil
    end
    local lower = arg:lower()
    for name in pairs(Book()) do
        if name:lower() == lower then return name end
    end
    -- A new name: each word capitalised, as the game writes them.
    return (arg:lower():gsub("(%a)([%w']*)", function(a, b) return a:upper() .. b end))
end

-- "<name> <text>" split into name and text. Names on this client can have a
-- space, so the longest run of leading words that is a name in the book wins.
local function SplitName(msg)
    local words = {}
    for word in msg:gmatch("%S+") do words[#words + 1] = word end
    if words[1]:lower() == "target" then
        local name, guid = FindName("target")
        return name, guid, table.concat(words, " ", 2)
    end
    local book = Book()
    for i = #words, 2, -1 do
        local name = FindName(table.concat(words, " ", 1, i))
        if book[name] then return name, nil, table.concat(words, " ", i + 1) end
    end
    return FindName(words[1]), nil, table.concat(words, " ", 2)
end

local function PrintBook()
    local list = SortedPages("")
    if #list == 0 then
        Print("the book is empty. A peaceful life.")
        return
    end
    Print("the book (/grudge <name> opens a page):")
    for _, g in ipairs(list) do print(("  %s: %s"):format(g.name, g.summary)) end
end

local ShowBook -- the book window, defined below

-- /tt message (or /targettell) whispers your target. The standalone BetterTell
-- addon does the same and steps aside when this one is loaded.
local SendChat = C_ChatInfo and C_ChatInfo.SendChatMessage or SendChatMessage
SLASH_BETTERGRUDGESTELL1 = "/tt"
SLASH_BETTERGRUDGESTELL2 = "/targettell"
SlashCmdList.BETTERGRUDGESTELL = function(msg)
    local name = UnitIsPlayer("target") and GetUnitName("target", true)
    if not name then
        Print("target a player first.")
        return
    end
    msg = strtrim(msg or "")
    if msg == "" then
        ChatFrame_SendTell(name) -- no text: open the chat box ready to whisper them
    else
        SendChat(msg, "WHISPER", nil, name)
    end
end

SLASH_BETTERGRUDGES1 = "/grudge"
SLASH_BETTERGRUDGES2 = "/grudges"
SlashCmdList.BETTERGRUDGES = function(msg)
    msg = (msg or ""):match("^%s*(.-)%s*$")
    local first, rest = msg:match("^(%S*)%s*(.-)$")
    local cmd = first:lower()
    if cmd == "" then
        ShowBook()
    elseif cmd == "list" then
        PrintBook()
    elseif cmd == "help" then
        Print("commands:")
        print("  /grudge - open the book")
        print("  /grudge config - open the settings")
        print("  /grudge list - everyone in the book, in chat")
        print("  /grudge <name> - open their page (\"target\" works as a name)")
        print("  /grudge <name> <text> - write a note on their page")
        print("  /grudge forgive <name> - settle all their open grudges")
        print("  /grudge remove <name> - tear their page out of the book")
        print("  /grudge quiet - don't print new entries")
        print("  /grudge minimap - hide or show the minimap button")
        print("  /grudge marks - hide or show the marks on unit frames and nameplates")
        print("  /tt <text> - whisper your target (also /targettell)")
    elseif cmd == "config" then
        Settings.OpenToCategory(settingsCategory:GetID())
    elseif cmd == "marks" then
        local on = not (db.marksFrames or db.marksPlates)
        db.marksFrames, db.marksPlates = on, on
        UpdateMarks()
        Print("marks on unit frames and nameplates " .. (on and "shown" or "hidden"))
    elseif cmd == "minimap" then
        SetMinimapShown(db.minimap.hide)
        Print("minimap button " .. (db.minimap.hide and "hidden" or "shown"))
    elseif cmd == "quiet" then
        db.quiet = not db.quiet
        Print("new entries " .. (db.quiet and "muted" or "printed"))
    elseif cmd == "remove" then
        local name = rest ~= "" and FindName(rest)
        if not (name and Book()[name]) then
            Print("usage: /grudge remove <name>")
            return
        end
        Remove(name)
    elseif cmd == "forgive" then
        local name = rest ~= "" and FindName(rest)
        if not (name and Book()[name]) then
            Print("usage: /grudge forgive <name>")
            return
        end
        Forgive(name)
    else
        local name, guid
        name, guid, rest = SplitName(msg)
        if not name then
            Print("your target isn't a player.")
        elseif rest == "" then
            if Book()[name] then ShowBook(name) else Print(name .. " isn't in the book.") end
        else
            Add(name, guid, "note", { s = rest })
            Print("noted on " .. name .. "'s page.")
        end
    end
end

---------------------------------------------------------------------------
-- Right-click menu: "Add to the book" on a player asks for a note.
---------------------------------------------------------------------------
StaticPopupDialogs.BETTERGRUDGES_NOTE = {
    text = "%s",
    button1 = ACCEPT,
    button2 = CANCEL,
    hasEditBox = true,
    maxLetters = 200,
    timeout = 0,
    whileDead = true,
    hideOnEscape = true,
    OnAccept = function(self, data)
        local text = (self.EditBox or self.editBox):GetText():match("^%s*(.-)%s*$")
        if text ~= "" then
            local p = Add(data.name, data.guid, data.kind, { s = text })
            Print(("noted on %s's page (%s)."):format(data.name, Summary(p) or "notes"))
        end
    end,
    EditBoxOnEnterPressed = function(self)
        local popup = self:GetParent()
        StaticPopupDialogs.BETTERGRUDGES_NOTE.OnAccept(popup, popup.data)
        popup:Hide()
    end,
    EditBoxOnEscapePressed = function(self) self:GetParent():Hide() end,
}

-- A new page, from the book's Add button. Your target's name is filled in.
StaticPopupDialogs.BETTERGRUDGES_NEW = {
    text = "Add a player to the book:",
    button1 = ACCEPT,
    button2 = CANCEL,
    hasEditBox = true,
    maxLetters = 60,
    timeout = 0,
    whileDead = true,
    hideOnEscape = true,
    OnShow = function(self)
        local box = self.EditBox or self.editBox
        if Yes(UnitIsPlayer("target")) and not Yes(UnitIsUnit("target", "player")) then
            box:SetText(UnitBookName("target") or "")
            box:HighlightText()
        end
    end,
    OnAccept = function(self)
        local text = (self.EditBox or self.editBox):GetText():match("^%s*(.-)%s*$")
        if text == "" then return end
        local name, guid = FindName(text)
        if not name then return end
        if not guid and Yes(UnitIsPlayer("target")) and UnitBookName("target") == name then
            guid = UnitGUID("target")
        end
        Record(name, guid)
        ShowBook(name)
    end,
    EditBoxOnEnterPressed = function(self)
        local popup = self:GetParent()
        StaticPopupDialogs.BETTERGRUDGES_NEW.OnAccept(popup)
        popup:Hide()
    end,
    EditBoxOnEscapePressed = function(self) self:GetParent():Hide() end,
}

StaticPopupDialogs.BETTERGRUDGES_REMOVE = {
    text = "Tear %s's page out of the book?",
    button1 = YES,
    button2 = NO,
    timeout = 0,
    whileDead = true,
    hideOnEscape = true,
    OnAccept = function(_, name) Remove(name) end,
}

local CHOICES = {
    { label = "|cffff5050Grudge|r", kind = "grudgeNote", prompt = "A grudge against %s:",
        -- Common grudges, one click each; text is how the entry reads on the page.
        reasons = {
            { label = "Rude", text = "was rude" },
            { label = "Ninja looter", text = "ninja-looted" },
            { label = "Stole my objective", text = "stole my quest objective" },
            { label = "Tagged my mob", text = "tagged my mob" },
            { label = "Ganked me", text = "ganked me" },
            { label = "Left the group", text = "left the group early" },
        } },
    { label = "|cff50ff50Kindness|r", kind = "kindNote", prompt = "A kindness from %s:" },
    { label = "Note", kind = "note", prompt = "A note on %s:" },
}

local function AskEntry(choice, name, guid)
    StaticPopup_Show("BETTERGRUDGES_NOTE", choice.prompt:format(Ambiguate(name, "none")), nil,
        { name = name, guid = guid, kind = choice.kind })
end

-- A choice's reasons as menu buttons, then "Other..." for your own words.
local function FillReasons(menu, choice, name, guid)
    for _, reason in ipairs(choice.reasons) do
        menu:CreateButton(reason.label, function()
            local p = Add(name, guid, choice.kind, { s = reason.text })
            Print(("noted on %s's page (%s)."):format(Ambiguate(name, "none"), Summary(p) or "notes"))
        end)
    end
    menu:CreateDivider()
    menu:CreateButton("Other...", function() AskEntry(choice, name, guid) end)
end

local function AddMenuEntry(_, root, context)
    local unit = context and context.unit
    if unit and issecret(unit) then return end
    local name, guid
    if unit and Yes(UnitIsPlayer(unit)) and not Yes(UnitIsUnit(unit, "player")) then
        name, guid = UnitBookName(unit), UnitGUID(unit)
    elseif context and context.name and not unit then
        name = context.server and context.server ~= "" and (context.name .. "-" .. context.server) or context.name
    end
    if not name then return end
    root:CreateDivider()
    local key = Ambiguate(name, "none")
    if Book()[key] then
        root:CreateButton("Open their page", function() ShowBook(key) end)
    end
    local book = root:CreateButton("Add to the book")
    for _, choice in ipairs(CHOICES) do
        if choice.reasons then
            FillReasons(book:CreateButton(choice.label), choice, name, guid)
        else
            book:CreateButton(choice.label, function() AskEntry(choice, name, guid) end)
        end
    end
end

-- The player menus: unit frames, nameplates, party and raid, and names in chat.
if Menu and Menu.ModifyMenu then
    for _, tag in ipairs({ "MENU_UNIT_PLAYER", "MENU_UNIT_ENEMY_PLAYER", "MENU_UNIT_PARTY",
        "MENU_UNIT_RAID_PLAYER", "MENU_UNIT_FRIEND", "MENU_UNIT_TARGET", "MENU_UNIT_FOCUS" }) do
        Menu.ModifyMenu(tag, AddMenuEntry)
    end
end

---------------------------------------------------------------------------
-- Marks: a small book on the target and focus frames and on nameplates of
-- players in the book, red for an open grudge, green for a kindness. Our own
-- frames, only anchored to the unit frames, so any unit frame addon works.
---------------------------------------------------------------------------
local UNIT_FRAMES = { -- first visible wins: ElvUI, Shadowed, PitBull, EllesmereUI, Blizzard
    target = { "ElvUF_Target", "SUFUnittarget", "PitBull4_Frames_Target", "EllesmereUIUnitFrames_Target", "TargetFrame" },
    focus = { "ElvUF_Focus", "SUFUnitfocus", "PitBull4_Frames_Focus", "EllesmereUIUnitFrames_Focus", "FocusFrame" },
}
local MARK_TEXTURE = { -- gold-rimmed medallions: crossed swords on red, a heart on green
    grudge = "Interface\\AddOns\\BetterGrudges\\mark-grudge",
    kind = "Interface\\AddOns\\BetterGrudges\\mark-kind",
}
local marks = {} -- unit token -> mark frame

local function MarkFrame(unit)
    local m = marks[unit]
    if m then return m end
    m = CreateFrame("Frame", nil, UIParent)
    m:SetSize(22, 22)
    m:SetFrameStrata("MEDIUM")
    m:EnableMouse(false) -- never in the way of clicking the unit
    m.icon = m:CreateTexture(nil, "ARTWORK")
    m.icon:SetAllPoints()
    m:Hide()
    marks[unit] = m
    return m
end

local function MarkState(unit)
    if not (Yes(UnitExists(unit)) and Yes(UnitIsPlayer(unit))) or Yes(UnitIsUnit(unit, "player")) then return nil end
    local name = UnitBookName(unit)
    local p = name and Book()[name]
    if not p then return nil end
    local open, _, kindness = Counts(p)
    -- A grudge outranks a kindness; with grudge marks off, a kindness still shows.
    if open > 0 and db.marksGrudge then return "grudge" end
    if kindness > 0 and db.marksKindness then return "kind" end
end

local function ShowMark(unit, state, anchor, point, relPoint)
    local m = MarkFrame(unit)
    if not (state and anchor) then
        m:Hide()
        return
    end
    m.icon:SetTexture(MARK_TEXTURE[state])
    m:SetSize(db.markSize, db.markSize)
    m:ClearAllPoints()
    m:SetPoint(point, anchor, relPoint)
    m:Show()
end

local function UpdateFrameMark(unit)
    local frame
    for _, name in ipairs(UNIT_FRAMES[unit]) do
        local f = _G[name]
        if f and f:IsVisible() then
            frame = f
            break
        end
    end
    -- On Blizzard's frame (as BetterBlizzFrames styles it) the mark sits on the portrait.
    local portrait = frame and frame.TargetFrameContainer and frame.TargetFrameContainer.Portrait
    ShowMark(unit, db.marksFrames and MarkState(unit), portrait or frame, "CENTER", "TOPLEFT")
end

-- Beside the nameplate. Not in instances: enemy nameplates are off limits there.
local function UpdatePlateMark(unit)
    local plate = db.marksPlates and not IsInInstance() and C_NamePlate.GetNamePlateForUnit(unit)
    ShowMark(unit, plate and MarkState(unit), plate, "RIGHT", "LEFT")
end

UpdateMarks = function()
    UpdateFrameMark("target")
    UpdateFrameMark("focus")
    for unit, m in pairs(marks) do
        if unit:find("^nameplate") then
            if Yes(UnitExists(unit)) then UpdatePlateMark(unit) else m:Hide() end
        end
    end
end

-- Unit frames show in the same event that changes them: look a frame later.
local function UpdateMarksSoon() C_Timer.After(0, UpdateMarks) end

---------------------------------------------------------------------------
-- The book window: players on the left, the chosen page on the right.
-- Built the first time it opens.
---------------------------------------------------------------------------
local ROW_H, LIST_W, PAGE_W = 32, 190, 400
local ui, selected

-- Class colour for the bar beside a name: text in it doesn't read on parchment.
local function ClassColour(class)
    local c = class and RAID_CLASS_COLORS[class]
    if c then return c.r, c.g, c.b, 1 end
    return 0, 0, 0, 0
end

-- The game's default portrait for a race and sex: the face it shows for a
-- player it hasn't loaded yet. p.race is the race's file name ("Scourge").
local function DefaultPortrait(p)
    if not p.race then return nil end
    local path = ("Interface\\CharacterFrame\\TemporaryPortrait-%s-%s"):format(p.sex == 3 and "Female" or "Male", p.race)
    if GetFileIDFromPath and not GetFileIDFromPath(path) then return nil end
    return path
end

-- A player's picture: the default portrait for their race and sex, made
-- round as the game's portraits are, else their class icon.
local function SetPicture(tex, p)
    local path = DefaultPortrait(p)
    if path then
        tex:SetTexCoord(0, 1, 0, 1)
        if SetPortraitToTexture then SetPortraitToTexture(tex, path) else tex:SetTexture(path) end
        tex:Show()
        return
    end
    local coords = p.class and CLASS_ICON_TCOORDS and CLASS_ICON_TCOORDS[p.class]
    if coords then
        tex:SetTexture("Interface\\TargetingFrame\\UI-Classes-Circles")
        tex:SetTexCoord(unpack(coords))
        tex:Show()
        return
    end
    tex:Hide()
end

local function Ink(fs)
    fs:SetTextColor(0.08, 0.05, 0.02) -- near black, as the spellbook's text
    fs:SetShadowOffset(0, 0)
    return fs
end

-- A scroll frame that scrolls with the mouse wheel, and its content frame.
local function Scroller(parent, width)
    local scroll = CreateFrame("ScrollFrame", nil, parent)
    local content = CreateFrame("Frame", nil, scroll)
    content:SetSize(width, 1)
    scroll:SetScrollChild(content)
    scroll:EnableMouseWheel(true)
    scroll:SetScript("OnMouseWheel", function(self, delta)
        local max = math.max(0, content:GetHeight() - self:GetHeight())
        self:SetVerticalScroll(math.min(max, math.max(0, self:GetVerticalScroll() - delta * ROW_H * 2)))
    end)
    return scroll, content
end

local function ListRow(i)
    local row = ui.rows[i]
    if row then return row end
    row = CreateFrame("Button", nil, ui.listContent)
    row:SetSize(LIST_W, ROW_H)
    row:SetPoint("TOPLEFT", 0, -(i - 1) * ROW_H)
    row:SetHighlightTexture("Interface\\QuestFrame\\UI-QuestTitleHighlight", "ADD")
    row.selected = row:CreateTexture(nil, "BACKGROUND")
    row.selected:SetAllPoints()
    row.selected:SetColorTexture(0.45, 0.28, 0.1, 0.2)
    row.class = row:CreateTexture(nil, "ARTWORK")
    row.class:SetPoint("TOPLEFT", 2, -4)
    row.class:SetPoint("BOTTOMLEFT", 2, 4)
    row.class:SetWidth(3)
    row.picture = row:CreateTexture(nil, "ARTWORK")
    row.picture:SetSize(24, 24)
    row.picture:SetPoint("LEFT", 9, 0)
    row.name = Ink(row:CreateFontString(nil, "OVERLAY", "GameFontHighlightMedium"))
    row.name:SetPoint("TOPLEFT", 38, -3)
    row.name:SetPoint("RIGHT", -4, 0)
    row.name:SetJustifyH("LEFT")
    row.name:SetWordWrap(false) -- one line each, or a row runs into the next
    row.tally = Ink(row:CreateFontString(nil, "OVERLAY", "GameFontHighlightSmall"))
    row.tally:SetPoint("TOPLEFT", row.name, "BOTTOMLEFT", 0, -2)
    row.tally:SetPoint("RIGHT", -4, 0)
    row.tally:SetJustifyH("LEFT")
    row.tally:SetWordWrap(false)
    row:SetScript("OnClick", function(self)
        selected = self.player
        RefreshBook()
    end)
    ui.rows[i] = row
    return row
end

local function PageLine(i)
    local fs = ui.lines[i]
    if not fs then
        fs = Ink(ui.pageContent:CreateFontString(nil, "OVERLAY", "GameFontHighlightMedium"))
        fs:SetWidth(PAGE_W - 10)
        fs:SetJustifyH("LEFT")
        ui.lines[i] = fs
    end
    return fs
end

local function CreateBook()
    -- The game's own window frame, as the spellbook uses: bronze on this client.
    local f = CreateFrame("Frame", "BetterGrudgesBook", UIParent, "PortraitFrameTemplate")
    f:SetSize(LIST_W + PAGE_W + 50, 460)
    f:SetPoint("CENTER")
    f:SetFrameStrata("DIALOG")
    f:SetToplevel(true)
    f:SetClampedToScreen(true)
    f:SetMovable(true)
    f:EnableMouse(true)
    f:RegisterForDrag("LeftButton")
    f:SetScript("OnDragStart", f.StartMoving)
    f:SetScript("OnDragStop", f.StopMovingOrSizing)
    f:Hide()
    tinsert(UISpecialFrames, "BetterGrudgesBook") -- Escape closes it
    if f.SetTitle then f:SetTitle(TITLE .. ": the book") end
    if f.SetPortraitToAsset then f:SetPortraitToAsset("Interface\\Icons\\INV_Misc_Book_09") end
    local paper = f:CreateTexture(nil, "BACKGROUND", nil, 2)
    local textures = { paper }
    if C_Texture.GetAtlasInfo("spellbook-Page-Right-C60") then
        paper:SetAtlas("spellbook-Page-Right-C60") -- the spellbook's own page
    else
        paper:SetTexture("Interface\\AchievementFrame\\UI-Achievement-Parchment-Horizontal")
        paper:SetDesaturated(true) -- the texture is a strong orange
        -- A tint can only darken, so a warm layer added on top lightens it to cream.
        local light = f:CreateTexture(nil, "BACKGROUND", nil, 3)
        light:SetColorTexture(0.34, 0.29, 0.18)
        light:SetBlendMode("ADD")
        textures[2] = light
    end
    -- Up under the title bar: the page's curled top edge would leave a dark
    -- strip there otherwise. The frame's border draws over it.
    for _, tex in ipairs(textures) do
        tex:SetPoint("TOPLEFT", 4, -2)
        tex:SetPoint("BOTTOMRIGHT", -4, 4)
    end
    ui = { frame = f, rows = {}, lines = {}, buttons = {} }

    local search = CreateFrame("EditBox", nil, f, "InputBoxTemplate")
    search:SetSize(LIST_W - 76, 20)
    search:SetPoint("TOPLEFT", 22, -66) -- below the portrait
    search:SetAutoFocus(false)
    search:SetScript("OnTextChanged", function() RefreshBook() end)
    search:SetScript("OnEscapePressed", search.ClearFocus)
    local hint = search:CreateFontString(nil, "OVERLAY", "GameFontDisableSmall")
    hint:SetPoint("LEFT", 2, 0)
    hint:SetText("Search")
    search:SetScript("OnEditFocusGained", function() hint:Hide() end)
    search:SetScript("OnEditFocusLost", function(self) hint:SetShown(self:GetText() == "") end)
    ui.search = search

    -- Filter and sort: one menu, radio choices in two groups.
    local order = CreateFrame("Button", nil, f)
    order:SetSize(18, 18)
    order:SetPoint("LEFT", search, "RIGHT", 4, 0)
    order:SetNormalAtlas("Map-Filter-Button")
    order:SetHighlightAtlas("Map-Filter-Button", "ADD")
    order:SetScript("OnClick", function(self)
        MenuUtil.CreateContextMenu(self, function(_, root)
            local function Group(title, choices, key, default)
                root:CreateTitle(title)
                for _, c in ipairs(choices) do
                    root:CreateRadio(c.text, function() return (db[key] or default) == c.key end, function()
                        db[key] = c.key
                        RefreshBook()
                    end)
                end
            end
            Group("Show", LIST_SHOW, "listShow", "all")
            root:CreateDivider()
            Group("Sort by", LIST_SORT, "listSort", "grudges")
        end)
    end)
    order:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine("Filter and sort the list")
        GameTooltip:Show()
    end)
    order:SetScript("OnLeave", GameTooltip_Hide)

    local add = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
    add:SetSize(44, 22)
    add:SetPoint("LEFT", order, "RIGHT", 4, 0)
    add:SetText("Add")
    add:SetScript("OnClick", function() StaticPopup_Show("BETTERGRUDGES_NEW") end)
    add:SetScript("OnEnter", function(self)
        GameTooltip:SetOwner(self, "ANCHOR_RIGHT")
        GameTooltip:AddLine("Add a player to the book")
        GameTooltip:Show()
    end)
    add:SetScript("OnLeave", GameTooltip_Hide)

    local list
    list, ui.listContent = Scroller(f, LIST_W)
    list:SetPoint("TOPLEFT", 14, -92)
    list:SetPoint("BOTTOMLEFT", 14, 12)
    list:SetWidth(LIST_W)
    ui.empty = Ink(f:CreateFontString(nil, "OVERLAY", "GameFontDisable"))
    ui.empty:SetPoint("TOP", list, "TOP", 0, -20)
    ui.empty:SetWidth(LIST_W - 20)

    local split = f:CreateTexture(nil, "ARTWORK")
    split:SetColorTexture(0.35, 0.22, 0.1, 0.5)
    split:SetWidth(1)
    split:SetPoint("TOPLEFT", LIST_W + 20, -50) -- clear of the title bar
    split:SetPoint("BOTTOMLEFT", LIST_W + 20, 16)

    local x = LIST_W + 32
    ui.picture = f:CreateTexture(nil, "ARTWORK")
    ui.picture:SetSize(40, 40)
    ui.picture:SetPoint("TOPLEFT", x, -44)
    ui.name = Ink(f:CreateFontString(nil, "OVERLAY", "GameFontNormalHuge"))
    ui.name:SetPoint("TOPLEFT", x + 48, -46)
    ui.sub = Ink(f:CreateFontString(nil, "OVERLAY", "GameFontHighlight"))
    ui.sub:SetPoint("TOPLEFT", ui.name, "BOTTOMLEFT", 0, -4)
    ui.tally = Ink(f:CreateFontString(nil, "OVERLAY", "GameFontHighlight"))
    ui.tally:SetPoint("TOPLEFT", ui.sub, "BOTTOMLEFT", 0, -3)

    local page
    page, ui.pageContent = Scroller(f, PAGE_W)
    page:SetPoint("TOPLEFT", x, -114)
    page:SetPoint("BOTTOMRIGHT", -14, 44)
    ui.page = page

    -- Add, forgive and tear out, for the page shown.
    local prev
    local function Button(label, width, onClick)
        local b = CreateFrame("Button", nil, f, "UIPanelButtonTemplate")
        b:SetSize(width, 22)
        if prev then b:SetPoint("LEFT", prev, "RIGHT", 4, 0) else b:SetPoint("BOTTOMLEFT", x - 4, 14) end
        b:SetText(label)
        b:SetScript("OnClick", function(self) if selected then onClick(selected, self) end end)
        ui.buttons[#ui.buttons + 1] = b
        prev = b
        return b
    end
    for _, choice in ipairs(CHOICES) do
        Button(choice.label, 72, function(name, button)
            if choice.reasons and MenuUtil and MenuUtil.CreateContextMenu then
                MenuUtil.CreateContextMenu(button, function(_, root) FillReasons(root, choice, name) end)
            else
                AskEntry(choice, name)
            end
        end)
    end
    ui.forgive = Button("Forgive", 72, Forgive)
    Button("Tear out", 80, function(name) StaticPopup_Show("BETTERGRUDGES_REMOVE", name, nil, name) end)

    f:SetScript("OnShow", function() RefreshBook() end)
end

RefreshBook = function()
    if db then UpdateMarks() end -- the book changed, so a mark may have too
    if not (ui and ui.frame:IsShown()) then return end
    local book = Book()
    local list = SortedPages(ui.search:GetText():lower(), INK, true, db.listShow or "all", db.listSort or "grudges")
    if selected and not book[selected] then selected = nil end
    if not selected and list[1] then selected = list[1].name end

    for i, g in ipairs(list) do
        local row = ListRow(i)
        row.player = g.name
        row.name:SetText(g.name)
        row.class:SetColorTexture(ClassColour(book[g.name].class))
        SetPicture(row.picture, book[g.name])
        row.tally:SetText(g.summary)
        row.selected:SetShown(g.name == selected)
        row:Show()
    end
    for i = #list + 1, #ui.rows do ui.rows[i]:Hide() end
    ui.listContent:SetHeight(math.max(1, #list * ROW_H))
    ui.empty:SetText(#list == 0 and (next(book) and "No one by that name." or "The book is empty. A peaceful life.") or "")

    local p = selected and book[selected]
    for _, b in ipairs(ui.buttons) do b:SetEnabled(p ~= nil) end
    for _, fs in ipairs(ui.lines) do fs:Hide() end
    if not p then
        ui.name:SetText("")
        ui.sub:SetText("")
        ui.tally:SetText("")
        ui.picture:Hide()
        return
    end
    ui.forgive:SetEnabled((Counts(p)) > 0)
    ui.name:SetText(selected)
    SetPicture(ui.picture, p)
    -- Two lines under the name: who and when, then the tally.
    local who = {}
    if p.class then who[#who + 1] = p.class:sub(1, 1) .. p.class:sub(2):lower() end
    if p.seen then who[#who + 1] = "last met " .. date("%Y-%m-%d", p.seen) end
    ui.sub:SetText(table.concat(who, ", "))
    ui.tally:SetText(Summary(p, INK) or (#p.entries > 0 and "notes only" or "empty page"))

    -- Newest first: what happened last is what you want to know.
    local y = 0
    for i = #p.entries, 1, -1 do
        local fs = PageLine(#p.entries - i + 1)
        fs:SetText(EntryLine(p.entries[i]))
        fs:SetPoint("TOPLEFT", 0, -y)
        fs:Show()
        y = y + fs:GetStringHeight() + 6
    end
    ui.pageContent:SetHeight(math.max(1, y))
    ui.page:SetVerticalScroll(0)
end

ShowBook = function(name)
    if not ui then CreateBook() end
    if name then
        selected = name
        ui.frame:Show()
        RefreshBook()
    else
        ui.frame:SetShown(not ui.frame:IsShown())
    end
end

---------------------------------------------------------------------------
-- Minimap button (and the minimap's addon menu): click opens the book,
-- right-click the settings.
---------------------------------------------------------------------------
SetMinimapShown = function(shown)
    db.minimap.hide = not shown
    local icon = LibStub("LibDBIcon-1.0")
    if shown then icon:Show(ADDON) else icon:Hide(ADDON) end
end

local function RegisterMinimapButton()
    local launcher = LibStub("LibDataBroker-1.1"):NewDataObject(ADDON, {
        type = "launcher",
        text = ADDON,
        icon = "Interface\\AddOns\\BetterGrudges\\minimap",
        OnClick = function(_, button)
            if button == "RightButton" then Settings.OpenToCategory(settingsCategory:GetID()) else ShowBook() end
        end,
        OnTooltipShow = function(tooltip)
            local open = 0
            for _, p in pairs(Book()) do open = open + (Counts(p)) end
            tooltip:AddLine(TITLE)
            tooltip:AddLine(open == 0 and "No open grudges."
                or ("|c%s%d open grudge%s|r"):format(CHAT.grudge, open, open == 1 and "" or "s"), 1, 1, 1)
            tooltip:AddLine("Click to open the book, right-click for settings. Drag to move.", 0.6, 0.6, 0.6)
        end,
    })
    local icon = LibStub("LibDBIcon-1.0")
    icon:Register(ADDON, launcher, db.minimap)
    if icon.AddButtonToCompartment then icon:AddButtonToCompartment(ADDON) end
end

---------------------------------------------------------------------------
-- Settings: Options > AddOns > BetterGrudges
---------------------------------------------------------------------------
local function RegisterSettings()
    local category = Settings.RegisterVerticalLayoutCategory(TITLE)
    local layout = SettingsPanel:GetLayout(category)

    local function Header(text)
        if CreateSettingsListSectionHeaderInitializer then
            layout:AddInitializer(CreateSettingsListSectionHeaderInitializer(text))
        end
    end
    local function Proxy(key, varType, name, default, get, set)
        return Settings.RegisterProxySetting(category, "BETTERGRUDGES_" .. key, varType, name, default, get, set)
    end
    local function Checkbox(key, name, tooltip, onChange)
        local setting = Proxy(key, Settings.VarType.Boolean, name, DEFAULTS[key],
            function() return db[key] end,
            function(value)
                db[key] = value
                if onChange then onChange() end
            end)
        Settings.CreateCheckbox(category, setting, tooltip)
    end

    Header("Marks")
    Checkbox("marksFrames", "On target and focus frames", "A medallion on the target and focus frames of players in the book.", UpdateMarks)
    Checkbox("marksPlates", "Beside nameplates", "A medallion beside the nameplates of players in the book. Open world only: the game keeps addons away from enemy nameplates in instances.", UpdateMarks)
    Checkbox("marksGrudge", "Mark open grudges", "Crossed swords on red for players you hold an open grudge against.", UpdateMarks)
    Checkbox("marksKindness", "Mark kindnesses", "A heart on green for players you owe a kindness.", UpdateMarks)
    local size = Proxy("markSize", Settings.VarType.Number, "Mark size", DEFAULTS.markSize,
        function() return db.markSize end,
        function(value)
            db.markSize = value
            UpdateMarks()
        end)
    local options = Settings.CreateSliderOptions(14, 36, 1)
    options:SetLabelFormatter(MinimalSliderWithSteppersMixin.Label.Right, function(value) return ("%d px"):format(value) end)
    Settings.CreateSlider(category, size, options, "Size of the marks.")

    Header("General")
    Checkbox("quiet", "Mute chat messages", "Don't print new entries, like a grudge being noted, to chat.")
    local minimap = Proxy("minimapShown", Settings.VarType.Boolean, "Minimap button", true,
        function() return not db.minimap.hide end, SetMinimapShown)
    Settings.CreateCheckbox(category, minimap, "Click opens the book, right-click these settings.")

    Settings.RegisterAddOnCategory(category)
    settingsCategory = category
end

---------------------------------------------------------------------------
-- Events
---------------------------------------------------------------------------
local handlers = {
    UNIT_AURA = OnPlayerAura,
    CHAT_MSG_COMBAT_HONOR_GAIN = OnHonorGain,
    PLAYER_DEAD = OnPlayerDead,
    PLAYER_TARGET_CHANGED = UpdateMarksSoon,
    PLAYER_FOCUS_CHANGED = UpdateMarksSoon,
    PLAYER_ENTERING_WORLD = UpdateMarksSoon,
    NAME_PLATE_UNIT_ADDED = function(unit) if not issecret(unit) then UpdatePlateMark(unit) end end,
    NAME_PLATE_UNIT_REMOVED = function(unit) if marks[unit] then marks[unit]:Hide() end end,
    CHAT_MSG_SYSTEM = OnSystemMessage,
    RESURRECT_REQUEST = OnResurrectRequest,
}

local frame = CreateFrame("Frame")
frame:RegisterEvent("ADDON_LOADED")
frame:SetScript("OnEvent", function(_, event, ...)
    if event == "ADDON_LOADED" then
        if ... ~= ADDON then return end
        frame:UnregisterEvent("ADDON_LOADED")
        BetterGrudgesDB = BetterGrudgesDB or {}
        db = BetterGrudgesDB
        for key, value in pairs(DEFAULTS) do
            if db[key] == nil then db[key] = type(value) == "table" and CopyTable(value) or value end
        end
        if db.hideMarks then db.marksFrames, db.marksPlates = false, false end -- the old on/off switch
        db.hideMarks = nil
        myName = UnitName("player")
        for name in pairs(handlers) do
            if name == "UNIT_AURA" then frame:RegisterUnitEvent(name, "player") else frame:RegisterEvent(name) end
        end
        TooltipDataProcessor.AddTooltipPostCall(Enum.TooltipDataType.Unit, OnUnitTooltip)
        RegisterMinimapButton()
        RegisterSettings()
        return
    end
    handlers[event](...)
end)
