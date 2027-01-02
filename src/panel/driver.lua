-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
  Dyson Vacuum Panel for Control4
  Manufacturer: THEORY   Creator: Steven Stogrin

  A Navigator web view (UI Button proxy) showing a Dyson Robot Vacuum's
  status with Start / Pause / Dock, cleaning modes and room selection.
  Pick the robot in the "Dyson Robot" property, the same way the Dyson
  Robot Vacuum driver does (chosen automatically when there is only one). The page talks to
  this driver through the UI Button JavaScript API; this driver relays to the
  vacuum driver, which relays to My Dyson Agent.
]]

DRIVER_VERSION = "2027.01.01.12"

require("hub_reporter")
require("theory_updater")
UPDATE_REPO = "theoryav/control4-dyson"
VACUUM_C4Z = "dyson_robot_vacuum.c4z"
AGENT_C4Z = "my_dyson_agent.c4z"
PROXY = 5001
PANEL_URL = "controller://driver/dyson_vacuum_panel/index.html"

S = { vacuums = {}, vacuum = nil, json = nil }

local function Prop(n) return (Properties and Properties[n]) or "" end

function Dbg(...)
  if not DEBUG_ON then return end
  local t = {}
  for i = 1, select("#", ...) do t[#t + 1] = tostring(select(i, ...)) end
  print("[Dyson Panel] " .. table.concat(t, " "))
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
    print("[Dyson Panel] Debug Mode On - turns Off automatically in " .. DEBUG_MINUTES .. " minutes")
    debugTimer = C4:SetTimer(DEBUG_MINUTES * 60000, function()
      debugTimer = nil
      DEBUG_ON = false
      if Properties then Properties["Debug Mode"] = "Off" end
      C4:UpdateProperty("Debug Mode", "Off")
      print("[Dyson Panel] Debug Mode Off (" .. DEBUG_MINUTES .. " minute limit reached)")
    end)
  elseif was then
    print("[Dyson Panel] Debug Mode Off")
  end
end

local shown = {}
function SetProp(n, v)
  v = tostring(v == nil and "" or v)
  if shown[n] == v then return end
  shown[n] = v
  C4:UpdateProperty(n, v)
end

---------------------------------------------------------------------------
-- vacuum selection
---------------------------------------------------------------------------
-- Candidates come from three places: the vacuum driver's file name, My Dyson
-- Agent (every vacuum that registered with it), and the vacuums that have
-- answered this panel. Labels: "<name> (device <id>)".
S.found = {}        -- id -> { name = ..., src = { file/agent/reply = true } }

local function Found(id, name, src)
  id = tonumber(id)
  if not id or id == C4:GetDeviceID() then return end
  local f = S.found[id] or { src = {} }
  -- prefer the name given to the driver in Composer; otherwise the robot's name
  -- prefer the robot's own name (from My Dyson Agent), as the vacuum driver shows it
  if name and name ~= "" and (not f.name or (src == "agent" and not f.src.agent)) then f.name = name end
  f.src[src] = true
  S.found[id] = f
end

local function ByFileName(fname)
  local ok, devs = pcall(C4.GetDevicesByC4iName, C4, fname)
  Dbg("GetDevicesByC4iName", fname, ok and type(devs) or "error", ok and type(devs) == "table" and (function() local t = {} for k, v in pairs(devs) do t[#t + 1] = tostring(k) .. "=" .. tostring(v) end return table.concat(t, ",") end)() or tostring(devs))
  local out = {}
  if ok and type(devs) == "table" then
    for k, v in pairs(devs) do
      local id = tonumber(k) or tonumber(v)
      local name = tonumber(k) and v or k
      if id then out[#out + 1] = { id = id, name = type(name) == "string" and name or nil } end
    end
  end
  return out
end

function FindAgent()
  for _, d in ipairs(ByFileName(AGENT_C4Z)) do return d.id end
  return nil
end

function Discover()
  for _, d in ipairs(ByFileName(VACUUM_C4Z)) do Found(d.id, d.name, "file") end
  S.agent = FindAgent()
  if S.agent then
    C4:SendToDevice(S.agent, "DYSON_LIST_VACUUMS", { DEVICE = tostring(C4:GetDeviceID()) }, true)
  end
  ListVacuums()
end

function ListVacuums()
  S.vacuums = {}
  local names, current = {}, nil
  local ids = {}
  for id in pairs(S.found) do ids[#ids + 1] = id end
  table.sort(ids)
  local nFile, nAgent = 0, 0
  for _, id in ipairs(ids) do
    local f = S.found[id]
    if f.src.file then nFile = nFile + 1 end
    if f.src.agent then nAgent = nAgent + 1 end
    local label = tostring(f.name or "Dyson Robot Vacuum"):gsub("[,|~]", " ")
    if S.vacuums[label] then label = label .. " " .. id end
    names[#names + 1] = label
    S.vacuums[label] = id
    if id == S.vacuum then current = label end
  end
  SetProp("Vacuums Found", #ids .. " (by file name " .. nFile .. ", from My Dyson Agent " .. nAgent .. ")"
    .. (S.agent and "" or " - My Dyson Agent not found"))
  if #names == 0 then
    C4:UpdatePropertyList("Dyson Robot", "(none found)", "(none found)")
    if not S.vacuum then SetProp("Status", "No Dyson Robot Vacuum driver found - add one, then run Refresh") end
    return
  end
  if not current and not S.vacuum and #names == 1 then
    current = names[1]
    S.vacuum = S.vacuums[current]
    C4:PersistSetValue("Vacuum", S.vacuum)
    Hello()
  end
  if not current then names[#names + 1] = "(choose a robot)"; current = "(choose a robot)" end
  C4:UpdatePropertyList("Dyson Robot", table.concat(names, ","), current)
  if not S.vacuum then SetProp("Status", "Choose the robot in the Dyson Robot property") end
end

function Hello()
  if not S.vacuum then
    SetProp("Status", "Choose the robot in the Dyson Robot property")
    return
  end
  C4:SendToDevice(S.vacuum, "PANEL_HELLO", { DEVICE = tostring(C4:GetDeviceID()) }, true)
end

---------------------------------------------------------------------------
-- state to the page
---------------------------------------------------------------------------
function Publish(json)
  S.json = json
  -- the page reads this variable (subscribeToVariable) ...
  C4:SetVariable("PANEL_STATE", json)
  -- ... and also gets it as a DataToUI, whichever channel the Navigator delivers
  pcall(C4.SendDataToUI, C4, "PANEL_STATE", { json = json })
  -- and as plain XML, which the Navigator turns into JSON for the page
  local x = json:gsub("&", "&amp;"):gsub("<", "&lt;"):gsub(">", "&gt;")
  pcall(C4.SendDataToUI, C4, "<panel_state>" .. x .. "</panel_state>")
end

function ApplyState(json)
  if type(json) ~= "string" or json == "" then return end
  Publish(json)
  local ok, t = pcall(C4.JsonDecode, C4, json)
  if not ok or type(t) ~= "table" then return end
  if S.vacuum and not (S.found[S.vacuum] and S.found[S.vacuum].name) then
    Found(S.vacuum, t.name, "reply"); ListVacuums()
  end
  local battery = tonumber(t.battery)
  local text = tostring(t.text or "")
  SetProp("Status", tostring(t.name or "") .. ": " .. text .. (battery and (" - " .. battery .. "%") or ""))
  -- Navigator tile icon follows the robot
  local icon
  if t.online ~= true then icon = "offline"
  elseif t.fault == true then icon = "fault"
  elseif t.cleaning == true then icon = "cleaning"
  elseif t.paused == true then icon = "paused"
  elseif t.docked == true then icon = "docked"
  else icon = "idle" end
  local desc = text .. (battery and (" - " .. battery .. "%") or "")
  if S.icon ~= icon or S.desc ~= desc then
    S.icon, S.desc = icon, desc   -- the tile keeps one fixed icon; state shows on the page
  end
end

---------------------------------------------------------------------------
-- commands from the page
---------------------------------------------------------------------------
local function Get(t, k)
  return t[k] or t[k:lower()] or t[k:upper()]
end

-- The page sends C4.sendCommand("PANEL", '{"action":..,"mode":..,"rooms":..}', true, true)
function PageCommand(tParams)
  local action = Get(tParams, "ACTION")
  -- some Navigator versions may pass the JSON as one string parameter
  if not action then
    for _, v in pairs(tParams) do
      if type(v) == "string" and v:find('"action"') then
        local ok, t = pcall(C4.JsonDecode, C4, v)
        if ok and type(t) == "table" then tParams = t; action = Get(t, "ACTION") end
      end
    end
  end
  action = tostring(action or ""):upper()
  S.pageSeen = os.date("%Y-%m-%d %H:%M:%S") .. " " .. action
  if action == "LOG" then
    local text = tostring(Get(tParams, "TEXT") or "")
    S.pageLog = S.pageLog or {}
    table.insert(S.pageLog, os.date("%H:%M:%S") .. " " .. text)
    while #S.pageLog > 20 do table.remove(S.pageLog, 1) end
    pcall(HubReporter.Log, "info", "Page: " .. text)
    Dbg("Page:", text)
    return
  end
  pcall(HubReporter.Log, "info", "Page command " .. action)
  Dbg("Page command", action, tostring(Get(tParams, "MODE") or ""), tostring(Get(tParams, "ROOMS") or ""))
  if action == "GET_STATE" or action == "" then
    if S.json then
      -- re-send with a changed value so variable subscribers are notified
      Publish(S.json:gsub('"seq":(%d+)', function(n) return '"seq":' .. (tonumber(n) + 1000000) end, 1))
    end
    Hello()
    return
  end
  if not S.vacuum then return end
  C4:SendToDevice(S.vacuum, "PANEL_CMD", {
    DEVICE = tostring(C4:GetDeviceID()), ACTION = action,
    MODE = tostring(Get(tParams, "MODE") or ""), ROOMS = tostring(Get(tParams, "ROOMS") or ""),
  }, true)
end

---------------------------------------------------------------------------
-- Control4 entry points
---------------------------------------------------------------------------
function ExecuteCommand(strCommand, tParams)
  tParams = tParams or {}
  if strCommand == "PANEL_STATE" then ApplyState(tParams.JSON); return end
  if strCommand == "DYSON_VACUUMS" then
    for item in tostring(tParams.ITEMS or ""):gmatch("[^|]+") do
      local id, name = item:match("^(%d+)~(.*)$")
      if id then Found(id, name, "agent") end
    end
    ListVacuums()
    return
  end
  if strCommand == "PANEL" or strCommand == "GET_STATE" then
    if strCommand == "GET_STATE" then tParams.ACTION = "GET_STATE" end
    PageCommand(tParams)
    return
  end
  if strCommand == "LUA_ACTION" then
    if tParams.ACTION == "Refresh" then
      C4:SendToProxy(PROXY, "URL_CHANGED", { url = PANEL_URL })
      Discover(); Hello()
    end
    return
  end
end

function ReceivedFromProxy(idBinding, strCommand, tParams)
  -- SELECT opens the web view; nothing else to do
  Dbg("Proxy", idBinding, strCommand)
end

function UIRequest(strCommand, tParams)
  ExecuteCommand(strCommand, tParams)
  return ""
end

function OnPropertyChanged(strProperty)
  local v = Prop(strProperty)
  if strProperty == "Dyson Robot" then
    local id = S.vacuums[v]
    if id and id ~= S.vacuum then
      if S.vacuum then C4:SendToDevice(S.vacuum, "PANEL_BYE", { DEVICE = tostring(C4:GetDeviceID()) }, true) end
      S.vacuum = id
      C4:PersistSetValue("Vacuum", id)
      Hello()
    end
  elseif strProperty == "Debug Mode" then
    SetDebug(v == "On")
  end
end

function OnDriverInit()
  C4:AddVariable("PANEL_STATE", "{}", "STRING", true, false)
end

function OnDriverLateInit()
  SetDebug(Prop("Debug Mode") == "On")
  -- the add-ons must never stop the panel from starting
  local ok, err = pcall(HubSetup)
  if not ok then print("[Dyson Panel] Add-on setup failed: " .. tostring(err)) end
  -- PersistGetValue returns no value at all for a key never stored (new driver),
  -- so read it into a local before tonumber()
  local saved = C4:PersistGetValue("Vacuum")
  local id = tonumber(saved or "")
  if id then S.vacuum = id end
  SetProp("Status", "Waiting for the vacuum...")
  C4:SetTimer(1500, function() Discover(); Hello() end)
  -- send the web view address at runtime as well as in driver.xml
  C4:SetTimer(3000, function() C4:SendToProxy(PROXY, "URL_CHANGED", { url = PANEL_URL }) end)
  C4:SetTimer(8000, function() Discover() end)
  C4:SetTimer(300000, function() Discover(); Hello() end, true)
end

---------------------------------------------------------------------------
-- Driver Hub reporting and GitHub updates
---------------------------------------------------------------------------
function PanelReport()
  local n = 0
  for _ in pairs(S.found) do n = n + 1 end
  local t = {
    "Dyson Vacuum Panel " .. DRIVER_VERSION,
    "Status: " .. Prop("Status"),
    "Vacuum device: " .. tostring(S.vacuum or "none chosen"),
    "Vacuums found: " .. Prop("Vacuums Found") .. " (" .. n .. " candidates)",
    "Web page URL: " .. PANEL_URL,
    "Last state sent to page: " .. (S.json and (#S.json .. " bytes") or "none yet"),
    "Last message from page: " .. (S.pageSeen or "none yet"),
    "Page log:",
  }
  for _, l in ipairs(S.pageLog or {}) do t[#t + 1] = "  " .. l end
  return table.concat(t, "\n")
end

function HubSetup()
  HubReporter.Setup({
    name = "Dyson Vacuum Panel",
    version = DRIVER_VERSION,
    actions = {
      { id = "panel_report", label = "Panel Report", readonly = true,
        description = "Which vacuum the panel follows, how it was found, and whether state reaches the page",
        run = function() return PanelReport() end },
      { id = "panel_state", label = "Panel State", readonly = true,
        description = "The JSON state last sent to the web page",
        run = function() return S.json or "No state received from the vacuum yet" end },
    },
    state = function() return { status = Prop("Status"), vacuum = S.vacuum } end,
  })
  TheoryUpdater.Setup({ repo = UPDATE_REPO, version = DRIVER_VERSION, log = function(m) Dbg("Updater:", m) end })
end

function OnDriverDestroyed()
  if S.vacuum then C4:SendToDevice(S.vacuum, "PANEL_BYE", { DEVICE = tostring(C4:GetDeviceID()) }, true) end
end
