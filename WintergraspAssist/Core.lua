-- Wintergrasp Assist (WoW 3.3.5a)
-- Out of battle: time to next battle and fortress owner.
-- In battle: raid size, own group, towers, Tenacity, rank, nearby player estimate,
-- GUNNER button while in a vehicle, alerts when a workshop or tower icon changes.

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
local PRE_BATTLE = { 900, 300, 60 }
local SEEN_WINDOW = 120
local GUNNER_COOLDOWN = 5
local LOG_MAX = 1000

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
local lastRemaining
local testMode = false

local landmarks = {}       -- key -> textureIndex
local haveBaseline = false
local workshopOwner = {}   -- key -> faction that last held the workshop
local towerSteps = {}      -- key -> icon changes seen (fallback for unknown icons)
local seenHostile, seenFriendly = {}, {}
local lastGunnerYell = 0
local lastWorldState, lastWorldStateTime = nil, 0
local lastWaitLogged
local pendingAlerts = {}
local lastWarning, lastWarningAuthor, lastWarningTime

local panel, gunner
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
	if RaidNotice_AddMessage and RaidWarningFrame then
		RaidNotice_AddMessage(RaidWarningFrame, msg, color or ChatTypeInfo["RAID_WARNING"])
	end
	PlaySound("RaidWarning")
	Print(msg)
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

local function CheckPreBattle(remaining)
	if lastRemaining and lastRemaining - remaining < 5 then
		for i = 1, #PRE_BATTLE do
			local t = PRE_BATTLE[i]
			if lastRemaining > t and remaining <= t then
				Alert("Wintergrasp battle in " .. FormatTime(t))
			end
		end
	end
	lastRemaining = remaining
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
	if strfind(name, "Workshop", 1, true) then
		local newOwner = WORKSHOP_OWNER[tex]
		if newOwner then
			workshopOwner[key] = newOwner
			-- a capture always passes through grey; a direct flip is the end-of-battle reset
			if not WORKSHOP_OWNER[old] then
				if newOwner == myFaction then
					Queue(short .. ": OURS", GOOD)
				else
					Queue(short .. ": LOST to " .. newOwner, BAD)
				end
			end
		elseif tex == WORKSHOP_CONTESTED then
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
	elseif strfind(name, "Tower", 1, true) then
		towerSteps[key] = (towerSteps[key] or 0) + 1
		local state = TowerState(key, tex)
		if state > 0 then
			-- southern towers belong to the attackers, fortress towers to the defenders
			local south = MatchesAny(name, SOUTH_TOWERS)
			local defending = (db.owner == myFaction)
			local mine = (south and not defending) or (not south and defending)
			Queue(short .. (state == 2 and ": DESTROYED" or ": damaged"), mine and BAD or GOOD)
		end
	elseif WALL_DESTROYED[tex] and (strfind(name, "Wall", 1, true) or strfind(name, "Gate", 1, true)) then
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
	if now - lastWorldStateTime < 30 then return end
	local parts = {}
	for i = 1, GetNumWorldStateUI() do
		local uiType, state, text, icon = GetWorldStateUIInfo(i)
		parts[#parts + 1] = i .. ":" .. tostring(uiType) .. ":" .. tostring(state) .. ":" .. tostring(text) .. ":" .. tostring(icon)
	end
	local s = table.concat(parts, " ; ")
	if s ~= lastWorldState then
		lastWorldState = s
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
	if not owner then return "|cffaaaaaaowner ?|r" end
	local s = (ICON[owner] or "") .. " " .. (COLOR[owner] or "") .. owner .. "|r"
	if not inBattle and (not db.ownerTime or time() - db.ownerTime > 300) then
		s = s .. " |cffaaaaaa(last known)|r"
	end
	return s
end

local function MyGroup()
	local n = GetNumRaidMembers()
	if n == 0 then return 0, nil end
	local me = UnitName("player")
	for i = 1, n do
		local name, _, subgroup = GetRaidRosterInfo(i)
		if name == me then return n, subgroup end
	end
	return n, nil
end

local function Refresh()
	if not db then return end
	if not myFaction then
		myFaction = UnitFactionGroup("player")
		if not myFaction then return end
		enemyFaction = (myFaction == "Alliance") and "Horde" or "Alliance"
	end
	local now = time()
	local wait = GetWintergraspWaitTime()
	if wait and wait <= 0 then wait = nil end

	if wait ~= lastWaitLogged and (wait == nil or lastWaitLogged == nil) then
		Log("wait", tostring(wait) .. "|inWG=" .. tostring(inWG))
	end
	lastWaitLogged = wait

	if wait then
		db.nextBattle = now + wait
		CheckPreBattle(wait)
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

	local nowBattle = inWG and not wait
	if nowBattle ~= battle then
		battle = nowBattle
		ResetBattleState()
		if battle then
			events:RegisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
			Log("battle", "start|" .. now .. "|" .. (myFaction or "?"))
		else
			events:UnregisterEvent("COMBAT_LOG_EVENT_UNFILTERED")
			Log("battle", "end|" .. now)
			if db.record then
				Print("battle recorded — /reload and run wg-upload to share")
			end
		end
	end

	local lines = {}
	if battle then
		FlushAlerts()
		lines[1] = "|cffffd100Wintergrasp|r  |cff40ff40BATTLE|r" .. (timeLeft and ("  |cffffffff" .. timeLeft .. "|r") or "")
		lines[2] = "Defender: " .. OwnerText(true)

		if not (WorldMapFrame and WorldMapFrame:IsShown()) and GetMapInfo() ~= MAP_FILE then
			SetMapToCurrentZone()
		end
		ScanLandmarks()
		LogWorldState()

		local n, group = MyGroup()
		if n > 0 then
			lines[#lines + 1] = format("Raid: |cffffffff%d/40|r   My group: |cffffffff%s|r", n, group or "?")
		else
			lines[#lines + 1] = "Raid: |cffff4040not in a raid|r"
		end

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

		local ten = BuffStacks(SPELL_TENACITY)
		lines[#lines + 1] = "Tenacity: |cffffffff" .. (ten or 0) .. "|r"

		local rank = "none (no vehicles)"
		for i = 1, #RANKS do
			if BuffStacks(RANKS[i][1]) then rank = RANKS[i][2] break end
		end
		lines[#lines + 1] = "Rank: |cffffffff" .. rank .. "|r"

		local t = GetTime()
		local friendly, hostile = CountRecent(seenFriendly, t), CountRecent(seenHostile, t)
		lines[#lines + 1] = format("Nearby (2 min): %s%d|r vs %s%d|r",
			COLOR[myFaction] or "", friendly, COLOR[enemyFaction] or "", hostile)

		if lastWarning then
			lines[#lines + 1] = format("|cffff7f00RW %s (%s ago):|r\n|cffffffff%s|r",
				lastWarningAuthor or "?", FormatTime(t - lastWarningTime), lastWarning)
		end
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
		lines[1] = "|cffffd100Wintergrasp|r  " .. timer
		lines[2] = OwnerText()
	end

	panel.text:SetText(table.concat(lines, "\n"))
	panel:SetHeight(panel.text:GetHeight() + 16)
	UpdateGunner()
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
	panel:SetWidth(200)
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
	panel:RegisterForDrag("LeftButton")
	panel:SetScript("OnDragStart", function(self)
		if not db.locked then self:StartMoving() end
	end)
	panel:SetScript("OnDragStop", function(self)
		self:StopMovingOrSizing()
		local point, _, relPoint, x, y = self:GetPoint()
		db.pos = { point, relPoint, x, y }
	end)

	local text = panel:CreateFontString(nil, "OVERLAY", "GameFontNormalSmall")
	text:SetPoint("TOPLEFT", panel, "TOPLEFT", 8, -8)
	text:SetWidth(184)
	text:SetJustifyH("LEFT")
	text:SetJustifyV("TOP")
	panel.text = text

	gunner = CreateFrame("Button", "WintergraspAssistGunner", panel, "UIPanelButtonTemplate")
	gunner:SetWidth(200)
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

	ApplyPosition()
	if db.shown then panel:Show() else panel:Hide() end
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
	elseif event == "CHAT_MSG_RAID_WARNING" then
		local msg, author = ...
		lastWarning, lastWarningAuthor, lastWarningTime = msg, author, GetTime()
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
	elseif event == "ADDON_LOADED" then
		if (...) ~= ADDON then return end
		WintergraspAssistDB = WintergraspAssistDB or {}
		db = WintergraspAssistDB
		if db.shown == nil then db.shown = true end
		if db.record == nil then db.record = false end
		db.log = db.log or {}
		CreatePanel()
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
		Print(db.locked and "panel locked" or "panel unlocked")
	elseif msg == "reset" then
		db.pos = nil
		ApplyPosition()
	elseif msg == "record" then
		db.record = not db.record
		Print("recording " .. (db.record and "ON" or "OFF") .. " (" .. #db.log .. " entries)")
	elseif msg == "clear" then
		wipe(db.log)
		Print("log cleared")
	elseif msg == "test" then
		testMode = not testMode
		Print("GUNNER button test mode " .. (testMode and "ON (click does not yell)" or "OFF"))
		UpdateGunner()
	else
		Print("/wga - show/hide | lock | reset | record | clear | test")
	end
end
