-- Wintergrasp Assist (WoW 3.3.5a)
-- Idle: time to next battle and fortress owner.
-- Premade (<1h, in WG + raid): countdown, defender, raid/in-WG counts, nearby players, last 3 RWs.
-- Battle: towers, workshops, vehicles, Tenacity, rank, GUNNER button, JOIN NOW! invite alert, landmark alerts.
-- Post-Battle (>=1h, in WG + raid): Premade info + session HKs, Deaths, and Honor gained.
-- Hunting (in WG + party, between battles): Post-Battle info with fresh HK/Deaths/Honor, no raid warnings.

local ADDON = "WintergraspAssist"
local ZONE_NAME = "Wintergrasp"        -- enUS client
local MAP_FILE = "LakeWintergrasp"
local NORTHREND = 4

local SPELL_ESSENCE = GetSpellInfo(57940)        -- Essence of Wintergrasp
local SPELL_TENACITY = GetSpellInfo(58549)
local RANKS = {
	{ GetSpellInfo(55629), "First Lieutenant (all vehicles)" },
	{ GetSpellInfo(33280), "Corporal (catapult)" },
	{ GetSpellInfo(37795), "Recruit (no vehicles)" },
}

local SOUTH_TOWERS = { "Shadowsight", "Winter's Edge", "Flamewatch" }

-- Map icon numbers, seat types and world-state texts below were recorded on
-- Warmane (two battles on 2026-11-30, Alliance defending both).
local WORKSHOP_OWNER = { [71] = "Alliance", [68] = "Horde" }
local WORKSHOP_CONTESTED = 65
local TOWER_INTACT = { [10] = true, [11] = true }
local TOWER_DAMAGED = { [52] = true, [50] = true }     -- Horde-held, Alliance-held
local TOWER_DESTROYED = { [53] = true, [51] = true }
-- Alliance walls/gate: 98>99>100, 89>90>91, 80>81>82. Horde: 95>96>97, 86>87>88, 77>78>79.
local WALL_DESTROYED = { [100] = true, [91] = true, [82] = true, [97] = true, [88] = true, [79] = true }
local GOOD = { r = 0.2, g = 1, b = 0.2 }
local BAD = { r = 1, g = 0.2, b = 0.2 }
local INFO = { r = 1, g = 0.8, b = 0 }
local PRE_BATTLE_PRESETS = { 1800, 900, 600, 300, 120, 60 }
local PRE_BATTLE_PREMADE_PRESETS = { 30, 15 }
local PRE_BATTLE_DEFAULTS = {
	[1800] = false, [900] = true, [600] = false,
	[300] = true, [120] = false, [60] = true,
	[30] = true, [15] = true,
}
local SEEN_WINDOW = 120
local GUNNER_COOLDOWN = 5
local LOG_MAX = 2000
local WS_HEARTBEAT = 30
local WS_VEHICLE_THROTTLE = 3
local WARNING_MAX = 3
local PRE_RW_WINDOW = 300
local PRE_RW_MAX = 5
local INVITE_WARN_DELAY = 15
local INVITE_DURATION = 20
local META_INTERVAL = 60
local DEFAULT_WIDTH, MIN_WIDTH, MAX_WIDTH = 200, 130, 450
local DEFAULT_SCALE, MIN_SCALE, MAX_SCALE = 1.0, 0.6, 2.0

local COLOR = { Alliance = "|cff4d9bff", Horde = "|cffff4040" }
local ICON = {
	Alliance = "|TInterface\\PVPFrame\\PVP-Currency-Alliance:14|t",
	Horde = "|TInterface\\PVPFrame\\PVP-Currency-Horde:14|t",
}

local band = bit.band
local TYPE_PLAYER = COMBATLOG_OBJECT_TYPE_PLAYER or 0x400
local REACT_HOSTILE = COMBATLOG_OBJECT_REACTION_HOSTILE or 0x40
local REACT_FRIENDLY = COMBATLOG_OBJECT_REACTION_FRIENDLY or 0x10

local db
local myFaction, enemyFaction
local inWG, inNorthrend = false, nil
local battle = false
local phase = "idle"       -- "idle" | "premade" | "battle" | "postbattle" | "hunting"
local combatLogActive = false
local lastRemaining
local testMode = false

local landmarks = {}       -- key -> textureIndex
local haveBaseline = false
local workshopOwner = {}   -- key -> faction that last held the workshop
local towerSteps = {}      -- key -> icon changes seen (fallback for unknown icons)
local seenHostile, seenFriendly = {}, {}
local lastGunnerYell = 0
local lastWorldState, lastWorldStateVeh, lastWorldStateTime = nil, nil, 0
local lastMetaTime = 0
local lastWaitLogged
local pendingAlerts = {}
local warnings = {}        -- { { msg, author, time, norm, isCountdown }, ... } newest first (max 3)
local preBattleWarnings = {} -- buffered premade RWs flushed at battle|start
local inviteTime, inviteWarned = nil, false
local sessionStartHK, sessionStartHonor, sessionDeaths = nil, nil, 0

local panel, gunner, optionsPanel
local events = CreateFrame("Frame")

------------------------------------------------------------------------
-- helpers

local function Print(msg)
	DEFAULT_CHAT_FRAME:AddMessage("|cff66ccffWGA:|r " .. tostring(msg))
end

local function Log(kind, data)
	if not db or not db.record then return end
	local log = db.log
	if #log >= LOG_MAX then tremove(log, 1) end
	log[#log + 1] = date("%H:%M:%S") .. "|" .. kind .. "|" .. tostring(data)
end

local function Alert(msg, color)
	local a = db and db.alerts
	if not a or a.banner then
		if RaidNotice_AddMessage and RaidWarningFrame then
			RaidNotice_AddMessage(RaidWarningFrame, msg, color or ChatTypeInfo["RAID_WARNING"])
		end
	end
	if not a or a.sound then
		PlaySound("RaidWarning")
	end
	if not a or a.chat then
		Print(msg)
	end
end

local function ResetAlertDefaults()
	local pb = {}
	for k, v in pairs(PRE_BATTLE_DEFAULTS) do pb[k] = v end
	db.alerts = {
		workshops = true,
		towers = true,
		walls = true,
		invite = true,
		banner = true,
		chat = true,
		sound = true,
		preBattle = pb,
		customPreBattle = "",
	}
end

local function InitSettings()
	if type(db.alerts) ~= "table" then
		ResetAlertDefaults()
		return
	end
	local a = db.alerts
	if a.workshops == nil then a.workshops = true end
	if a.towers == nil then a.towers = true end
	if a.walls == nil then a.walls = true end
	if a.invite == nil then a.invite = true end
	if a.banner == nil then a.banner = true end
	if a.chat == nil then a.chat = true end
	if a.sound == nil then a.sound = true end
	if type(a.preBattle) ~= "table" then a.preBattle = {} end
	for k, v in pairs(PRE_BATTLE_DEFAULTS) do
		if a.preBattle[k] == nil then a.preBattle[k] = v end
	end
	if a.customPreBattle == nil then a.customPreBattle = "" end
end

local function ParseCustomPreBattle(str)
	local out = {}
	if type(str) ~= "string" or str == "" then return out end
	for tok in string.gmatch(str, "[^,%s;]+") do
		local m = tonumber(tok)
		if m and m >= 1 and m <= 180 then
			out[#out + 1] = floor(m * 60 + 0.5)
		end
	end
	return out
end

local function FormatTime(s)
	s = floor(s)
	if s >= 3600 then
		return format("%d:%02d:%02d", s / 3600, (s % 3600) / 60, s % 60)
	end
	return format("%d:%02d", s / 60, s % 60)
end

local function BuffStacks(name)
	if not name then return nil end
	local found, _, _, count = UnitBuff("player", name)
	if not found then return nil end
	if not count or count < 1 then count = 1 end
	return count
end

local function MatchesAny(name, list)
	for i = 1, #list do
		if strfind(name, list[i], 1, true) then return true end
	end
	return false
end

local function CountRecent(t, now)
	local n = 0
	for guid, seen in pairs(t) do
		if now - seen > SEEN_WINDOW then
			t[guid] = nil
		else
			n = n + 1
		end
	end
	return n
end

------------------------------------------------------------------------
-- zone / owner / timer

local function UpdateZone()
	inWG = (GetRealZoneText() == ZONE_NAME)
	if WorldMapFrame and WorldMapFrame:IsShown() then
		inNorthrend = nil      -- the displayed map may not be ours; unknown
	else
		SetMapToCurrentZone()
		inNorthrend = (GetCurrentMapContinent() == NORTHREND)
	end
end

local function UpdateOwner(wait)
	-- Only infer between battles: the buff belongs to the side holding the fortress.
	if not (wait and wait > 0) then return end
	if UnitIsDeadOrGhost("player") then return end
	local owner
	if BuffStacks(SPELL_ESSENCE) then
		owner = myFaction
	elseif (inWG or inNorthrend) and not IsInInstance() then
		owner = enemyFaction
	end
	if owner then
		if db.owner ~= owner then Log("owner", owner) end
		db.owner = owner
		db.ownerTime = time()
	end
end

local function CheckPreBattle(remaining, isPremade)
	if lastRemaining and lastRemaining - remaining < 5 then
		local a = db.alerts
		local pb = a.preBattle
		local fired = {}
		for i = 1, #PRE_BATTLE_PRESETS do
			local t = PRE_BATTLE_PRESETS[i]
			if pb[t] and lastRemaining > t and remaining <= t then
				fired[t] = true
				Alert("Wintergrasp battle in " .. FormatTime(t))
			end
		end
		local custom = ParseCustomPreBattle(a.customPreBattle)
		for i = 1, #custom do
			local t = custom[i]
			if not fired[t] and lastRemaining > t and remaining <= t then
				fired[t] = true
				Alert("Wintergrasp battle in " .. FormatTime(t))
			end
		end
		if isPremade then
			for i = 1, #PRE_BATTLE_PREMADE_PRESETS do
				local t = PRE_BATTLE_PREMADE_PRESETS[i]
				if pb[t] and lastRemaining > t and remaining <= t then
					Alert("Wintergrasp battle in " .. t .. "s!", INFO)
				end
			end
		end
	end
	lastRemaining = remaining
end

------------------------------------------------------------------------
-- raid warnings (last 3 deduplicated + pre-battle buffer) & session stats

local function IsCountdownWarning(norm)
	if strlen(norm) > 18 then return false end
	if strmatch(norm, "^%d+s?$") or strmatch(norm, "^%d+%.+$") then return true end
	if strmatch(norm, "^pull%s+in%s+%d+") or strmatch(norm, "^pull%s+%d+") then return true end
	return false
end

local function SanitizeLogText(s)
	s = gsub(strtrim(tostring(s or "")), "[|\r\n]+", " ")
	if strlen(s) > 200 then s = strsub(s, 1, 200) end
	return s
end

local function PushWarning(msg, author)
	local clean = strtrim(tostring(msg or ""))
	if clean == "" then return end
	local norm = gsub(strlower(clean), "%s+", " ")
	local now = GetTime()
	local isCd = IsCountdownWarning(norm)

	-- Deduplicate identical order: move to top with refreshed timestamp
	local replaced = false
	for i = 1, #warnings do
		if warnings[i].norm == norm then
			tremove(warnings, i)
			tinsert(warnings, 1, { msg = clean, author = author or "?", time = now, norm = norm, isCountdown = isCd })
			replaced = true
			break
		end
	end

	if not replaced then
		if isCd and warnings[1] and warnings[1].isCountdown then
			warnings[1] = { msg = clean, author = author or "?", time = now, norm = norm, isCountdown = true }
		else
			tinsert(warnings, 1, { msg = clean, author = author or "?", time = now, norm = norm, isCountdown = isCd })
			while #warnings > WARNING_MAX do
				tremove(warnings)
			end
		end
	end

	-- Record non-countdown tactical orders for AI battle summary
	if not isCd then
		local logMsg = SanitizeLogText(clean)
		local logAuthor = SanitizeLogText(author or "?")
		if battle then
			Log("rw", logAuthor .. "|" .. logMsg)
		elseif phase == "premade" then
			local entry = { author = logAuthor, msg = logMsg, time = now }
			if #preBattleWarnings >= PRE_RW_MAX then tremove(preBattleWarnings, 1) end
			preBattleWarnings[#preBattleWarnings + 1] = entry
		end
	end
end

local function AppendWarnings(lines, t)
	if #warnings == 0 then return end
	local top = warnings[1]
	lines[#lines + 1] = format("|cffff7f00RW %s (%s ago):|r\n|cffffffff%s|r",
		top.author or "?", FormatTime(t - top.time), top.msg)
	for i = 2, #warnings do
		local w = warnings[i]
		local short = w.msg
		if strlen(short) > 48 then short = strsub(short, 1, 45) .. "..." end
		lines[#lines + 1] = format("|cffaaaaaa· %s (%s)|r", short, FormatTime(t - w.time))
	end
end

local function StartSessionStats()
	local hk = GetPVPLifetimeStats and GetPVPLifetimeStats() or 0
	local honor = GetHonorCurrency and GetHonorCurrency() or 0
	sessionStartHK = hk
	sessionStartHonor = honor
	sessionDeaths = 0
end

local function ResetSessionStats()
	sessionStartHK = nil
	sessionStartHonor = nil
	sessionDeaths = 0
end

local function GetSessionStats()
	if not sessionStartHK then return 0, 0, 0 end
	local hk = (GetPVPLifetimeStats and GetPVPLifetimeStats() or sessionStartHK) - sessionStartHK
	local honor = (GetHonorCurrency and GetHonorCurrency() or sessionStartHonor) - sessionStartHonor
	if hk < 0 then hk = 0 end
	if honor < 0 then honor = 0 end
	return hk, sessionDeaths, honor
end

local function UpdateInviteWatch(t)
	local visible = StaticPopup_Visible and StaticPopup_Visible("BFMGR_INVITED_TO_ENTER")
	if visible then
		if not inviteTime then
			inviteTime = t
			inviteWarned = false
		end
		local elapsed = t - inviteTime
		if elapsed >= INVITE_WARN_DELAY and not inviteWarned then
			inviteWarned = true
			if db.alerts.invite then
				Alert("JOIN NOW! Click Accept!", BAD)
				if db.alerts.sound then PlaySound("ReadyCheck") end
			end
		end
		local left = INVITE_DURATION - floor(elapsed)
		if left < 0 then left = 0 end
		return left
	else
		inviteTime = nil
		inviteWarned = false
		return nil
	end
end

------------------------------------------------------------------------
-- landmarks (workshops, towers)

local function ResetBattleState()
	wipe(landmarks)
	wipe(seenHostile)
	wipe(seenFriendly)
	haveBaseline = false
	wipe(workshopOwner)
	wipe(towerSteps)
	wipe(pendingAlerts)
	lastWorldState = nil
	lastWorldStateVeh = nil
	lastWorldStateTime = 0
end

local function TowerState(key, tex)
	if TOWER_INTACT[tex] then return 0 end
	if TOWER_DAMAGED[tex] then return 1 end
	if TOWER_DESTROYED[tex] then return 2 end
	local steps = towerSteps[key] or 0     -- unknown icon: intact > damaged > destroyed
	if steps > 2 then steps = 2 end
	return steps
end

-- Landmark alerts wait for the next refresh (under a second): the icons reset
-- a moment before the battle is reported over, and that reset is not news.
local function Queue(msg, color)
	pendingAlerts[#pendingAlerts + 1] = { msg, color }
end

local function FlushAlerts()
	for i = 1, #pendingAlerts do
		Alert(pendingAlerts[i][1], pendingAlerts[i][2])
	end
	wipe(pendingAlerts)
end

local function LandmarkChanged(key, name, old, tex, x)
	local short = gsub(name, " Vehicle", "")
	local a = db.alerts
	if strfind(name, "Workshop", 1, true) then
		local newOwner = WORKSHOP_OWNER[tex]
		if newOwner then
			workshopOwner[key] = newOwner
			-- a capture always passes through grey; a direct flip is the end-of-battle reset
			if a.workshops and not WORKSHOP_OWNER[old] then
				if newOwner == myFaction then
					Queue(short .. ": OURS", GOOD)
				else
					Queue(short .. ": LOST to " .. newOwner, BAD)
				end
			end
		elseif a.workshops then
			if tex == WORKSHOP_CONTESTED then
				local prev = WORKSHOP_OWNER[old] or workshopOwner[key]
				if prev == myFaction then
					Queue(short .. ": UNDER ATTACK (grey)", BAD)
				elseif prev then
					Queue(short .. ": we are capturing (grey)", GOOD)
				else
					Queue(short .. ": contested (grey)", INFO)
				end
			else
				Queue(short .. ": changed", INFO)
			end
		end
	elseif strfind(name, "Tower", 1, true) then
		towerSteps[key] = (towerSteps[key] or 0) + 1
		local state = TowerState(key, tex)
		if a.towers and state > 0 then
			-- southern towers belong to the attackers, fortress towers to the defenders
			local south = MatchesAny(name, SOUTH_TOWERS)
			local defending = (db.owner == myFaction)
			local mine = (south and not defending) or (not south and defending)
			Queue(short .. (state == 2 and ": DESTROYED" or ": damaged"), mine and BAD or GOOD)
		end
	elseif a.walls and WALL_DESTROYED[tex] and (strfind(name, "Wall", 1, true) or strfind(name, "Gate", 1, true)) then
		local side = (x < 0.49 and " (west)") or (x > 0.51 and " (east)") or " (center)"
		local what = strfind(name, "Gate", 1, true) and "Fortress GATE DESTROYED" or ("Fortress wall BREACHED" .. side)
		Queue(what, (db.owner == myFaction) and BAD or GOOD)
	end
end

local function ScanLandmarks()
	if GetMapInfo() ~= MAP_FILE then return end
	local n = GetNumMapLandmarks()
	if not n or n == 0 then return end
	local first = not haveBaseline
	for i = 1, n do
		local name, desc, tex, x, y = GetMapLandmarkInfo(i)
		if name and tex then
			local key = name .. "@" .. floor((x or 0) * 100) .. "," .. floor((y or 0) * 100)
			local old = landmarks[key]
			if old == nil then
				landmarks[key] = tex
				if WORKSHOP_OWNER[tex] then workshopOwner[key] = WORKSHOP_OWNER[tex] end
				Log("lm+", key .. "|" .. tex .. "|" .. (desc or ""))
			elseif old ~= tex then
				landmarks[key] = tex
				Log("lm", key .. "|" .. old .. ">" .. tex .. "|" .. (desc or ""))
				if not first then LandmarkChanged(key, name, old, tex, x or 0.5) end
			end
		end
	end
	haveBaseline = true
end

local function TowerCounts()
	local down, damaged = 0, 0
	for key, tex in pairs(landmarks) do
		if MatchesAny(key, SOUTH_TOWERS) then
			local state = TowerState(key, tex)
			if state == 2 then down = down + 1 elseif state == 1 then damaged = damaged + 1 end
		end
	end
	return down, damaged
end

local function WorkshopCounts()
	local count = { Alliance = 0, Horde = 0 }
	local grey = 0
	for key, tex in pairs(landmarks) do
		if strfind(key, "Workshop", 1, true) then
			local owner = WORKSHOP_OWNER[tex]
			if owner then
				count[owner] = count[owner] + 1
			elseif tex == WORKSHOP_CONTESTED then
				grey = grey + 1
			end
		end
	end
	return count, grey
end

-- Zone world states: "Vehicles: n/max" per faction, "<Faction> Controlled", "Time Remaining: mm:ss"
local function ReadWorldState()
	local vehicles, owner, timeLeft = {}, nil, nil
	for i = 1, GetNumWorldStateUI() do
		local _, state, text, icon = GetWorldStateUIInfo(i)
		if text then
			local v = strmatch(text, "^Vehicles: (%d+/%d+)")
			if v and icon then
				if strfind(icon, "Alliance", 1, true) then
					vehicles.Alliance = v
				elseif strfind(icon, "Horde", 1, true) then
					vehicles.Horde = v
				end
			elseif state == 1 then
				local who = strmatch(text, "^(%a+) Controlled")
				if who == "Alliance" or who == "Horde" then owner = who end
				timeLeft = strmatch(text, "^Time Remaining: (%d+:%d+)") or timeLeft
			end
		end
	end
	return vehicles, owner, timeLeft
end

------------------------------------------------------------------------
-- recording of raw server data (to map icons / world states later)

local function LogWorldState()
	if not db.record or not inWG then return end
	local now = GetTime()
	local elapsed = now - lastWorldStateTime
	if elapsed < WS_VEHICLE_THROTTLE then return end
	local parts, vehParts = {}, {}
	for i = 1, GetNumWorldStateUI() do
		local uiType, state, text, icon = GetWorldStateUIInfo(i)
		parts[#parts + 1] = i .. ":" .. tostring(uiType) .. ":" .. tostring(state) .. ":" .. tostring(text) .. ":" .. tostring(icon)
		if text and strfind(text, "^Vehicles:") then
			vehParts[#vehParts + 1] = i .. ":" .. text .. ":" .. tostring(icon)
		end
	end
	local s = table.concat(parts, " ; ")
	local vehKey = table.concat(vehParts, "|")
	local vehChanged = (vehKey ~= lastWorldStateVeh)
	if not vehChanged and elapsed < WS_HEARTBEAT then return end
	if s ~= lastWorldState then
		lastWorldState = s
		lastWorldStateVeh = vehKey
		lastWorldStateTime = now
		Log("ws", s)
	end
end

------------------------------------------------------------------------
-- GUNNER button

-- True when the vehicle has an empty gunner seat and I am alone in it.
-- Seat types as recorded: Siege Engine = Root, None, None, Child (the gunner);
-- Demolisher = Root, None, None (no gunner). Anyone already aboard can move
-- to the gunner seat, so there is nothing to yell for then.
local function NeedGunner()
	if not UnitInVehicle("player") then return false end
	local occupied, freeGunner = 0, false
	for i = 1, (UnitVehicleSeatCount("player") or 0) do
		local control, occupant = UnitVehicleSeatInfo("player", i)
		if occupant and occupant ~= "" then
			occupied = occupied + 1
		elseif control == "Child" then
			freeGunner = true
		end
	end
	return freeGunner and occupied <= 1
end

local function UpdateGunner()
	if not gunner then return end
	if testMode then
		gunner:SetText("GUNNER (test)")
		gunner:Show()
		return
	end
	if inWG and NeedGunner() then
		gunner:SetText("GUNNER")
		gunner:Show()
	else
		gunner:Hide()
	end
end

local function GunnerClick()
	local now = GetTime()
	if now - lastGunnerYell < GUNNER_COOLDOWN then return end
	lastGunnerYell = now
	if testMode then
		Print("test: would yell GUNNER")
		return
	end
	SendChatMessage("GUNNER", "YELL")
end

------------------------------------------------------------------------
-- panel

local function OwnerText(inBattle)
	local owner = db.owner
	if not owner then return "|cffaaaaaaunknown|r" end
	local s = (ICON[owner] or "") .. " " .. (COLOR[owner] or "") .. owner .. "|r"
	if not inBattle and (not db.ownerTime or time() - db.ownerTime > 300) then
		s = s .. " |cffaaaaaa(last known)|r"
	end
	return s
end

local function RaidSummary()
	local n = GetNumRaidMembers()
	if n == 0 then return 0, nil, 0, 0, 0 end
	local me = UnitName("player")
	local myGroup, inWGCount, deadCount, offlineCount = nil, 0, 0, 0
	for i = 1, n do
		local name, _, subgroup, _, _, _, zone, online, isDead = GetRaidRosterInfo(i)
		if name == me then myGroup = subgroup end
		if not online then
			offlineCount = offlineCount + 1
		else
			if zone == ZONE_NAME then inWGCount = inWGCount + 1 end
			if isDead then deadCount = deadCount + 1 end
		end
	end
	return n, myGroup, inWGCount, deadCount, offlineCount
end

local function AppendRaidLines(lines, n, group, inWGCount, deadCount, offlineCount)
	if n > 0 then
		lines[#lines + 1] = format("Raid: |cffffffff%d/40|r   My group: |cffffffff%s|r", n, group or "?")
		local extra = ""
		if deadCount > 0 and offlineCount > 0 then
			extra = format(" |cffaaaaaa(%d dead, %d off)|r", deadCount, offlineCount)
		elseif deadCount > 0 then
			extra = format(" |cffaaaaaa(%d dead)|r", deadCount)
		elseif offlineCount > 0 then
			extra = format(" |cffaaaaaa(%d off)|r", offlineCount)
		end
		lines[#lines + 1] = format("In WG: |cffffffff%d/%d|r%s", inWGCount, n, extra)
	else
		lines[#lines + 1] = "Raid: |cffff4040not in a raid|r"
	end
end

local function PartySummary()
	local p = GetNumPartyMembers()
	if p == 0 then return 0, nil, 0, 0 end
	local total = p + 1
	local checkMap = (GetMapInfo() == MAP_FILE)
	local inWGCount = checkMap and (inWG and 1 or 0) or nil
	local deadCount = UnitIsDeadOrGhost("player") and 1 or 0
	local offlineCount = 0
	for i = 1, p do
		local unit = "party" .. i
		if not UnitIsConnected(unit) then
			offlineCount = offlineCount + 1
		else
			if UnitIsDeadOrGhost(unit) then deadCount = deadCount + 1 end
			if checkMap then
				local x, y = GetPlayerMapPosition(unit)
				if (x and x > 0) or (y and y > 0) then
					inWGCount = inWGCount + 1
				end
			end
		end
	end
	return total, inWGCount, deadCount, offlineCount
end

local function AppendPartyLines(lines, total, inWGCount, deadCount, offlineCount)
	local extra = ""
	if deadCount > 0 and offlineCount > 0 then
		extra = format(" |cffaaaaaa(%d dead, %d off)|r", deadCount, offlineCount)
	elseif deadCount > 0 then
		extra = format(" |cffaaaaaa(%d dead)|r", deadCount)
	elseif offlineCount > 0 then
		extra = format(" |cffaaaaaa(%d off)|r", offlineCount)
	end
	lines[#lines + 1] = format("Party: |cffffffff%d/5|r%s", total, extra)
	if inWGCount then
		lines[#lines + 1] = format("In WG: |cffffffff%d/%d|r", inWGCount, total)
	end
end

local function RecordUnit(unit)
	if not combatLogActive or not myFaction or not UnitExists(unit) or not UnitIsPlayer(unit) then return end
	local guid = UnitGUID(unit)
	if not guid then return end
	local faction = UnitFactionGroup(unit)
	if faction == enemyFaction then
		seenHostile[guid] = GetTime()
	elseif faction == myFaction then
		seenFriendly[guid] = GetTime()
	end
end

local function SetCombatLogActive(want)
	if want == combatLogActive then return end
	combatLogActive = want
	if want then
		if CombatLogClearEntries then CombatLogClearEntries() end
		events:RegisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
		events:RegisterEvent("PLAYER_TARGET_CHANGED")
		events:RegisterEvent("UPDATE_MOUSEOVER_UNIT")
	else
		events:UnregisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
		events:UnregisterEvent("PLAYER_TARGET_CHANGED")
		events:UnregisterEvent("UPDATE_MOUSEOVER_UNIT")
		wipe(seenHostile)
		wipe(seenFriendly)
	end
end

local function Refresh()
	if not db then return end
	if not myFaction then
		myFaction = UnitFactionGroup("player")
		if not myFaction then return end
		enemyFaction = (myFaction == "Alliance") and "Horde" or "Alliance"
	end
	local now = time()
	local t = GetTime()
	local wait = GetWintergraspWaitTime()
	if wait and wait <= 0 then wait = nil end

	if wait ~= lastWaitLogged and (wait == nil or lastWaitLogged == nil) then
		Log("wait", tostring(wait) .. "|inWG=" .. tostring(inWG))
	end
	lastWaitLogged = wait

	local n, group, inWGCount, deadCount, offlineCount = RaidSummary()
	local partyN, partyInWG, partyDead, partyOff
	if n == 0 then
		partyN, partyInWG, partyDead, partyOff = PartySummary()
	else
		partyN = 0
	end
	local newPhase
	if inWG and not wait then
		newPhase = "battle"
	elseif inWG and n > 0 and wait and wait < 3600 then
		newPhase = "premade"
	elseif inWG and n > 0 and wait and wait >= 3600 then
		newPhase = "postbattle"
	elseif inWG and n == 0 and partyN > 0 and wait then
		newPhase = "hunting"
	else
		newPhase = "idle"
	end

	if wait then
		db.nextBattle = now + wait
		CheckPreBattle(wait, newPhase == "premade")
	else
		lastRemaining = nil
	end
	local vehicles, wsOwner, timeLeft
	if inWG then
		vehicles, wsOwner, timeLeft = ReadWorldState()
	end
	if wsOwner then
		if db.owner ~= wsOwner then Log("owner", wsOwner .. " (ws)") end
		db.owner = wsOwner
		db.ownerTime = now
	else
		UpdateOwner(wait)
	end

	SetCombatLogActive(newPhase ~= "idle")

	if newPhase ~= phase then
		local prevPhase = phase
		phase = newPhase
		if newPhase == "idle" then
			ResetSessionStats()
		elseif newPhase == "hunting" then
			StartSessionStats()
		elseif newPhase == "postbattle" and not sessionStartHK then
			StartSessionStats()
		end
	end

	local nowBattle = (newPhase == "battle")
	if nowBattle ~= battle then
		battle = nowBattle
		ResetBattleState()
		if battle then
			StartSessionStats()
			lastMetaTime = 0
			Log("battle", "start|" .. now .. "|" .. (myFaction or "?"))
			for i = 1, #preBattleWarnings do
				local w = preBattleWarnings[i]
				if t - w.time <= PRE_RW_WINDOW then
					Log("pre-rw", w.author .. "|" .. w.msg)
				end
			end
			wipe(preBattleWarnings)
		else
			local hk, deaths, honor = GetSessionStats()
			Log("stats", format("hk=%d|deaths=%d|honor=%d", hk, deaths, honor))
			Log("battle", "end|" .. now)
			if db.record then
				Print("battle recorded — /reload and upload at wow.ciemnosc.com/report")
			end
		end
	end

	local inviteLeft = UpdateInviteWatch(t)
	local lines = {}

	if inviteLeft ~= nil then
		lines[#lines + 1] = format("|cffff2020JOIN NOW! Click Accept (%ds)|r", inviteLeft)
	end

	if phase == "battle" then
		FlushAlerts()
		lines[#lines + 1] = "|cffffd100Wintergrasp|r  |cff40ff40BATTLE|r" .. (timeLeft and ("  |cffffffff" .. timeLeft .. "|r") or "")
		lines[#lines + 1] = "Defender: " .. OwnerText(true)

		if not (WorldMapFrame and WorldMapFrame:IsShown()) and GetMapInfo() ~= MAP_FILE then
			SetMapToCurrentZone()
		end
		ScanLandmarks()
		LogWorldState()

		AppendRaidLines(lines, n, group, inWGCount, deadCount, offlineCount)

		local down, damaged = TowerCounts()
		lines[#lines + 1] = format("Towers down: |cffffffff%d/3|r%s", down,
			damaged > 0 and (" (" .. damaged .. " damaged)") or "")

		local shops, grey = WorkshopCounts()
		lines[#lines + 1] = format("Workshops: %s%d|r / %s%d|r%s",
			COLOR.Alliance, shops.Alliance, COLOR.Horde, shops.Horde,
			grey > 0 and (" / |cffaaaaaa" .. grey .. " grey|r") or "")

		if vehicles and (vehicles.Alliance or vehicles.Horde) then
			lines[#lines + 1] = format("Vehicles: %s%s|r / %s%s|r",
				COLOR.Alliance, vehicles.Alliance or "?", COLOR.Horde, vehicles.Horde or "?")
		end

		local ten = BuffStacks(SPELL_TENACITY) or 0
		lines[#lines + 1] = "Tenacity: |cffffffff" .. ten .. "|r"

		local rank = "none (no vehicles)"
		for i = 1, #RANKS do
			if BuffStacks(RANKS[i][1]) then rank = RANKS[i][2] break end
		end
		lines[#lines + 1] = "Rank: |cffffffff" .. rank .. "|r"

		local friendly, hostile = CountRecent(seenFriendly, t), CountRecent(seenHostile, t)
		lines[#lines + 1] = format("Nearby (2 min): %s%d|r vs %s%d|r",
			COLOR[myFaction] or "", friendly, COLOR[enemyFaction] or "", hostile)

		if t - lastMetaTime >= META_INTERVAL then
			lastMetaTime = t
			Log("meta", format("raid=%d|inWG=%d|ten=%d|near=%d/%d", n, inWGCount, ten, friendly, hostile))
		end

		AppendWarnings(lines, t)
	elseif phase == "premade" then
		lines[#lines + 1] = "|cffffd100Wintergrasp|r  |cff66ccffPREMADE|r  |cffffffff" .. FormatTime(wait) .. "|r"
		local role = ""
		if db.owner then
			role = (db.owner == myFaction) and " |cff40ff40(Defending)|r" or " |cffff9900(Attacking)|r"
		end
		lines[#lines + 1] = "Defender: " .. OwnerText(false) .. role
		AppendRaidLines(lines, n, group, inWGCount, deadCount, offlineCount)

		local friendly, hostile = CountRecent(seenFriendly, t), CountRecent(seenHostile, t)
		lines[#lines + 1] = format("Nearby (2 min): %s%d|r vs %s%d|r",
			COLOR[myFaction] or "", friendly, COLOR[enemyFaction] or "", hostile)

		AppendWarnings(lines, t)
	elseif phase == "postbattle" then
		lines[#lines + 1] = "|cffffd100Wintergrasp|r  |cffffaa40POST-BATTLE|r  |cffffffff" .. FormatTime(wait) .. "|r"
		lines[#lines + 1] = "Owner: " .. OwnerText(false)
		AppendRaidLines(lines, n, group, inWGCount, deadCount, offlineCount)

		local hk, deaths, honor = GetSessionStats()
		lines[#lines + 1] = format("HK: |cffffffff%d|r   Deaths: |cffffffff%d|r   Honor: |cff40ff40+%d|r",
			hk, deaths, honor)

		local friendly, hostile = CountRecent(seenFriendly, t), CountRecent(seenHostile, t)
		lines[#lines + 1] = format("Nearby (2 min): %s%d|r vs %s%d|r",
			COLOR[myFaction] or "", friendly, COLOR[enemyFaction] or "", hostile)

		AppendWarnings(lines, t)
	elseif phase == "hunting" then
		lines[#lines + 1] = "|cffffd100Wintergrasp|r  |cffff5555HUNTING|r  |cffffffff" .. FormatTime(wait) .. "|r"
		lines[#lines + 1] = "Owner: " .. OwnerText(false)
		AppendPartyLines(lines, partyN, partyInWG, partyDead, partyOff)

		local hk, deaths, honor = GetSessionStats()
		lines[#lines + 1] = format("HK: |cffffffff%d|r   Deaths: |cffffffff%d|r   Honor: |cff40ff40+%d|r",
			hk, deaths, honor)

		local friendly, hostile = CountRecent(seenFriendly, t), CountRecent(seenHostile, t)
		lines[#lines + 1] = format("Nearby (2 min): %s%d|r vs %s%d|r",
			COLOR[myFaction] or "", friendly, COLOR[enemyFaction] or "", hostile)
	else
		local timer
		if wait then
			timer = "|cffffffff" .. FormatTime(wait) .. "|r"
		elseif db.nextBattle and db.nextBattle > now then
			timer = "|cffffffff~" .. FormatTime(db.nextBattle - now) .. "|r"
		elseif db.nextBattle and now - db.nextBattle < 1800 then
			timer = "|cff40ff40battle in progress?|r"
		else
			timer = "|cffaaaaaaunknown|r"
		end
		lines[#lines + 1] = "|cffffd100Wintergrasp|r  " .. timer
		if db.owner then
			lines[#lines + 1] = OwnerText()
		end
	end

	panel.text:SetText(table.concat(lines, "\n"))
	panel:SetHeight(math.max(24, panel.text:GetHeight() + 16))
	UpdateGunner()
end

local function ApplySize()
	local w = db.width or DEFAULT_WIDTH
	if w < MIN_WIDTH then w = MIN_WIDTH elseif w > MAX_WIDTH then w = MAX_WIDTH end
	panel:SetWidth(w)
	panel.text:SetWidth(w - 16)
	gunner:SetWidth(w)
	panel:SetHeight(math.max(24, panel.text:GetHeight() + 16))
end

local function ApplyScale()
	local s = db.scale or DEFAULT_SCALE
	if s < MIN_SCALE then s = MIN_SCALE elseif s > MAX_SCALE then s = MAX_SCALE end
	panel:SetScale(s)
end

local function ApplyPosition()
	panel:ClearAllPoints()
	local p = db.pos
	if p then
		panel:SetPoint(p[1], UIParent, p[2], p[3], p[4])
	else
		panel:SetPoint("TOP", UIParent, "TOP", 0, -120)
	end
end

local function CreatePanel()
	panel = CreateFrame("Frame", "WintergraspAssistFrame", UIParent)
	panel:SetWidth(DEFAULT_WIDTH)
	panel:SetHeight(40)
	panel:SetFrameStrata("MEDIUM")
	panel:SetClampedToScreen(true)
	panel:SetBackdrop({
		bgFile = "Interface\\Tooltips\\UI-Tooltip-Background",
		edgeFile = "Interface\\Tooltips\\UI-Tooltip-Border",
		tile = true, tileSize = 16, edgeSize = 12,
		insets = { left = 3, right = 3, top = 3, bottom = 3 },
	})
	panel:SetBackdropColor(0, 0, 0, 0.75)
	panel:EnableMouse(true)
	panel:SetMovable(true)
	panel:SetResizable(true)
	panel:SetMinResize(MIN_WIDTH, 24)
	panel:SetMaxResize(MAX_WIDTH, 600)
	panel:RegisterForDrag("LeftButton")
	panel:SetScript("OnDragStart", function(self)
		if not db.locked then self:StartMoving() end
	end)
	panel:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local point, _, relPoint, x, y = self:GetPoint()
		db.pos = { point, relPoint, x, y }
	end)
	panel:SetScript("OnSizeChanged", function(self, w)
		if self.text and w and w >= MIN_WIDTH then
			self.text:SetWidth(w - 16)
			if gunner then gunner:SetWidth(w) end
			local h = math.max(24, self.text:GetHeight() + 16)
			if math.abs(self:GetHeight() - h) > 0.5 then
				self:SetHeight(h)
			end
		end
	end)

	local text = panel:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	text:SetPoint("TOPLEFT", panel, "TOPLEFT", 8, -8)
	text:SetWidth(DEFAULT_WIDTH - 16)
	text:SetJustifyH("LEFT")
	text:SetJustifyV("TOP")
	panel.text = text

	local grip = CreateFrame("Button", nil, panel)
	grip:SetWidth(14)
	grip:SetHeight(14)
	grip:SetPoint("BOTTOMRIGHT", panel, "BOTTOMRIGHT", -2, 2)
	grip:SetNormalTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Up")
	grip:SetHighlightTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Highlight")
	grip:SetPushedTexture("Interface\\ChatFrame\\UI-ChatIM-SizeGrabber-Down")
	grip:GetNormalTexture():SetAlpha(0.5)
	grip:SetScript("OnMouseDown", function(self, button)
		if button == "LeftButton" and not db.locked then
			panel:StartSizing("RIGHT")
		end
	end)
	grip:SetScript("OnMouseUp", function(self, button)
		if button == "LeftButton" and not db.locked then
			panel:StopMovingOrSizing()
			local w = math.floor(panel:GetWidth() + 0.5)
			if w < MIN_WIDTH then w = MIN_WIDTH elseif w > MAX_WIDTH then w = MAX_WIDTH end
			db.width = w
			ApplySize()
			local point, _, relPoint, x, y = panel:GetPoint()
			db.pos = { point, relPoint, x, y }
		end
	end)
	if db.locked then grip:Hide() end
	panel.grip = grip

	gunner = CreateFrame("Button", "WintergraspAssistGunner", panel, "UIPanelButtonTemplate")
	gunner:SetWidth(DEFAULT_WIDTH)
	gunner:SetHeight(34)
	gunner:SetPoint("TOP", panel, "BOTTOM", 0, -2)
	gunner:SetText("GUNNER")
	gunner:SetScript("OnClick", GunnerClick)
	gunner:Hide()

	local elapsed = 1
	panel:SetScript("OnUpdate", function(self, e)
		elapsed = elapsed + e
		if elapsed >= 1 then
			elapsed = 0
			Refresh()
		end
	end)

	ApplyScale()
	ApplySize()
	ApplyPosition()
	if db.shown then panel:Show() else panel:Hide() end
end

------------------------------------------------------------------------
-- options panel (Interface -> AddOns -> Wintergrasp Assist)

local function CreateOptionsPanel()
	local opt = CreateFrame("Frame", "WintergraspAssistOptionsPanel", UIParent)
	opt.name = "Wintergrasp Assist"
	optionsPanel = opt

	local title = opt:CreateFontString(nil, "ARTWORK", "GameFontNormalLarge")
	title:SetPoint("TOPLEFT", 16, -16)
	title:SetText("Wintergrasp Assist")

	local subtitle = opt:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
	subtitle:SetPoint("TOPLEFT", title, "BOTTOMLEFT", 0, -6)
	subtitle:SetText("Configure battle alerts, pre-battle countdowns, and alert output.")

	local checkboxes = {}
	local function AddCheck(id, label, x, y, getFn, setFn)
		local name = "WintergraspAssistOpt_" .. id
		local cb = CreateFrame("CheckButton", name, opt, "InterfaceOptionsCheckButtonTemplate")
		cb:SetPoint("TOPLEFT", opt, "TOPLEFT", x, y)
		_G[name .. "Text"]:SetText(label)
		cb:SetScript("OnClick", function(self)
			setFn(not not self:GetChecked())
		end)
		cb._get = getFn
		checkboxes[#checkboxes + 1] = cb
		return cb
	end

	local function AddHeader(text, y)
		local fs = opt:CreateFontString(nil, "ARTWORK", "GameFontNormal")
		fs:SetPoint("TOPLEFT", opt, "TOPLEFT", 16, y)
		fs:SetText(text)
		return fs
	end

	-- Battle alerts
	AddHeader("Battle Alerts", -66)
	AddCheck("Workshops", "Workshops (captured, lost, contested)", 16, -86,
		function() return db.alerts.workshops end,
		function(v) db.alerts.workshops = v end)
	AddCheck("Towers", "Towers (damaged, destroyed)", 300, -86,
		function() return db.alerts.towers end,
		function(v) db.alerts.towers = v end)
	AddCheck("Walls", "Fortress walls & gate breaches", 16, -112,
		function() return db.alerts.walls end,
		function(v) db.alerts.walls = v end)
	AddCheck("Invite", "Queue invite (JOIN NOW!)", 300, -112,
		function() return db.alerts.invite end,
		function(v) db.alerts.invite = v end)

	-- Pre-battle countdown warnings
	AddHeader("Pre-Battle Countdown Warnings", -150)
	AddCheck("PB1800", "30 min", 16, -170,
		function() return db.alerts.preBattle[1800] end,
		function(v) db.alerts.preBattle[1800] = v end)
	AddCheck("PB900", "15 min", 130, -170,
		function() return db.alerts.preBattle[900] end,
		function(v) db.alerts.preBattle[900] = v end)
	AddCheck("PB600", "10 min", 244, -170,
		function() return db.alerts.preBattle[600] end,
		function(v) db.alerts.preBattle[600] = v end)
	AddCheck("PB300", "5 min", 16, -196,
		function() return db.alerts.preBattle[300] end,
		function(v) db.alerts.preBattle[300] = v end)
	AddCheck("PB120", "2 min", 130, -196,
		function() return db.alerts.preBattle[120] end,
		function(v) db.alerts.preBattle[120] = v end)
	AddCheck("PB60", "1 min", 244, -196,
		function() return db.alerts.preBattle[60] end,
		function(v) db.alerts.preBattle[60] = v end)
	AddCheck("PB30", "30 sec (premade)", 16, -222,
		function() return db.alerts.preBattle[30] end,
		function(v) db.alerts.preBattle[30] = v end)
	AddCheck("PB15", "15 sec (premade)", 190, -222,
		function() return db.alerts.preBattle[15] end,
		function(v) db.alerts.preBattle[15] = v end)

	local customLabel = opt:CreateFontString(nil, "ARTWORK", "GameFontHighlightSmall")
	customLabel:SetPoint("TOPLEFT", opt, "TOPLEFT", 18, -254)
	customLabel:SetText("Custom minutes (comma-separated, e.g. 20, 3):")

	local customBox = CreateFrame("EditBox", "WintergraspAssistOpt_CustomPB", opt, "InputBoxTemplate")
	customBox:SetPoint("TOPLEFT", opt, "TOPLEFT", 24, -270)
	customBox:SetWidth(200)
	customBox:SetHeight(22)
	customBox:SetAutoFocus(false)
	customBox:SetMaxLetters(60)
	local function SaveCustom(self)
		db.alerts.customPreBattle = strtrim(self:GetText() or "")
	end
	customBox:SetScript("OnEnterPressed", function(self)
		SaveCustom(self)
		self:ClearFocus()
	end)
	customBox:SetScript("OnEditFocusLost", SaveCustom)
	customBox:SetScript("OnEscapePressed", function(self)
		self:SetText(db.alerts.customPreBattle or "")
		self:ClearFocus()
	end)

	-- Alert output channels
	AddHeader("Alert Output", -306)
	AddCheck("OutBanner", "Screen banner", 16, -326,
		function() return db.alerts.banner end,
		function(v) db.alerts.banner = v end)
	AddCheck("OutChat", "Chat message", 150, -326,
		function() return db.alerts.chat end,
		function(v) db.alerts.chat = v end)
	AddCheck("OutSound", "Sound", 284, -326,
		function() return db.alerts.sound end,
		function(v) db.alerts.sound = v end)

	-- Battle recording
	AddHeader("Battle Recording", -364)
	AddCheck("Record", "Record battles for wow.ciemnosc.com", 16, -384,
		function() return db.record end,
		function(v) db.record = v end)

	-- Test Alert button
	local testBtn = CreateFrame("Button", nil, opt, "UIPanelButtonTemplate")
	testBtn:SetPoint("TOPLEFT", opt, "TOPLEFT", 16, -424)
	testBtn:SetWidth(110)
	testBtn:SetHeight(24)
	testBtn:SetText("Test Alert")
	testBtn:SetScript("OnClick", function()
		Alert("Sunken Ring Workshop: OURS (test)", GOOD)
	end)

	opt.refresh = function()
		for i = 1, #checkboxes do
			checkboxes[i]:SetChecked(checkboxes[i]._get() and true or false)
		end
		customBox:SetText(db.alerts.customPreBattle or "")
	end

	opt.default = function()
		ResetAlertDefaults()
		db.record = true
		opt.refresh()
	end

	opt:SetScript("OnShow", opt.refresh)
	if InterfaceOptions_AddCategory then
		InterfaceOptions_AddCategory(opt)
	end
end

------------------------------------------------------------------------
-- events

local CHAT_EVENTS = {
	"CHAT_MSG_RAID_BOSS_EMOTE", "CHAT_MSG_RAID_BOSS_WHISPER", "CHAT_MSG_MONSTER_YELL",
	"CHAT_MSG_MONSTER_EMOTE", "CHAT_MSG_BG_SYSTEM_NEUTRAL", "CHAT_MSG_BG_SYSTEM_ALLIANCE",
	"CHAT_MSG_BG_SYSTEM_HORDE",
}

events:SetScript("OnEvent", function(self, event, ...)
	if event == "COMBAT_LOG_EVENT_UNFILTERED" then
		local _, _, srcGUID, _, srcFlags, dstGUID, _, dstFlags = ...
		if srcFlags and band(srcFlags, TYPE_PLAYER) ~= 0 then
			if band(srcFlags, REACT_HOSTILE) ~= 0 then
				seenHostile[srcGUID] = GetTime()
			elseif band(srcFlags, REACT_FRIENDLY) ~= 0 then
				seenFriendly[srcGUID] = GetTime()
			end
		end
		if dstFlags and band(dstFlags, TYPE_PLAYER) ~= 0 then
			if band(dstFlags, REACT_HOSTILE) ~= 0 then
				seenHostile[dstGUID] = GetTime()
			elseif band(dstFlags, REACT_FRIENDLY) ~= 0 then
				seenFriendly[dstGUID] = GetTime()
			end
		end
	elseif event == "PLAYER_TARGET_CHANGED" then
		RecordUnit("target")
	elseif event == "UPDATE_MOUSEOVER_UNIT" then
		RecordUnit("mouseover")
	elseif event == "CHAT_MSG_RAID_WARNING" then
		local msg, author = ...
		PushWarning(msg, author)
	elseif event == "PLAYER_DEAD" then
		if sessionStartHK then
			sessionDeaths = sessionDeaths + 1
		end
	elseif event == "BATTLEFIELD_MGR_ENTRY_INVITE" then
		inviteTime = GetTime()
		inviteWarned = false
	elseif event == "BATTLEFIELD_MGR_ENTERED" then
		inviteTime = nil
		inviteWarned = false
	elseif event == "WORLD_MAP_UPDATE" then
		if battle then ScanLandmarks() end
	elseif event == "UPDATE_WORLD_STATES" then
		if battle then LogWorldState() end
	elseif event == "UNIT_ENTERED_VEHICLE" or event == "UNIT_EXITED_VEHICLE" then
		if (...) == "player" then
			if event == "UNIT_ENTERED_VEHICLE" and inWG then
				local parts = {}
				for i = 1, (UnitVehicleSeatCount("player") or 0) do
					local control, occupant = UnitVehicleSeatInfo("player", i)
					parts[#parts + 1] = i .. ":" .. tostring(control) .. ":" .. tostring(occupant)
				end
				Log("seats", table.concat(parts, " "))
			end
			UpdateGunner()
		end
	elseif event == "VEHICLE_PASSENGERS_CHANGED" then
		UpdateGunner()
	elseif event == "ZONE_CHANGED_NEW_AREA" or event == "PLAYER_ENTERING_WORLD" then
		UpdateZone()
		if inWG and CombatLogClearEntries then CombatLogClearEntries() end
	elseif event == "ADDON_LOADED" then
		if (...) ~= ADDON then return end
		WintergraspAssistDB = WintergraspAssistDB or {}
		db = WintergraspAssistDB
		if db.shown == nil then db.shown = true end
		if db.record == nil then db.record = true end
		db.log = db.log or {}
		InitSettings()
		CreatePanel()
		CreateOptionsPanel()
		self:UnregisterEvent("ADDON_LOADED")
	else
		-- chat events: keep the raw server text while in the zone
		if inWG then Log(event, (...)) end
	end
end)

events:RegisterEvent("ADDON_LOADED")
events:RegisterEvent("PLAYER_ENTERING_WORLD")
events:RegisterEvent("ZONE_CHANGED_NEW_AREA")
events:RegisterEvent("CHAT_MSG_RAID_WARNING")
events:RegisterEvent("PLAYER_DEAD")
events:RegisterEvent("BATTLEFIELD_MGR_ENTRY_INVITE")
events:RegisterEvent("BATTLEFIELD_MGR_ENTERED")
events:RegisterEvent("WORLD_MAP_UPDATE")
events:RegisterEvent("UPDATE_WORLD_STATES")
events:RegisterEvent("UNIT_ENTERED_VEHICLE")
events:RegisterEvent("UNIT_EXITED_VEHICLE")
events:RegisterEvent("VEHICLE_PASSENGERS_CHANGED")
for i = 1, #CHAT_EVENTS do events:RegisterEvent(CHAT_EVENTS[i]) end

------------------------------------------------------------------------
-- slash commands

SLASH_WINTERGRASPASSIST1 = "/wga"
SlashCmdList["WINTERGRASPASSIST"] = function(msg)
	if not db then return end
	msg = strlower(strtrim(msg or ""))
	if msg == "" then
		db.shown = not db.shown
		if db.shown then panel:Show() else panel:Hide() end
	elseif msg == "lock" then
		db.locked = not db.locked
		if panel.grip then
			if db.locked then panel.grip:Hide() else panel.grip:Show() end
		end
		Print(db.locked and "panel locked" or "panel unlocked")
	elseif msg == "scale" or msg:sub(1, 6) == "scale " then
		local arg = strtrim(msg:sub(6))
		if arg == "" then
			Print(format("scale: %.2f (use /wga scale %.1f-%.1f)", db.scale or DEFAULT_SCALE, MIN_SCALE, MAX_SCALE))
		else
			local s = tonumber(arg)
			if not s then
				Print(format("usage: /wga scale %.1f-%.1f", MIN_SCALE, MAX_SCALE))
			else
				if s < MIN_SCALE then s = MIN_SCALE elseif s > MAX_SCALE then s = MAX_SCALE end
				db.scale = s
				ApplyScale()
				Print(format("scale set to %.2f", s))
			end
		end
	elseif msg == "reset" then
		db.pos = nil
		db.width = nil
		db.scale = nil
		ApplyScale()
		ApplySize()
		ApplyPosition()
		Print("panel position, width, and scale reset")
	elseif msg == "record" then
		db.record = not db.record
		Print("recording " .. (db.record and "ON" or "OFF") .. " (" .. #db.log .. " entries)")
	elseif msg == "clear" then
		wipe(db.log)
		Print("log cleared")
	elseif msg == "config" or msg == "options" then
		if optionsPanel and InterfaceOptionsFrame_OpenToCategory then
			InterfaceOptionsFrame_OpenToCategory(optionsPanel)
			InterfaceOptionsFrame_OpenToCategory(optionsPanel)
		end
	elseif msg == "test" then
		testMode = not testMode
		Print("GUNNER button test mode " .. (testMode and "ON (click does not yell)" or "OFF"))
		UpdateGunner()
	else
		Print("/wga - show/hide | config | lock | scale <0.6-2.0> | reset | record | clear | test")
	end
end
