-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
  Dyson Robot Vacuum for Control4
  Manufacturer: THEORY   Creator: Steven Stogrin

  One instance per robot (Dyson 360 Eye, 360 Heurist, 360 Vis Nav).
  Finds the My Dyson Agent automatically; pick the robot with the
  "Dyson Robot" property. Presents a UI Button (Experience) proxy for
  Navigator, keypad button links with LEDs, programming commands, events
  and variables.
]]

DRIVER_VERSION = "2027.01.01.12"

require("hub_reporter")
require("theory_updater")
UPDATE_REPO = "theoryav/control4-dyson"
AGENT_C4Z = "my_dyson_agent.c4z"
PROXY = 5001
PANEL_PROXY = 5002          -- web view panel tile (same robot)
PANEL_URL = "controller://driver/dyson_robot_vacuum/index.html"
BTN_CLEAN_PAUSE, BTN_DOCK, BTN_CLEAN_DOCK = 300, 301, 302
BTN_ALL_ROOMS = 399
ROOM_BINDING_BASE = 400   -- dynamic "Clean <room>" keypad links
ROOM_SLOTS = 16
ROOM_MODES = { "App setting", "Auto", "Quick", "Quiet", "Boost" }

S = {
  agent = nil, serial = "", items = {}, signedIn = false,
  st = {}, last = {}, cmdLog = {}, zones = {}, powerList = "",
  ledFlash = nil, flashOn = false, lowFired = false,
  appModes = {},       -- room name -> mode saved in the Dyson app
  active = {},         -- room names queued/being cleaned now
  roomModes = {},      -- room name -> mode chosen in Composer
  roomBindings = {},   -- binding id -> room name
  cleanMode = "",
  panels = {},         -- Dyson Vacuum Panel device ids
}

---------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------
local function Prop(n) return (Properties and Properties[n]) or "" end

function Dbg(...)
  if not DEBUG_ON then return end
  local t = {}
  for i = 1, select("#", ...) do t[#t + 1] = tostring(select(i, ...)) end
  print("[Dyson Vacuum] " .. table.concat(t, " "))
end

-- Debug Mode: Off by default, and turns itself Off after 10 minutes
DEBUG_MINUTES = 10
DEBUG_ON = false
local debugTimer = nil
function SetDebug(on)
  if debugTimer then debugTimer:Cancel(); debugTimer = nil end
  local was = DEBUG_ON
  DEBUG_ON = on and true or false
  if DEBUG_ON then
    print("[Dyson Vacuum] Debug Mode On - turns Off automatically in " .. DEBUG_MINUTES .. " minutes")
    debugTimer = C4:SetTimer(DEBUG_MINUTES * 60000, function()
      debugTimer = nil
      DEBUG_ON = false
      if Properties then Properties["Debug Mode"] = "Off" end
      C4:UpdateProperty("Debug Mode", "Off")
      print("[Dyson Vacuum] Debug Mode Off (" .. DEBUG_MINUTES .. " minute limit reached)")
    end)
  elseif was then
    print("[Dyson Vacuum] Debug Mode Off")
  end
end

local shown = {}
function SetProp(n, v)
  v = tostring(v == nil and "" or v)
  if shown[n] == v then return end
  shown[n] = v
  C4:UpdateProperty(n, v)
end

local vars = {}
function SetVar(n, v)
  v = tostring(v)
  if vars[n] == v then return end
  vars[n] = v
  pcall(C4.SetVariable, C4, n, v)
end

function SetError(msg)
  SetProp("Last Error", os.date("%Y-%m-%d %H:%M:%S") .. "  " .. tostring(msg))
  Dbg("ERROR:", msg)
  S.panelError = { text = tostring(msg), at = os.time() }
  if PushPanels then PushPanels() end
end

local function Fire(name)
  Dbg("Event:", name)
  pcall(C4.FireEvent, C4, name)
end

---------------------------------------------------------------------------
-- robot state
---------------------------------------------------------------------------
local TEXT = {
  MACHINE_OFF = "Off",
  INACTIVE_CHARGED = "Docked (charged)",
  INACTIVE_CHARGING = "Docked (charging)",
  INACTIVE_DISCHARGING = "Idle (off dock)",
  FULL_CLEAN_INITIATED = "Starting clean",
  FULL_CLEAN_RUNNING = "Cleaning",
  FULL_CLEAN_DISCOVERING = "Cleaning (exploring)",
  FULL_CLEAN_TRAVERSING = "Cleaning (moving to zone)",
  FULL_CLEAN_PAUSED = "Paused",
  FULL_CLEAN_CHARGING = "Recharging mid-clean",
  FULL_CLEAN_NEEDS_CHARGE = "Returning to recharge",
  FULL_CLEAN_FINISHED = "Clean finished",
  FULL_CLEAN_ABORTED = "Clean stopped",
  FULL_CLEAN_ABANDONED = "Clean abandoned",
  MAPPING_INITIATED = "Starting mapping run",
  MAPPING_RUNNING = "Mapping",
  MAPPING_PAUSED = "Mapping paused",
  MAPPING_CHARGING = "Recharging (mapping)",
  MAPPING_NEEDS_CHARGE = "Returning to recharge (mapping)",
  MAPPING_FINISHED = "Mapping finished",
  MAPPING_ABORTED = "Mapping stopped",
  ABORTED = "Stopped",
}

local CLEANING = { FULL_CLEAN_INITIATED = 1, FULL_CLEAN_RUNNING = 1, FULL_CLEAN_DISCOVERING = 1,
  FULL_CLEAN_TRAVERSING = 1, MAPPING_INITIATED = 1, MAPPING_RUNNING = 1 }
local PAUSED = { FULL_CLEAN_PAUSED = 1, MAPPING_PAUSED = 1 }
local MIDCLEAN = { FULL_CLEAN_CHARGING = 1, FULL_CLEAN_NEEDS_CHARGE = 1, MAPPING_CHARGING = 1, MAPPING_NEEDS_CHARGE = 1 }
local DOCKED = { INACTIVE_CHARGED = 1, INACTIVE_CHARGING = 1, FULL_CLEAN_CHARGING = 1, MAPPING_CHARGING = 1,
  FAULT_ON_DOCK = 1, FAULT_ON_DOCK_CHARGED = 1, FAULT_ON_DOCK_CHARGING = 1 }
local ENDED = { FULL_CLEAN_FINISHED = 1, FULL_CLEAN_ABORTED = 1, FULL_CLEAN_ABANDONED = 1,
  MAPPING_FINISHED = 1, MAPPING_ABORTED = 1, ABORTED = 1 }

-- tile icons: on the way back to the dock, and charging on the dock
RETURNING = { FULL_CLEAN_FINISHED = 1, FULL_CLEAN_ABORTED = 1, FULL_CLEAN_ABANDONED = 1, FULL_CLEAN_NEEDS_CHARGE = 1,
  MAPPING_FINISHED = 1, MAPPING_ABORTED = 1, MAPPING_NEEDS_CHARGE = 1, ABORTED = 1 }
CHARGING = { INACTIVE_CHARGING = 1, FULL_CLEAN_CHARGING = 1, MAPPING_CHARGING = 1 }

-- dust prediction (milligrams Dyson expects in a room) to words; our own bands
function DustLevel(mg)
  if mg == nil then return "" end
  if mg < 20 then return "Low" elseif mg < 200 then return "Moderate" elseif mg < 500 then return "Moderate high" end
  return "High"
end
local DUST_RANK = { [""] = 0, Low = 1, Moderate = 2, ["Moderate high"] = 3, High = 4 }

local function Pairs(str)
  local t = {}
  for pair in (str or ""):gmatch("[^|]+") do
    local n, v = pair:match("^(.-)=(.*)$")
    if n then t[n] = v end
  end
  return t
end

-- per-room data from the agent: icon type, dust prediction, this clean's room status
function ApplyRooms(p, st, f)
  S.lastCleaned = S.lastCleaned or {}
  S.roomIcons = Pairs(p.ZONE_ICONS)
  local dust = {}
  for n, v in pairs(Pairs(p.ZONE_DUST)) do dust[n] = tonumber(v) end
  local prevDust = S.roomDust or {}
  S.roomDust = dust
  if S.haveState and S.dustLoaded then
    for _, n in ipairs(S.zones) do
      local a, b = DustLevel(prevDust[n]), DustLevel(dust[n])
      if b ~= "" and a ~= b then
        SetVar("ROOM_EVENT_NAME", n); SetVar("ROOM_EVENT_DUST_LEVEL", b)
        Fire("Room Dust Level Changed")
        local alert = DUST_RANK[Prop("Dust Alert Level")] or 3
        if DUST_RANK[b] >= alert and DUST_RANK[a] < alert then Fire("Room Needs Cleaning") end
      end
    end
  end
  if next(dust) then S.dustLoaded = true end
  for _, n in ipairs(S.zones) do SetVar("ROOM_DUST_" .. RoomVarName(n), DustLevel(dust[n])) end

  -- last cleaned from Dyson's history; keep whichever is newer than our own record
  local changed = false
  for n, v in pairs(Pairs(p.ZONE_LAST)) do
    local t = tonumber(v)
    if t and (not S.lastCleaned[n] or t > S.lastCleaned[n]) then S.lastCleaned[n] = t; changed = true end
  end
  if changed then SaveLastCleaned() end

  local cs = Pairs(p.ZONE_CLEAN)
  local prev = S.roomStatus or {}
  local aborted = (st.state or ""):find("ABORT") or (st.state or ""):find("ABANDON")
  for _, n in ipairs(S.zones) do
    local a, b = prev[n] or "", cs[n] or ""
    if b == "CLEAN_IN_PROGRESS" and a ~= "CLEAN_IN_PROGRESS" then
      SetVar("ROOM_EVENT_NAME", n); SetVar("ROOM_EVENT_DUST_LEVEL", DustLevel(dust[n]))
      Fire("Room Cleaning Started")
    elseif a == "CLEAN_IN_PROGRESS" and b ~= "CLEAN_IN_PROGRESS" and b ~= "CLEAN_PENDING" then
      -- the room list drops out for a moment on some state changes: only an end counts then
      if b ~= "" or not f.session then
        if not aborted then
          S.lastCleaned[n] = os.time(); SaveLastCleaned()
          SetVar("ROOM_EVENT_NAME", n); SetVar("ROOM_EVENT_DUST_LEVEL", DustLevel(dust[n]))
          Fire("Room Cleaning Finished")
        end
      else
        cs[n] = a   -- keep it in progress
      end
    end
  end
  S.roomStatus = cs
end

-- bin full: the robot reports it as a fault (360 Heurist: AIRWAYS; others: a fault code that names the bin)
function BinFull(st)
  local t = tostring(st and st.faults or ""):lower()
  return t:find("airways", 1, true) ~= nil or t:find("bin", 1, true) ~= nil
end

function RoomVarName(n) return (tostring(n):upper():gsub("[^%w]+", "_"):gsub("^_+", ""):gsub("_+$", "")) end

-- one dust variable per room (added as rooms appear; never removed while the driver runs)
function EnsureRoomVars()
  S.roomVars = S.roomVars or {}
  for _, n in ipairs(S.zones) do
    local v = "ROOM_DUST_" .. RoomVarName(n)
    if not S.roomVars[v] then S.roomVars[v] = true; pcall(C4.AddVariable, C4, v, "", "STRING", true, false) end
  end
end

function SaveLastCleaned()
  local t = {}
  for n, v in pairs(S.lastCleaned) do t[#t + 1] = n .. "=" .. v end
  C4:PersistSetValue("LastCleaned", table.concat(t, "|"))
end

function StateText(s)
  if s == nil or s == "" then return "Unknown" end
  if TEXT[s] then return TEXT[s] end
  if s:find("^FAULT") then return "Fault (" .. s:gsub("^FAULT_", ""):gsub("_", " "):lower() .. ")" end
  return s
end

function Flags(st)
  local s = st.state or ""
  local f = {}
  f.online = st.online
  f.cleaning = CLEANING[s] ~= nil
  f.paused = PAUSED[s] ~= nil
  f.session = f.cleaning or f.paused or MIDCLEAN[s] ~= nil
  f.docked = DOCKED[s] ~= nil
  f.fault = s:find("^FAULT") ~= nil or (st.faults or "") ~= ""
  return f
end

local POWER_TEXT = {
  halfPower = "Quiet", fullPower = "Max",
  ["0"] = "Idle", ["1"] = "Quiet", ["2"] = "High", ["3"] = "Max",
  auto = "Auto", quick = "Quick", quiet = "Quiet", boost = "Boost", mixed = "Mixed",
}
local POWER_LISTS = { N223 = "Quiet,Max", ["276"] = "Quiet,High,Max", ["277"] = "Auto,Quick,Quiet,Boost" }

local function PowerText(v, typ)
  if v == nil or v == "" then return "" end
  if typ == "277" and v == "1" then return "Quiet/Quick" end
  return POWER_TEXT[v] or v
end

---------------------------------------------------------------------------
-- status from the agent
---------------------------------------------------------------------------
function ApplyStatus(p)
  local prev = S.st
  local st = {
    online = p.ONLINE == "1", connected = p.CONNECTED == "1",
    state = p.STATE or "", battery = tonumber(p.BATTERY),
    power = p.POWER or "", defpower = p.DEFAULT_POWER or "",
    faults = p.FAULTS or "", type = p.TYPE or "",
  }
  S.st = st
  SetProp("Model", p.MODEL)
  SetProp("Serial Number", p.SERIAL)
  SetProp("Firmware", p.FIRMWARE)
  SetProp("Cloud Connection", p.CONNECTION)
  SetProp("Robot Name", p.NAME)

  local f, pf = Flags(st), Flags(prev)
  local text = st.online and StateText(st.state) or (st.connected and "Robot offline" or "Bridge not connected")
  SetProp("State", text)
  SetProp("Battery", st.battery and (st.battery .. "%") or "")
  SetProp("Cleaning Power", PowerText(st.power, st.type))
  SetProp("Faults", st.faults ~= "" and st.faults or "None")
  SetProp("Status", st.online and "Online" or text)

  -- power mode list for this model
  local list = POWER_LISTS[st.type] or ""
  local cur = PowerText(st.defpower, st.type)
  if list ~= S.powerList or (cur ~= "" and shown["Default Power Mode"] ~= cur) then
    S.powerList = list
    if list ~= "" then
      shown["Default Power Mode"] = cur
      C4:UpdatePropertyList("Default Power Mode", list, cur ~= "" and cur or list:match("^[^,]+"))
    end
  end

  -- rooms (Vis Nav)
  S.currentRoom = p.CURRENT_ZONE or ""
  -- cleaning time from the robot; restart the local count only when the robot sends a new value
  local cd = tonumber(p.CLEAN_DURATION or "")
  if cd ~= S.cleanDur then S.cleanDur = cd; S.cleanDurAt = os.time() end
  S.estimate = tonumber(p.ESTIMATE or "")
  S.zones = {}
  for z in (p.ZONES or ""):gmatch("[^|]+") do S.zones[#S.zones + 1] = z end
  S.appModes = {}
  for pair in (p.ZONE_MODES or ""):gmatch("[^|]+") do
    local n, m = pair:match("^(.-)=(.*)$")
    if n then S.appModes[n] = m end
  end
  S.active = {}
  for z in (p.ZONES_ACTIVE or ""):gmatch("[^|]+") do S.active[z] = true end
  S.cleanMode = p.CLEAN_MODE or ""
  SetProp("Rooms on Map", #S.zones > 0 and (table.concat(S.zones, ", ") .. ((p.MAP or "") ~= "" and (" (map " .. p.MAP .. ")") or "")) or "None")
  if #S.zones > 0 then
    local z = table.concat(S.zones, ",")
    if S.zoneList ~= z then
      S.zoneList = z
      C4:UpdatePropertyList("Room To Clean", z, Prop("Room To Clean") ~= "" and Prop("Room To Clean") or S.zones[1])
    end
  end
  UpdateRoomSlots()
  EnsureRoomBindings()
  EnsureRoomVars()
  ApplyRooms(p, st, f)

  -- variables
  SetVar("STATE", st.state)
  SetVar("STATE_TEXT", text)
  SetVar("BATTERY_LEVEL", st.battery or 0)
  SetVar("IS_CLEANING", f.cleaning and "1" or "0")
  SetVar("IS_PAUSED", f.paused and "1" or "0")
  SetVar("IS_DOCKED", f.docked and "1" or "0")
  SetVar("IS_ONLINE", st.online and "1" or "0")
  SetVar("HAS_FAULT", f.fault and "1" or "0")
  SetVar("BIN_FULL", BinFull(st) and "1" or "0")
  SetVar("POWER_MODE", PowerText(st.power ~= "" and st.power or st.defpower, st.type))

  -- events (only once we have a previous state to compare with)
  if S.haveState then
    if st.online and not pf.online then Fire("Came Online") end
    if not st.online and pf.online then Fire("Went Offline") end
    if st.online and st.state ~= prev.state then
      if f.cleaning and not pf.cleaning then
        Fire(pf.paused and "Cleaning Resumed" or "Cleaning Started")
      end
      if f.paused and not pf.paused then Fire("Cleaning Paused") end
      if st.state == "FULL_CLEAN_FINISHED" or st.state == "MAPPING_FINISHED" then Fire("Cleaning Finished") end
      if (st.state == "FULL_CLEAN_ABORTED" or st.state == "FULL_CLEAN_ABANDONED" or st.state == "ABORTED") then
        Fire("Cleaning Stopped")
      end
      if (st.state == "FULL_CLEAN_NEEDS_CHARGE" or st.state == "MAPPING_NEEDS_CHARGE") then Fire("Needs Charge") end
      if f.docked and not pf.docked then Fire("Docked") end
    end
    if f.fault and not pf.fault then Fire("Fault") end
    if BinFull(st) and not BinFull(prev) then Fire("Bin Full") end
    if not f.fault and pf.fault then Fire("Fault Cleared") end
  end
  local low = tonumber(Prop("Low Battery Level")) or 20
  if st.battery and st.online then
    if st.battery <= low and not S.lowFired then
      S.lowFired = true
      if S.haveState then Fire("Battery Low") end
    elseif st.battery > low + 5 then
      S.lowFired = false
    end
  end
  if st.online then S.haveState = true end

  UpdateIcon(f, st)
  UpdateLeds()
  PushPanels()
end

---------------------------------------------------------------------------
-- Navigator (UI Button proxy)
---------------------------------------------------------------------------
-- model drawings: cloud product type -> icon prefix and page picture. Add a model by drawing
-- icons/<key>_<state>_<size>.png, adding its states to driver.xml and one line here.
MODEL_ART = { ["277"] = "visnav" }
function ArtKey()
  if Prop("Robot Picture") == "Generic" then return "" end
  return MODEL_ART[(S.st and S.st.type) or ""] or ""
end

function UpdateIcon(f, st)
  local icon, desc
  if not st.online then icon, desc = "offline", "Offline"
  elseif f.fault then icon, desc = "fault", "Needs attention"
  elseif f.cleaning then icon, desc = "cleaning", "Cleaning"
  elseif f.paused then icon, desc = "paused", "Paused"
  elseif RETURNING[st.state or ""] then icon, desc = "returning", "Returning to dock"
  elseif CHARGING[st.state or ""] then icon, desc = "charging", StateText(st.state)
  elseif f.docked then icon, desc = "docked", StateText(st.state)
  else icon, desc = "idle", StateText(st.state) end
  if st.battery then desc = desc .. " - " .. st.battery .. "%" end
  local art = ArtKey()
  if art ~= "" then icon = art .. "_" .. icon end
  if S.icon == icon and S.iconDesc == desc then return end
  S.icon, S.iconDesc = icon, desc
  C4:SendToProxy(PROXY, "ICON_CHANGED", { icon = icon, icon_description = desc })
  C4:SendToProxy(PANEL_PROXY, "ICON_CHANGED", { icon = icon, icon_description = desc })
end

---------------------------------------------------------------------------
-- actions
---------------------------------------------------------------------------
function Send(action, value, mode)
  if not S.agent then SetError("My Dyson Agent not found - add it to the project"); return end
  if S.serial == "" then SetError("Choose a robot in the Dyson Robot property"); return end
  Dbg("Command:", action, value or "")
  C4:SendToDevice(S.agent, "DYSON_COMMAND", {
    DEVICE = tostring(C4:GetDeviceID()), SERIAL = S.serial,
    ACTION = action, VALUE = value and tostring(value) or "",
    MODE = mode and tostring(mode) or "",
  }, true)
end

function Start() Send("START") end
function Pause() Send("PAUSE") end
function Resume() Send("RESUME") end
function Dock() Send("ABORT") end

function ToggleCleanPause()
  local f = Flags(S.st)
  if f.cleaning then Pause()
  elseif f.paused then Resume()
  else Start() end
end

function ToggleCleanDock()
  local f = Flags(S.st)
  if f.session then Dock() else Start() end
end

-- mode: nil/"Room setting" = each room's Cleaning Mode property, or one mode for all
function CleanRooms(names, mode)
  names = tostring(names or "")
  if names == "" then SetError("No room given"); return end
  if mode == nil or mode == "" or mode == "Room setting" then
    local pairs_ = {}
    for n in names:gmatch("[^|,]+") do
      n = n:gsub("^%s+", ""):gsub("%s+$", "")
      local m = RoomMode(n)
      if m then pairs_[#pairs_ + 1] = n .. "=" .. m end
    end
    mode = table.concat(pairs_, "|")
  elseif mode == "App setting" then
    mode = ""
  end
  Send("ZONES", names, mode)
end
CleanZones = CleanRooms

function RoomMode(name)
  for n, m in pairs(S.roomModes) do
    if n:lower() == tostring(name):lower() then
      if m ~= "App setting" then return m end
      return nil
    end
  end
  return nil
end

-- mode: "Default setting"/"Robot default" (robot default), "Each room's mode", or a mode
function CleanAll(mode)
  mode = mode or Prop("Clean All Rooms Mode")
  if mode == "Each room's mode" then
    if #S.zones == 0 then SetError("No rooms on the map - Each room's mode needs a 360 Vis Nav map"); return end
    CleanRooms(table.concat(S.zones, "|"), "Room setting")
    return
  end
  if mode == "" or mode == "Robot default" or mode == "Default setting" then mode = nil end
  Send("START", nil, mode)
end

---------------------------------------------------------------------------
-- rooms: Composer slots and dynamic keypad links
---------------------------------------------------------------------------
function LoadRoomData()
  S.lastCleaned = {}
  local lc = C4:PersistGetValue("LastCleaned")
  if type(lc) == "string" then
    for n, v in pairs(Pairs(lc)) do S.lastCleaned[n] = tonumber(v) end
  end
  local m = C4:PersistGetValue("RoomModes")
  if type(m) == "string" then
    for pair in m:gmatch("[^|]+") do
      local n, v = pair:match("^(.-)=(.*)$")
      if n then S.roomModes[n] = v end
    end
  end
  local b = C4:PersistGetValue("RoomBindings")
  if type(b) == "string" then
    for pair in b:gmatch("[^|]+") do
      local id, n = pair:match("^(%d+)=(.*)$")
      if id then S.roomBindings[tonumber(id)] = n end
    end
  end
end

function SaveRoomData()
  local t = {}
  for n, v in pairs(S.roomModes) do t[#t + 1] = n .. "=" .. v end
  C4:PersistSetValue("RoomModes", table.concat(t, "|"))
  t = {}
  for id, n in pairs(S.roomBindings) do t[#t + 1] = id .. "=" .. n end
  C4:PersistSetValue("RoomBindings", table.concat(t, "|"))
end

function RestoreRoomBindings()
  local ids = {}
  for id in pairs(S.roomBindings) do ids[#ids + 1] = id end
  table.sort(ids)
  for _, id in ipairs(ids) do
    C4:AddDynamicBinding(id, "CONTROL", true, "Clean " .. S.roomBindings[id], "BUTTON_LINK", false, false)
  end
end

function EnsureRoomBindings()
  local have, maxId = {}, ROOM_BINDING_BASE - 1
  for id, n in pairs(S.roomBindings) do have[n:lower()] = true; if id > maxId then maxId = id end end
  local added = false
  for _, n in ipairs(S.zones) do
    if not have[n:lower()] then
      maxId = maxId + 1
      S.roomBindings[maxId] = n
      have[n:lower()] = true
      C4:AddDynamicBinding(maxId, "CONTROL", true, "Clean " .. n, "BUTTON_LINK", false, false)
      Dbg("Added keypad link", maxId, n)
      added = true
    end
  end
  if added then SaveRoomData() end
end

function RemoveUnusedRoomBindings()
  local onMap = {}
  for _, n in ipairs(S.zones) do onMap[n:lower()] = true end
  for id, n in pairs(S.roomBindings) do
    if not onMap[n:lower()] then
      pcall(C4.RemoveDynamicBinding, C4, id)
      S.roomBindings[id] = nil
    end
  end
  SaveRoomData()
end

function UpdateRoomSlots()
  for i = 1, ROOM_SLOTS do
    local n = S.zones[i]
    local nameProp, modeProp = "Room " .. i, "Room " .. i .. " Cleaning Mode"
    if n then
      local app = S.appModes[n]
      local m = POWER_TEXT[app or ""]
      SetProp(nameProp, n .. (m and (" (app: " .. m .. ")") or ""))
      local want = S.roomModes[n] or "App setting"
      if shown[modeProp] ~= want then shown[modeProp] = want; C4:UpdateProperty(modeProp, want) end
      S.slotShown = S.slotShown or {}
      if S.slotShown[i] ~= true then
        pcall(C4.SetPropertyAttribs, C4, nameProp, 0); pcall(C4.SetPropertyAttribs, C4, modeProp, 0)
        S.slotShown[i] = true
      end
    else
      if not S.slotShown or S.slotShown[i] ~= false then
        pcall(C4.SetPropertyAttribs, C4, nameProp, 1); pcall(C4.SetPropertyAttribs, C4, modeProp, 1)
      end
      S.slotShown = S.slotShown or {}; S.slotShown[i] = false
    end
  end
end

function RoomActive(name)
  return Flags(S.st).session and S.active[name] == true
end

function AllRoomsActive()
  local f = Flags(S.st)
  if not f.session then return false end
  if S.cleanMode == "global" then return true end
  if #S.zones == 0 then return S.cleanMode ~= "zoneConfigured" end
  for _, n in ipairs(S.zones) do if not S.active[n] then return false end end
  return true
end

---------------------------------------------------------------------------
-- keypad button links
---------------------------------------------------------------------------
local function Hex(v)
  local r, g, b = tostring(v or ""):match("(%d+)%s*,%s*(%d+)%s*,%s*(%d+)")
  if r then return string.format("%02x%02x%02x", tonumber(r), tonumber(g), tonumber(b)) end
  return nil
end

function SendColors(binding)
  local on = Hex(Prop("LED On Color")) or "0000ff"
  local off = Hex(Prop("LED Off Color")) or "000000"
  C4:SendToProxy(binding, "BUTTON_COLORS", { ON_COLOR = { COLOR_STR = on }, OFF_COLOR = { COLOR_STR = off } }, "NOTIFY")
end

local function Led(binding, on)
  C4:SendToProxy(binding, "MATCH_LED_STATE", { STATE = on and "1" or "0" })
end

function UpdateLeds()
  local f = Flags(S.st)
  local flash = f.fault and S.st.online and Prop("Flash LED On Fault") ~= "No"
  if flash then
    if not S.ledFlash then
      S.ledFlash = C4:SetTimer(500, function()
        S.flashOn = not S.flashOn
        Led(BTN_CLEAN_PAUSE, S.flashOn)
        Led(BTN_CLEAN_DOCK, S.flashOn)
      end, true)
    end
  else
    if S.ledFlash then S.ledFlash:Cancel(); S.ledFlash = nil end
    Led(BTN_CLEAN_PAUSE, f.cleaning)
    Led(BTN_CLEAN_DOCK, f.session)
  end
  Led(BTN_DOCK, f.docked)
  Led(BTN_ALL_ROOMS, AllRoomsActive())
  for id, n in pairs(S.roomBindings) do Led(id, RoomActive(n)) end
end

function IsRoomBinding(id) return id == BTN_ALL_ROOMS or S.roomBindings[id] ~= nil end

function KeypadAction(binding)
  if binding == BTN_CLEAN_PAUSE then ToggleCleanPause()
  elseif binding == BTN_DOCK then Dock()
  elseif binding == BTN_CLEAN_DOCK then ToggleCleanDock()
  elseif binding == BTN_ALL_ROOMS then
    if AllRoomsActive() then Dock() else CleanAll() end
  elseif S.roomBindings[binding] then
    local n = S.roomBindings[binding]
    if RoomActive(n) then Dock() else CleanRooms(n) end
  end
end

---------------------------------------------------------------------------
-- agent link
---------------------------------------------------------------------------
function FindAgent()
  local ok, devs = pcall(C4.GetDevicesByC4iName, C4, AGENT_C4Z)
  if ok and type(devs) == "table" then
    for k in pairs(devs) do
      local id = tonumber(k)
      if id then return id end
    end
  end
  return nil
end

function Hello()
  S.agent = S.agent or FindAgent()
  if not S.agent then
    SetProp("Bridge", "Not found - add the My Dyson Agent")
    SetProp("Status", "My Dyson Agent not found")
    return
  end
  SetProp("Bridge", "My Dyson Agent (device " .. S.agent .. ")")
  C4:SendToDevice(S.agent, "DYSON_HELLO", { DEVICE = tostring(C4:GetDeviceID()), SERIAL = S.serial }, true)
end

function ReceiveList(p)
  if p.BRIDGE and tonumber(p.BRIDGE) then S.agent = tonumber(p.BRIDGE) end
  S.signedIn = p.SIGNED_IN == "1"
  local items, current = {}, nil
  S.items = {}
  S.itemOrder = {}
  for line in tostring(p.ITEMS or ""):gmatch("[^|]+") do
    local name = line:gsub(",", " ")
    local sn = line:match("%[([^%]]+)%]$")
    items[#items + 1] = name
    if sn then S.items[name] = sn; S.itemOrder[#S.itemOrder + 1] = name end
    if sn == S.serial then current = name end
  end
  if #items == 0 then
    C4:UpdatePropertyList("Dyson Robot", "(none found)", "(none found)")
    SetProp("Status", S.signedIn and "No supported robots on the MyDyson account" or "Sign in on the My Dyson Agent")
    return
  end
  -- single robot and nothing chosen yet: pick it
  if not current and S.serial == "" and #items == 1 then
    current = items[1]
    S.serial = S.items[current]
    C4:PersistSetValue("Serial", S.serial)
    Hello()
  end
  if not current then items[#items + 1] = "(choose a robot)"; current = "(choose a robot)" end
  C4:UpdatePropertyList("Dyson Robot", table.concat(items, ","), current)
  if S.serial == "" then SetProp("Status", "Choose a robot in the Dyson Robot property") end
end

---------------------------------------------------------------------------
-- Dyson Vacuum Panel (web view) support
---------------------------------------------------------------------------
local PANEL_MODES = { N223 = { "Quiet", "Max" }, ["276"] = { "Quiet", "High", "Max" }, ["277"] = { "Auto", "Quick", "Quiet", "Boost" } }

local function JsonStr(s)
  s = tostring(s or "")
  s = s:gsub('[%c"\\]', function(c)
    if c == '"' then return '\\"' elseif c == "\\" then return "\\\\" end
    return string.format("\\u%04x", c:byte())
  end)
  return '"' .. s .. '"'
end

-- "Name - Model [serial]" -> "Name - Model" (serials stay off the page)
function RobotLabel(item) return (tostring(item or ""):gsub("%s*%[[^%]]*%]%s*$", "")) end

function PanelJson()
  local st, f = S.st, Flags(S.st)
  local rooms = {}
  for _, n in ipairs(S.zones) do
    local mine = S.roomModes[n]
    rooms[#rooms + 1] = "{" .. table.concat({
      '"name":' .. JsonStr(n),
      '"active":' .. (RoomActive(n) and "true" or "false"),
      '"mode":' .. JsonStr((mine and mine ~= "App setting") and mine or ""),
      '"app":' .. JsonStr(POWER_TEXT[S.appModes[n] or ""] or ""),
      '"icon":' .. JsonStr((S.roomIcons or {})[n] or ""),
      '"dust":' .. JsonStr(DustLevel((S.roomDust or {})[n])),
      '"mg":' .. (((S.roomDust or {})[n]) and string.format("%.1f", S.roomDust[n]) or "null"),
      '"last":' .. tostring(((S.lastCleaned or {})[n]) or "null"),
    }, ",") .. "}"
  end
  local modes = {}
  for _, m in ipairs(PANEL_MODES[st.type or ""] or {}) do modes[#modes + 1] = JsonStr(m) end
  S.panelSeq = (S.panelSeq or 0) + 1
  local text = st.online and StateText(st.state) or (st.connected and "Robot offline" or (S.serial == "" and "No robot chosen" or "Not connected"))
  local err = S.panelError and (os.time() - S.panelError.at < 120) and S.panelError.text or ""
  return "{" .. table.concat({
    '"v":1', '"seq":' .. S.panelSeq,
    '"name":' .. JsonStr(shown["Robot Name"] ~= nil and shown["Robot Name"] ~= "" and shown["Robot Name"] or "Dyson robot"),
    '"model":' .. JsonStr(shown["Model"] or ""),
    '"online":' .. (st.online and "true" or "false"),
    '"state":' .. JsonStr(st.state or ""),
    '"text":' .. JsonStr(text),
    '"battery":' .. (st.battery and tostring(st.battery) or "null"),
    '"power":' .. JsonStr(PowerText(st.power ~= "" and st.power or st.defpower, st.type)),
    '"defaultPower":' .. JsonStr(PowerText(st.defpower, st.type)),
    '"faults":' .. JsonStr(st.faults or ""),
    '"binFull":' .. (BinFull(st) and "true" or "false"),
    '"cleaning":' .. (f.cleaning and "true" or "false"),
    '"paused":' .. (f.paused and "true" or "false"),
    '"session":' .. (f.session and "true" or "false"),
    '"docked":' .. (f.docked and "true" or "false"),
    '"fault":' .. (f.fault and "true" or "false"),
    '"wholeHome":' .. (AllRoomsActive() and "true" or "false"),
    '"room":' .. JsonStr(S.currentRoom or ""),
    '"robots":[' .. (function()
      local t, cur = {}, 0
      for i, n in ipairs(S.itemOrder or {}) do t[#t + 1] = JsonStr(RobotLabel(n)); if S.items[n] == S.serial then cur = i end end
      S.robotIndex = cur
      return table.concat(t, ",")
    end)() .. "]",
    '"robotIndex":' .. tostring(S.robotIndex or 0),
    '"art":' .. JsonStr(ArtKey()),
    '"elapsed":' .. ((f.session and S.cleanDur) and tostring(S.cleanDur + (f.cleaning and (os.time() - (S.cleanDurAt or os.time())) or 0)) or "null"),
    '"estimate":' .. ((f.session and S.estimate) and tostring(S.estimate) or "null"),
    '"modes":[' .. table.concat(modes, ",") .. "]",
    '"rooms":[' .. table.concat(rooms, ",") .. "]",
    '"error":' .. JsonStr(err),
    '"cmd":{"n":' .. tostring(S.cmd and S.cmd.n or 0) .. ',"status":' .. JsonStr(S.cmd and S.cmd.status or "") .. ',"text":' .. JsonStr(S.cmd and S.cmd.text or "") .. "}",
    '"time":' .. os.time(),
  }, ",") .. "}"
end

function PushPanel(dev)
  C4:SendToDevice(dev, "PANEL_STATE", { JSON = PanelJson() }, true)
end

function PushPanels()
  for dev in pairs(S.panels) do PushPanel(dev) end
  PublishPage()
end

-- built-in panel page (proxy 5002): the page reads the PANEL_STATE variable and DataToUI
function PublishPage(json)
  json = json or PanelJson()
  S.pageJson = json
  pcall(C4.SetVariable, C4, "PANEL_STATE", json)
  pcall(C4.SendDataToUI, C4, "PANEL_STATE", { json = json })
  local x = json:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
  pcall(C4.SendDataToUI, C4, "<panel_state>" .. x .. "</panel_state>")
end

local function PGet(t, k) return t[k] or t[k:lower()] or t[k:upper()] end

-- The page sends C4.sendCommand("PANEL", '{"action":..,"mode":..,"rooms":..}', true, true)
function PageCommand(tParams)
  local action = PGet(tParams, "ACTION")
  if not action then
    for _, v in pairs(tParams) do
      if type(v) == "string" and v:find('"action"') then
        local ok, t = pcall(C4.JsonDecode, C4, v)
        if ok and type(t) == "table" then tParams = t; action = PGet(t, "ACTION") end
      end
    end
  end
  action = tostring(action or ""):upper()
  S.pageSeen = os.date("%Y-%m-%d %H:%M:%S") .. " " .. action
  if action == "LOG" then
    local text = tostring(PGet(tParams, "TEXT") or "")
    S.pageLog = S.pageLog or {}
    table.insert(S.pageLog, os.date("%H:%M:%S") .. " " .. text)
    while #S.pageLog > 20 do table.remove(S.pageLog, 1) end
    pcall(HubReporter.Log, "info", "Page: " .. text)
    Dbg("Page:", text)
    return
  end
  pcall(HubReporter.Log, "info", "Page command " .. action)
  if action == "GET_STATE" or action == "" then PublishPage(); return end
  LogCommand("Panel " .. action, tParams)
  S.cmd = { n = (S.cmd and S.cmd.n or 0) + 1, status = "sending", text = "Sending to the robot" }
  local errBefore = shown["Last Error"]
  PanelCommand({ ACTION = action, MODE = tostring(PGet(tParams, "MODE") or ""), ROOMS = tostring(PGet(tParams, "ROOMS") or ""),
    ROBOT = tostring(PGet(tParams, "ROBOT") or "") })
  -- a problem found here (no agent, no robot chosen, no room) is reported straight away
  if shown["Last Error"] ~= errBefore and S.cmd.status == "sending" then
    S.cmd.status = "error"; S.cmd.text = S.panelError and S.panelError.text or "Command failed"
  end
  PushPanels()
end

-- ACTION: START (MODE), PAUSE, RESUME, DOCK, TOGGLE, ROOMS (ROOMS="a|b", MODE), ALL (MODE), REFRESH
function PanelCommand(p)
  local a = tostring(p.ACTION or ""):upper()
  local mode = p.MODE
  if mode == "" then mode = nil end
  if a == "START" or a == "ALL" then CleanAll(mode or "Robot default")
  elseif a == "PAUSE" then Pause()
  elseif a == "RESUME" then Resume()
  elseif a == "DOCK" then Dock()
  elseif a == "TOGGLE" then ToggleCleanPause()
  elseif a == "ROOMS" then CleanRooms(p.ROOMS, mode or "Room setting")
  elseif a == "REFRESH" then Send("REFRESH"); PushPanels()
  elseif a == "ROBOT" then
    -- page robot picker: same as choosing Dyson Robot in Composer
    local name = (S.itemOrder or {})[tonumber(p.ROBOT or "") or 0]
    if not name then SetError("That robot is no longer on the account"); return end
    C4:UpdateProperty("Dyson Robot", name)
    OnPropertyChanged("Dyson Robot")
    if S.cmd then S.cmd.status = "ok"; S.cmd.text = "Switched to " .. RobotLabel(name) end
  else SetError("Unknown panel command " .. a) end
end

---------------------------------------------------------------------------
-- Control4 entry points
---------------------------------------------------------------------------
function LogCommand(cmd, p)
  local t = {}
  for k, v in pairs(p or {}) do
    if type(v) ~= "table" then t[#t + 1] = k .. "=" .. tostring(v) end
  end
  table.insert(S.cmdLog, 1, os.date("%H:%M:%S") .. " " .. cmd .. (#t > 0 and (" {" .. table.concat(t, ", ") .. "}") or ""))
  while #S.cmdLog > 8 do table.remove(S.cmdLog) end
  SetProp("Last Commands Received", table.concat(S.cmdLog, " | "))
end

local USER_CMDS = {
  ["Start Cleaning"] = Start, ["Pause"] = Pause, ["Resume"] = Resume,
  ["Return to Dock"] = Dock, ["Clean / Pause Toggle"] = ToggleCleanPause,
  ["Clean / Dock Toggle"] = ToggleCleanDock,
  ["Refresh Status"] = function() Send("REFRESH") end,
}

function ExecuteCommand(strCommand, tParams)
  tParams = tParams or {}
  if strCommand == "DYSON_STATUS" then
    if tParams.SERIAL == S.serial then ApplyStatus(tParams) end
    return
  elseif strCommand == "DYSON_ROBOT_LIST" then
    ReceiveList(tParams); return
  elseif strCommand == "DYSON_ACK" then
    if S.cmd then S.cmd.status = "ok"; S.cmd.text = tostring(tParams.TEXT or "Sent to the robot"); PushPanels() end
    return
  elseif strCommand == "DYSON_ERROR" then
    if S.cmd then S.cmd.status = "error"; S.cmd.text = tostring(tParams.MESSAGE or "Command failed") end
    SetError(tParams.MESSAGE); Fire("Command Failed"); return
  elseif strCommand == "PANEL_HELLO" then
    local dev = tonumber(tParams.DEVICE)
    if dev then S.panels[dev] = true; PushPanel(dev) end
    return
  elseif strCommand == "PANEL_BYE" then
    local dev = tonumber(tParams.DEVICE)
    if dev then S.panels[dev] = nil end
    return
  elseif strCommand == "PANEL" or strCommand == "GET_STATE" then
    if strCommand == "GET_STATE" then tParams.ACTION = "GET_STATE" end
    PageCommand(tParams)
    return
  elseif strCommand == "PANEL_CMD" then
    LogCommand("Panel " .. tostring(tParams.ACTION), tParams)
    PanelCommand(tParams)
    return
  end

  LogCommand(strCommand, tParams)
  if strCommand == "LUA_ACTION" then
    local a = tParams.ACTION
    if a == "Start" then Start()
    elseif a == "Pause" then Pause()
    elseif a == "Resume" then Resume()
    elseif a == "Dock" then Dock()
    elseif a == "CleanZone" or a == "CleanRoom" then CleanRooms(Prop("Room To Clean"))
    elseif a == "CleanAll" then CleanAll()
    elseif a == "RemoveRooms" then RemoveUnusedRoomBindings()
    elseif a == "Refresh" then S.agent = nil; Hello(); Send("REFRESH") end
    return
  end
  if USER_CMDS[strCommand] then USER_CMDS[strCommand](); return end
  if strCommand == "Clean Room" then CleanRooms(tParams.Room, tParams.Mode); return end
  if strCommand == "Clean Rooms" then CleanRooms(tParams["Room Names"], tParams.Mode); return end
  if strCommand == "Clean All Rooms" then CleanAll(tParams.Mode); return end
  if strCommand == "Clean Zone" then CleanRooms(tParams.Zone); return end
  if strCommand == "Clean Zones" then CleanRooms(tParams["Zone Names"]); return end
  if strCommand == "Set Power Mode" then Send("POWER", tParams.Mode); return end
end

-- Composer DYNAMIC_LIST for the Clean Zone command
function GetCommandParamList(commandName, paramName)
  if paramName == "Zone" or paramName == "Room" then
    if #S.zones > 0 then return S.zones end
    return { "(no rooms - 360 Vis Nav map required)" }
  end
  return {}
end

local lastPress = {}
---------------------------------------------------------------------------
-- My Dyson page tile: show it under Comfort in the driver's room, once per
-- device. A later choice in Composer (for example hiding it) is left alone.
---------------------------------------------------------------------------
ShowPanel = { status = "Not run" }

function ShowPanel.proxyId()
  local id
  pcall(function()
    local t = C4:GetBoundConsumerDevices(0, PANEL_PROXY)
    if type(t) == "table" then for k in pairs(t) do id = tonumber(k) break end end
  end)
  return id
end

function ShowPanel.run()
  local panel = ShowPanel.proxyId()
  local room
  pcall(function() room = tonumber(C4:RoomGetId()) end)
  if not panel then ShowPanel.status = "Panel tile not found"; return false end
  if not room or room == 0 then ShowPanel.status = "Room not found"; return false end
  -- the room's Comfort menu is the "OrderedComfortList" group
  pcall(function()
    C4:SendToDevice(room, "SET_DEVICE_HIDDEN_STATE", { PROXY_GROUP = "OrderedComfortList", DEVICE_ID = panel, IS_HIDDEN = false })
  end)
  ShowPanel.status = "Sent to room " .. room .. " for tile " .. panel
  -- check: does the room now list the tile under Comfort?
  C4:SetTimer(2000, function()
    local listed
    pcall(function() listed = tostring(C4:SendUIRequest(room, "GET_COMFORT_DEVICES", {})) end)
    if listed and listed ~= "" and listed ~= "nil" then
      local found = listed:find("<id>" .. panel .. "</id>", 1, true) ~= nil
      ShowPanel.status = ShowPanel.status .. (found and ", listed under Comfort" or ", not listed under Comfort")
      if not found then ShowPanel.comfortList = listed:sub(1, 1500) end
    else
      ShowPanel.status = ShowPanel.status .. ", Comfort list not readable"
    end
    pcall(HubReporter.Log, "info", "My Dyson tile: " .. ShowPanel.status)
  end)
  pcall(HubReporter.Log, "info", "My Dyson tile " .. ShowPanel.status)
  return true
end

function ShowPanel.firstInit()
  if C4:PersistGetValue("ComfortShown") == "1" then
    ShowPanel.status = "Shown once already (left as set in Composer)"
    return
  end
  if ShowPanel.run() then C4:PersistSetValue("ComfortShown", "1") end
end

function UIRequest(strCommand, tParams)
  ExecuteCommand(strCommand, tParams or {})
  return ""
end

function ReceivedFromProxy(idBinding, strCommand, tParams)
  tParams = tParams or {}
  if idBinding == PANEL_PROXY then Dbg("Panel proxy", strCommand); return end
  LogCommand(idBinding .. ":" .. strCommand, tParams)
  if idBinding == PROXY then
    if strCommand == "SELECT" then
      local a = Prop("Navigator Tap Action")
      if a == "Clean / Dock" then ToggleCleanDock()
      elseif a == "None" then -- nothing
      else ToggleCleanPause() end
    end
    return
  end
  if idBinding == BTN_CLEAN_PAUSE or idBinding == BTN_DOCK or idBinding == BTN_CLEAN_DOCK or IsRoomBinding(idBinding) then
    if strCommand == "DO_PUSH" then
      local now = os.time()
      if lastPress[idBinding] and now - lastPress[idBinding] < 1 then return end
      lastPress[idBinding] = now
      KeypadAction(idBinding)
    elseif strCommand == "REQUEST_BUTTON_COLORS" then
      SendColors(idBinding); UpdateLeds()
    end
  end
end

function OnBindingChanged(idBinding, strClass, bIsBound)
  if bIsBound and (idBinding == BTN_CLEAN_PAUSE or idBinding == BTN_DOCK or idBinding == BTN_CLEAN_DOCK or IsRoomBinding(idBinding)) then
    C4:SetTimer(500, function() SendColors(idBinding); UpdateLeds() end)
  end
end

function OnPropertyChanged(strProperty)
  local v = Prop(strProperty)
  if strProperty == "Dyson Robot" then
    local sn = S.items[v]
    if sn and sn ~= S.serial then
      S.serial = sn
      C4:PersistSetValue("Serial", sn)
      S.st, S.haveState, S.icon = {}, false, nil
      Hello()
    end
  elseif strProperty == "Robot Picture" then
    S.icon = nil
    if S.haveState then UpdateIcon(Flags(S.st), S.st) end
    PushPanels()
  elseif strProperty == "Default Power Mode" then
    if v ~= "" and v ~= shown["Default Power Mode"] then
      shown["Default Power Mode"] = v
      Send("POWER", v)
    end
  elseif strProperty == "LED On Color" or strProperty == "LED Off Color" then
    for _, b in ipairs({ BTN_CLEAN_PAUSE, BTN_DOCK, BTN_CLEAN_DOCK, BTN_ALL_ROOMS }) do SendColors(b) end
    for id in pairs(S.roomBindings) do SendColors(id) end
    UpdateLeds()
  elseif strProperty:match("^Room %d+ Cleaning Mode$") then
    local i = tonumber(strProperty:match("^Room (%d+)"))
    local n = S.zones[i]
    if n and v ~= "" then
      shown[strProperty] = v
      S.roomModes[n] = v
      SaveRoomData()
    end
  elseif strProperty == "Flash LED On Fault" then
    UpdateLeds()
  elseif strProperty == "Debug Mode" then
    SetDebug(v == "On")
  end
end

function OnDriverInit()
  local vlist = {
    { "STATE", "", "STRING" }, { "STATE_TEXT", "", "STRING" }, { "BATTERY_LEVEL", "0", "NUMBER" },
    { "IS_CLEANING", "0", "BOOL" }, { "IS_PAUSED", "0", "BOOL" }, { "IS_DOCKED", "0", "BOOL" },
    { "IS_ONLINE", "0", "BOOL" }, { "HAS_FAULT", "0", "BOOL" }, { "POWER_MODE", "", "STRING" },
    { "PANEL_STATE", "{}", "STRING" },
    { "BIN_FULL", "0", "BOOL" }, { "ROOM_EVENT_NAME", "", "STRING" }, { "ROOM_EVENT_DUST_LEVEL", "", "STRING" },
  }
  for _, v in ipairs(vlist) do C4:AddVariable(v[1], v[2], v[3], true, false) end
end

function OnDriverLateInit()
  SetDebug(Prop("Debug Mode") == "On")
  HubSetup()
  LoadRoomData()
  RestoreRoomBindings()
  UpdateRoomSlots()
  local sn = C4:PersistGetValue("Serial")
  if type(sn) == "string" then S.serial = sn end
  SetProp("Status", "Looking for the My Dyson Agent...")
  SetProp("Last Commands Received", "")
  C4:SendToProxy(PROXY, "ICON_CHANGED", { icon = "offline", icon_description = "Connecting" })
  C4:SendToProxy(PANEL_PROXY, "ICON_CHANGED", { icon = "offline", icon_description = "Connecting" })
  C4:SetTimer(3000, function() Hello() end)
  C4:SetTimer(3500, function() C4:SendToProxy(PANEL_PROXY, "URL_CHANGED", { url = PANEL_URL }) end)
  C4:SetTimer(5000, function() ShowPanel.firstInit() end)
  -- re-announce every 5 minutes (covers agent restarts)
  C4:SetTimer(300000, function() Hello() end, true)
end

---------------------------------------------------------------------------
-- Driver Hub reporting and GitHub updates
---------------------------------------------------------------------------
function VacuumReport()
  local st = S.st or {}
  local rooms, active = 0, {}
  for _ in pairs(S.appModes) do rooms = rooms + 1 end
  for name in pairs(S.active) do active[#active + 1] = name end
  local bindings = 0
  for _ in pairs(S.roomBindings) do bindings = bindings + 1 end
  local sn = tostring(S.serial or "")
  local t = {
    "Dyson Vac Setup " .. DRIVER_VERSION,
    "Agent device: " .. tostring(S.agent or "not found") .. ", signed in: " .. tostring(S.signedIn),
    "Robot: " .. Prop("Model") .. ", serial " .. (#sn > 4 and ("..." .. sn:sub(-4)) or (sn ~= "" and sn or "none chosen")),
    "Firmware: " .. Prop("Firmware") .. ", cloud link: " .. Prop("Cloud Connection"),
    "State: " .. Prop("State") .. " (raw " .. tostring(st.state) .. ")",
    "Online: " .. tostring(st.online) .. ", battery: " .. tostring(st.battery),
    "Power: " .. tostring(st.power) .. ", default power: " .. tostring(st.defpower),
    "Faults: " .. Prop("Faults"),
    "Rooms known: " .. rooms .. ", room buttons: " .. bindings .. ", rooms active now: " .. #active,
    "Panels linked: " .. #(function() local p = {} for id in pairs(S.panels) do p[#p + 1] = id end return p end)(),
    "Last error: " .. (Prop("Last Error") ~= "" and Prop("Last Error") or "none"),
    "Panel page: last state " .. (S.pageJson and (#S.pageJson .. " bytes") or "none yet") .. ", last message from page " .. (S.pageSeen or "none yet"),
    "My Dyson tile: " .. tostring(ShowPanel and ShowPanel.status),
    (ShowPanel and ShowPanel.comfortList) and ("Room Comfort list: " .. ShowPanel.comfortList) or "",
    "Page log:",
  }
  for _, l in ipairs(S.pageLog or {}) do t[#t + 1] = "  " .. l end
  return table.concat(t, "\n")
end

function HubSetup()
  HubReporter.Setup({
    name = "Dyson Vac Setup",
    version = DRIVER_VERSION,
    actions = {
      { id = "vacuum_report", label = "Vacuum Report", readonly = true,
        description = "Robot state, battery, faults, rooms and links to the agent and panels (serial shortened)",
        run = function() return VacuumReport() end },
      { id = "panel_state", label = "Panel State", readonly = true,
        description = "The JSON state last sent to the built-in panel page",
        run = function() return S.pageJson or PanelJson() end },
    },
    state = function()
      local st = S.st or {}
      return { state = Prop("State"), online = st.online == true, battery = st.battery,
        faults = Prop("Faults"), agent_found = S.agent ~= nil }
    end,
  })
  TheoryUpdater.Setup({ repo = UPDATE_REPO, version = DRIVER_VERSION, log = function(m) Dbg("Updater:", m) end })
end

function OnDriverDestroyed()
  if S.agent then
    C4:SendToDevice(S.agent, "DYSON_BYE", { DEVICE = tostring(C4:GetDeviceID()) }, true)
  end
end
