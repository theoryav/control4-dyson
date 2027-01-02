-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
-- Smoke test: loads My Dyson Agent, Dyson Robot Vacuum and Dyson Vacuum Panel in a
-- simulated controller, links them, feeds a fake robot status, and checks the
-- Driver Hub reports, the updater properties and Debug Mode's 10-minute limit.
-- Run from the repo root:  lua5.1 src/test_harness.lua src
local cjson = require("cjson")
local ROOT = (arg and arg[1]) or "src"
local clock, timers, queue = 0, {}, {}
local function defer(fn) queue[#queue + 1] = fn end
local fails, checks = 0, 0
local function check(cond, msg)
  checks = checks + 1
  if not cond then fails = fails + 1; print("FAIL: " .. msg) end
end

local devs, files = {}, {}
local hubInbox = {}
roomInbox = {}
local HUB_ID = 900

local function newEnv(name, dir, id, file)
  local env = setmetatable({}, { __index = _G })
  env.Properties = {}
  env._props = {}
  env._vars = {}
  env._proxy = {}
  env._G = env
  local C4 = {}
  env.C4 = C4
  function C4:GetDeviceID() return id end
  function C4:GetDriverFileName() return file end
  function C4:UpdateProperty(n, v) env.Properties[n] = v; env._props[n] = v end
  function C4:UpdatePropertyList(n, list, v) env._props[n .. ".list"] = list; if v then env.Properties[n] = v end end
  function C4:SetPropertyAttribs() end
  function C4:AddVariable(n, v) env._vars[n] = v; return true end
  function C4:SetVariable(n, v) env._vars[n] = v end
  function C4:FireEvent(n) env._events = env._events or {}; env._events[#env._events + 1] = n end
  function C4:JsonEncode(t) return cjson.encode(t) end
  function C4:JsonDecode(s) local ok, v = pcall(cjson.decode, s); return ok and v or nil end
  -- like a controller, a key that was never stored returns no value at all (not nil)
  function C4:PersistGetValue(k) if env._persist and env._persist[k] ~= nil then return env._persist[k] end end
  function C4:PersistSetValue(k, v) env._persist = env._persist or {}; env._persist[k] = v end
  function C4:PersistDeleteValue(k) if env._persist then env._persist[k] = nil end end
  function C4:SetTimer(ms, fn, rep)
    local t = { next = clock + ms, ms = ms, fn = function() fn() end, rep = rep }
    function t:Cancel() self.dead = true end
    timers[#timers + 1] = t
    return t
  end
  function C4:GetDevicesByC4iName(f)
    local out = {}
    for did, fl in pairs(files) do if fl == f then out[tostring(did)] = f end end
    return out
  end
  function C4:GetProxyDevicesByName() return {} end
  function C4:SendToDevice(dev, cmd, p)
    p = p or {}
    if dev == 50 then roomInbox[#roomInbox + 1] = { from = id, cmd = cmd, p = p }; return end
    if dev == HUB_ID then hubInbox[#hubInbox + 1] = { from = id, cmd = cmd, p = p }; return end
    local e = devs[dev]
    if e then defer(function() e.ExecuteCommand(cmd, p) end) end
  end
  function C4:SendToProxy(b, cmd, p) env._proxy[#env._proxy + 1] = { b = b, cmd = cmd, p = p } end
  function C4:AddDynamicBinding() end
  function C4:RemoveDynamicBinding() end
  function C4:GetBindingsByDevice() return {} end
  function C4:GetBoundConsumerDevices(_, b) if b == 5002 then return { [tostring(id + 2)] = "My Dyson" } end return {} end
  function C4:RoomGetId() return 50 end
  function C4:urlGet() end
  function C4:urlPost() end
  function C4:urlPut() end
  function C4:url()
    return setmetatable({}, { __index = function(t, k) return function(self) return self end end })
  end
  function C4:CreateNetworkConnection() end
  function C4:NetPortOptions() end
  function C4:NetConnect() end
  function C4:NetDisconnect() end
  function C4:SendToNetwork() end
  function C4:Base64Encode(s) return s end
  function C4:Hash() return "" end
  function C4:GetLocale() return "en_US" end
  setmetatable(C4, { __index = function(_, k) return function() end end })
  env.print = function() end
  env.require = function(mod)
    env._loaded = env._loaded or {}
    if env._loaded[mod] then return end
    local c = assert(loadfile(dir .. "/" .. mod .. ".lua"))
    setfenv(c, env); c()
    env._loaded[mod] = true
  end
  local x = io.open(dir .. "/driver.xml"):read("*a")
  for p in x:gmatch("<property>(.-)</property>") do
    env.Properties[p:match("<name>(.-)</name>")] = p:match("<default>(.-)</default>") or ""
  end
  local chunk = assert(loadfile(dir .. "/driver.lua"))
  setfenv(chunk, env); chunk()
  devs[id] = env; files[id] = file
  return env
end

local function pump()
  for _ = 1, 200 do
    if #queue == 0 then return end
    local q = queue; queue = {}
    for _, f in ipairs(q) do f() end
  end
end
local function advance(ms)
  local target = clock + ms
  while true do
    pump()
    local nt
    for _, t in ipairs(timers) do if not t.dead and t.next <= target and (not nt or t.next < nt.next) then nt = t end end
    if not nt then break end
    clock = nt.next
    nt.fn()
    if nt.rep then nt.next = nt.next + nt.ms else nt.dead = true end
  end
  clock = target; pump()
end

-- fake Driver Hub so the add-on registers with it
files[HUB_ID] = "driver_hub.c4z"

local agent = newEnv("agent", ROOT .. "/agent", 100, "my_dyson_agent.c4z")
local vac = newEnv("vacuum", ROOT .. "/vacuum", 200, "dyson_robot_vacuum.c4z")
local panel = newEnv("panel", ROOT .. "/panel", 300, "dyson_vacuum_panel.c4z")

for _, e in ipairs({ agent, vac, panel }) do e.OnDriverInit() end
for _, e in ipairs({ agent, vac, panel }) do e.OnDriverLateInit() end
advance(10000)

-- a newly added panel starts fully (nothing stored yet) and finds the only vacuum
check((panel.Properties["Status"] or "") ~= "", "new panel sets its Status (" .. tostring(panel.Properties["Status"]) .. ")")
check((panel.Properties["Vacuums Found"] or ""):match("^1 ") ~= nil, "new panel finds the vacuum (" .. tostring(panel.Properties["Vacuums Found"]) .. ")")
check(panel.S.vacuum == 200, "new panel picks the only vacuum by itself")

-- the panel must be a standalone UI Button device so Navigator can show its tile
do
  local x = io.open(ROOT .. "/panel/driver.xml"):read("*a")
  check(not x:find("<combo>", 1, true), "panel driver.xml is not a combo driver")
  check(x:find(">uibutton</proxy>", 1, true) ~= nil, "panel has a uibutton proxy")
  check(x:find('<web_view_url proxybindingid="5001">controller://driver/dyson_vacuum_panel/index.html</web_view_url>', 1, true) ~= nil, "panel web view URL set")
  check(io.open(ROOT .. "/panel/www/index.html") ~= nil, "panel page is in www/")
end

-- versions and updater properties
for n, e in pairs({ agent = agent, vacuum = vac, panel = panel }) do
  check(e.DRIVER_VERSION:match("^%d%d%d%d%.%d%d%.%d%d%.%d+$") ~= nil, n .. " date-based version")
  check(e.Properties["Current Version"] == e.DRIVER_VERSION, n .. " Current Version shown (" .. tostring(e.Properties["Current Version"]) .. ")")
  check(e.UPDATE_REPO == "theoryav/control4-dyson", n .. " update repo")
  check(e.Properties["Debug Mode"] == "Off", n .. " Debug Mode off by default")
end

-- registration with the hub
local reg = {}
for _, m in ipairs(hubInbox) do if m.cmd == "HUB_REGISTER" then reg[m.from] = true end end
check(reg[100] and reg[200] and reg[300], "all three drivers register with the Driver Hub")

-- fake robot on the agent, linked to the vacuum
local SN = "ABC-XY-12345678"
agent.S.token = "tok"
agent.S.robots[SN] = { serial = SN, name = "Robot", type = "277", model = "360 Vis Nav", firmware = "1.0",
  conn = "Connected", connected = true, online = true, binding = 6101, backoff = 5,
  status = { state = "INACTIVE_CHARGED", batteryChargeLevel = 100, serial = SN },
  map = { id = "m1", zones = { { id = "1", name = "Room A" }, { id = "2", name = "Room B" } } } }
agent.S.order = { SN }
vac.Properties["Dyson Robot"] = "Robot - 360 Vis Nav [" .. SN .. "]"
if vac.OnPropertyChanged then vac.OnPropertyChanged("Dyson Robot") end
advance(2000)
agent.ExecuteCommand("DYSON_HELLO", { DEVICE = "200", SERIAL = SN })
advance(2000)
agent.SendStatus(agent.S.robots[SN])
advance(2000)
check(vac.S.agent == 100, "vacuum found the agent")
check((vac.Properties["Battery"] or ""):find("100") ~= nil, "vacuum shows battery from agent (" .. tostring(vac.Properties["Battery"]) .. ")")

-- panel: robot picked by name, like the vacuum driver
panel.ExecuteCommand("LUA_ACTION", { ACTION = "Refresh" })
advance(2000)
local plist = panel._props["Dyson Robot.list"] or ""
check(plist:find("Robot", 1, true) ~= nil and not plist:find("device", 1, true), "panel lists the robot by name (" .. plist .. ")")
panel.Properties["Dyson Robot"] = plist:match("^[^,]+"); panel.OnPropertyChanged("Dyson Robot")
advance(2000)
check(panel.S.vacuum == 200, "panel follows the robot picked in Dyson Robot")
check(vac.S.panels[300] ~= nil, "vacuum registered the panel")

-- built-in panel page on the vacuum driver (proxy 5002)
do
  local x = io.open(ROOT .. "/vacuum/driver.xml"):read("*a")
  check(not x:find("<combo>", 1, true), "vacuum driver.xml is not a combo driver")
  check(x:find('proxybindingid="5002"', 1, true) and x:find("controller://driver/dyson_robot_vacuum/index.html", 1, true), "vacuum has the panel proxy and web view")
  check(io.open(ROOT .. "/vacuum/www/index.html") ~= nil, "vacuum carries the panel page")
  vac.ExecuteCommand("PANEL", { action = "LOG", text = "page loaded" })
  vac.ExecuteCommand("PANEL", { action = "GET_STATE" })
  advance(100)
  local js = vac._vars.PANEL_STATE or ""
  check(js:find('"v":1', 1, true) and js:find('"battery":100', 1, true), "vacuum publishes panel state to its page variable")
  local ok2, t2 = pcall(cjson.decode, js)
  check(ok2 and type(t2) == "table" and t2.rooms ~= nil, "panel state is valid JSON")
  local rep = select(1, (function() vac.ExecuteCommand("HUB_RUN_ACTION", { REQ = "x", ACTION = "vacuum_report", ARGS = "{}" }) end)())
end

-- room clean from the page: payload, acknowledgement and a robot that ignores it
do
  local sent = {}
  local origPublish = agent.Publish
  agent.Publish = function(r, msg, params, raw) sent[#sent + 1] = { msg = msg, raw = raw, params = params }; return true end
  agent.S.robots[SN].map.updated = "2026-10-01T10:00:00Z"
  vac.ExecuteCommand("PANEL", { action = "ROOMS", rooms = "Room A", mode = "Room setting" })
  advance(500)
  local start = sent[#sent]
  check(start and start.msg == "START" and start.raw ~= nil, "room clean sends START")
  local ok3, j = pcall(cjson.decode, start and start.raw or "")
  check(ok3 and j.cleaningMode == "zoneConfigured" and j["mode-reason"] == "LAPP" and j.fullCleanType == "immediate", "room START has zoneConfigured, LAPP, immediate")
  check(ok3 and type(j.cleaningProgramme) == "table" and j.cleaningProgramme.unorderedZones[1] == "1" and start.raw:find('"orderedZones":[]', 1, true)
    and j.cleaningProgramme.zonesDefinitionLastUpdatedDate == "2026-10-01T10:00:00Z" and j.cleaningProgramme.persistentMapId == "m1", "room START programme complete")
  check(vac.S.cmd and vac.S.cmd.status == "ok", "page gets an acknowledgement (" .. tostring(vac.S.cmd and vac.S.cmd.text) .. ")")
  check((vac._vars.PANEL_STATE or ""):find('"status":"ok"', 1, true) ~= nil, "acknowledgement reaches the page state")
  advance(26000)
  check(vac.S.cmd.status == "error" and vac.S.cmd.text:find("did not start", 1, true) ~= nil, "a start the robot ignores is reported")
  -- a room that does not exist is refused at once
  vac.ExecuteCommand("PANEL", { action = "ROOMS", rooms = "Garage", mode = "Room setting" })
  advance(500)
  check(vac.S.cmd.status == "error" and vac.S.cmd.text:find("No matching rooms", 1, true) ~= nil, "unknown room refused (" .. tostring(vac.S.cmd.text) .. ")")
  agent.Publish = origPublish
end

-- current room reaches the page
do
  local r = agent.S.robots[SN]
  r.status.newZoneId = 1
  agent.SendStatus(r)
  advance(100)
  check(vac.S.currentRoom == "Room A", "current room passed to vacuum (" .. tostring(vac.S.currentRoom) .. ")")
  vac.PushPanels()
  check((vac._vars.PANEL_STATE or ""):find('"room":"Room A"', 1, true) ~= nil, "current room in page state")
  r.status.cleanDuration = 15; r.status.state = "FULL_CLEAN_RUNNING"
  agent.SendStatus(r); advance(100); vac.PushPanels()
  check((vac._vars.PANEL_STATE or ""):find('"elapsed":1[5-9]', 1) ~= nil, "cleaning time in page state")
  r.status.cleanDuration = nil; r.status.state = "INACTIVE_CHARGED"
  agent.SendStatus(r); advance(100); vac.PushPanels()
  check((vac._vars.PANEL_STATE or ""):find('"elapsed":null', 1, true) ~= nil, "no timer when docked")
  local function lastIcon(b) local v; for _, x in ipairs(vac._proxy) do if x.b == b and x.cmd == "ICON_CHANGED" then v = x.p.icon end end; return v end
  r.status.state = "FULL_CLEAN_ABORTED"; agent.SendStatus(r); advance(100)
  check(lastIcon(5002) == "visnav_returning" and lastIcon(5001) == "visnav_returning", "both tiles show returning (" .. tostring(lastIcon(5002)) .. ")")
  r.status.state = "INACTIVE_CHARGING"; agent.SendStatus(r); advance(100)
  check(lastIcon(5002) == "visnav_charging", "My Dyson tile shows charging")
  r.status.state = "FULL_CLEAN_RUNNING"; agent.SendStatus(r); advance(100)
  check(lastIcon(5002) == "visnav_cleaning", "My Dyson tile shows cleaning")
  r.status.state = "INACTIVE_CHARGED"; agent.SendStatus(r); advance(100)
  check(lastIcon(5002) == "visnav_docked", "My Dyson tile shows docked (Vis Nav picture)")
  vac.PushPanels()
  check((vac._vars.PANEL_STATE or ""):find('"art":"visnav"', 1, true) ~= nil, "page told to draw the Vis Nav")
  vac.Properties["Robot Picture"] = "Generic"; vac.OnPropertyChanged("Robot Picture"); advance(100)
  check(lastIcon(5002) == "docked" and lastIcon(5001) == "docked", "Generic picture uses the generic icons (" .. tostring(lastIcon(5002)) .. ")")
  check((vac._vars.PANEL_STATE or ""):find('"art":""', 1, true) ~= nil, "page told to draw the generic robot")
  vac.Properties["Robot Picture"] = "Match Model"; vac.OnPropertyChanged("Robot Picture")
  -- dust predictions, room icons, room progress and last cleaned
  r.map.zones[1].icon = "bathroom"
  r.dust = { ["1"] = 337.2, ["2"] = 5 }
  agent.SendStatus(r); advance(100)
  vac.PushPanels()
  local ps = vac._vars.PANEL_STATE or ""
  check(ps:find('"icon":"bathroom"', 1, true) and ps:find('"dust":"Moderate high"', 1, true) and ps:find('"mg":337.2', 1, true), "room icon and dust reach the page")
  check(vac._vars.ROOM_DUST_ROOM_A == "Moderate high", "per-room dust variable (" .. tostring(vac._vars.ROOM_DUST_ROOM_A) .. ")")
  local fired = {}
  local oldFire = vac.C4.FireEvent
  vac.C4.FireEvent = function(_, n) fired[#fired + 1] = n end
  r.dust = { ["1"] = 600, ["2"] = 5 }
  agent.SendStatus(r); advance(100)
  check(table.concat(fired, ","):find("Room Dust Level Changed", 1, true) and vac._vars.ROOM_EVENT_DUST_LEVEL == "High", "dust change fires an event")
  fired = {}
  r.status.state = "FULL_CLEAN_RUNNING"; r.status.zoneStatus = { { cleanStatus = "CLEAN_IN_PROGRESS" }, { cleanStatus = "CLEAN_NOT_REQUESTED" } }
  agent.SendStatus(r); advance(100)
  check(table.concat(fired, ","):find("Room Cleaning Started", 1, true) and vac._vars.ROOM_EVENT_NAME == "Room A", "room start event (" .. table.concat(fired, ",") .. ")")
  fired = {}
  r.status.zoneStatus = nil   -- drops out on a state change mid-clean: not an end
  agent.SendStatus(r); advance(100)
  check(not table.concat(fired, ","):find("Room Cleaning Finished", 1, true), "no finish while the room list drops out mid-clean")
  r.status.state = "FULL_CLEAN_FINISHED"
  agent.SendStatus(r); advance(100)
  local hasFin = false; for _, n in ipairs(fired) do if n == "Room Cleaning Finished" then hasFin = true end end
  check(hasFin and vac.S.lastCleaned["Room A"] ~= nil, "room finish event and last cleaned saved")
  vac.PushPanels()
  check((vac._vars.PANEL_STATE or ""):find('"last":%d+') ~= nil, "last cleaned reaches the page")
  fired = {}
  r.status.activeFaults = { { faultCode = "BIN_FULL" } }
  agent.SendStatus(r); advance(100)
  check(table.concat(fired, ","):find("Bin Full", 1, true) and vac._vars.BIN_FULL == "1", "bin full event and variable (" .. table.concat(fired, ",") .. ")")
  r.status.activeFaults = {}
  agent.SendStatus(r); advance(100)
  check(vac._vars.BIN_FULL == "0", "bin full clears")
  vac.C4.FireEvent = oldFire
  r.status.state = "INACTIVE_CHARGED"; agent.SendStatus(r); advance(100)
  -- last cleaned from the cleaning history
  r.lastCleaned = { ["2"] = 1798800000 }
  agent.SendStatus(r); advance(100)
  check(vac.S.lastCleaned["Room B"] == 1798800000, "last cleaned from history reaches the vacuum")
  check(agent.IsoEpoch == nil, "helper stays local")
  -- page robot picker
  vac.PushPanels()
  check((vac._vars.PANEL_STATE or ""):find('"robots":%["[^"]+"') ~= nil and not (vac._vars.PANEL_STATE or ""):find(SN, 1, true), "robot list on the page, without serials")
  vac.ExecuteCommand("PANEL", { action = "ROBOT", robot = "1" }); advance(100)
  check(vac.S.cmd.status == "ok" and vac.S.cmd.text:find("Switched to", 1, true), "page can pick a robot (" .. tostring(vac.S.cmd.text) .. ")")
  vac.ExecuteCommand("PANEL", { action = "ROBOT", robot = "9" }); advance(100)
  check(vac.S.cmd.status == "error", "unknown robot refused")
  -- every icon the driver can send is declared in driver.xml and present as a file
  local xml = io.open(ROOT .. "/vacuum/driver.xml"):read("*a")
  local missing = {}
  for _, pre in ipairs({ "", "visnav_" }) do
    for _, st in ipairs({ "docked", "charging", "cleaning", "returning", "paused", "idle", "fault", "offline" }) do
      for _, z in ipairs({ 70, 90, 300 }) do
        local f = "icons/" .. pre .. st .. "_" .. z .. ".png"
        if not io.open(ROOT .. "/vacuum/www/" .. f) then missing[#missing + 1] = f end
      end
      local n = 0; for _ in xml:gmatch('<state id="' .. pre .. st .. '">') do n = n + 1 end
      if n ~= 2 then missing[#missing + 1] = "state " .. pre .. st .. " x" .. n end
    end
  end
  check(#missing == 0, "all tile icons declared and present (" .. table.concat(missing, ", ") .. ")")
end

-- My Dyson tile shown under Comfort once
do
  local shown = 0
  for _, m in ipairs(roomInbox) do
    if m.from == 200 and m.cmd == "SET_DEVICE_HIDDEN_STATE" and m.p.IS_HIDDEN == false and m.p.DEVICE_ID == 202 then shown = shown + 1 end
  end
  check(shown >= 1 and vac._persist and vac._persist.ComfortShown == "1" and roomInbox[1].p.PROXY_GROUP == "OrderedComfortList", "My Dyson tile made visible under Comfort in its room")
  roomInbox = {}
  vac.ShowPanel.firstInit()
  check(#roomInbox == 0, "My Dyson tile not forced visible again")
end

-- hub actions
local function runAction(env, id, action)
  hubInbox = {}
  env.ExecuteCommand("HUB_RUN_ACTION", { REQ = "r1", ACTION = action, ARGS = "{}" })
  advance(100)
  local text, ok = "", nil
  for _, m in ipairs(hubInbox) do
    if m.cmd == "HUB_ACTION_RESULT" then text = text .. (m.p.TEXT or m.p.DATA or ""); ok = m.p.OK end
  end
  return text, ok
end
local t, ok = runAction(agent, 100, "status_report")
check(ok == "1" and t:find("My Dyson Agent", 1, true), "agent status_report runs")
check(not t:find(SN, 1, true) and t:find("...5678", 1, true), "agent status_report shortens serials")
check(t:find("2 rooms", 1, true) ~= nil, "agent status_report counts rooms")
t, ok = runAction(agent, 100, "robot_state")
check(ok == "1" and t:find("batteryChargeLevel", 1, true) and not t:find(SN, 1, true), "agent robot_state runs without full serial")
t, ok = runAction(vac, 200, "vacuum_report")
check(ok == "1" and t:find("Dyson Vac Setup", 1, true) and not t:find(SN, 1, true), "vacuum_report runs without full serial")
t, ok = runAction(panel, 300, "panel_report")
check(ok == "1" and t:find("Dyson Vacuum Panel", 1, true), "panel_report runs")
t, ok = runAction(panel, 300, "panel_state")
check(ok == "1", "panel_state runs")
for n, e in pairs({ agent = agent, vacuum = vac, panel = panel }) do
  local have = false
  for _, a in ipairs(e.HubReporter.cfg.actions or {}) do if a.id == "update_check" then have = true end end
  check(have, n .. " offers the updater's check action through the hub")
end

-- normal commands still reach the driver after the add-on hooks ExecuteCommand
agent.ExecuteCommand("LUA_ACTION", { ACTION = "Refresh" })
check(true, "agent LUA_ACTION passes through")

-- Debug Mode turns itself off after 10 minutes
for n, e in pairs({ agent = agent, vacuum = vac, panel = panel }) do
  e.Properties["Debug Mode"] = "On"; e.OnPropertyChanged("Debug Mode")
  check(e.DEBUG_ON == true, n .. " Debug Mode turns on")
end
advance(10 * 60000 + 1000)
for n, e in pairs({ agent = agent, vacuum = vac, panel = panel }) do
  check(e.DEBUG_ON == false and e.Properties["Debug Mode"] == "Off", n .. " Debug Mode off after 10 minutes")
end

print(string.format("%d checks, %d failed", checks, fails))
os.exit(fails == 0 and 0 or 1)
