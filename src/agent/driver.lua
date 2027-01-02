-- Copyright (c) 2026-2027 Steven Stogrin and THEORY. MIT licence, see LICENSE in the source repository.
--[[
  My Dyson Agent for Control4
  Manufacturer: THEORY   Creator: Steven Stogrin

  Signs in to a MyDyson account (email + one-time code), lists the robot
  vacuums on the account, and keeps one cloud connection per robot:
  MQTT 3.1.1 over secure WebSocket to Dyson's AWS IoT broker, authorised with
  the per-robot IoT credentials Dyson issues (custom authorizer headers).

  Robot vacuum drivers ("Dyson Robot Vacuum") find this agent automatically.
]]

DRIVER_VERSION = "2027.01.01.12"

require("hub_reporter")
require("theory_updater")
UPDATE_REPO = "theoryav/control4-dyson"
VACUUM_C4Z = "dyson_robot_vacuum.c4z"
AGENT_C4Z = "my_dyson_agent.c4z"

local API_GLOBAL = "https://appapi.cp.dyson.com"
local API_CHINA = "https://appapi.cp.dyson.cn"
local USER_AGENT = "android client"

local NET_BASE = 6100          -- one dynamic network binding per robot
local MAX_ROBOTS = 8
local WS_PORT = 443
local KEEPALIVE = 60           -- MQTT keepalive (s); AWS IoT allows 30-1200
local PING_EVERY = 40000       -- ms
local BACKOFF_MIN, BACKOFF_MAX = 5, 300

-- robot model types (MQTT root topic) handled by the classic 360 protocol
MODELS = {
  N223 = "360 Eye",
  ["276"] = "360 Heurist",
  ["277"] = "360 Vis Nav",
}

S = {
  token = nil, challengeId = nil,
  robots = {},        -- serial -> robot record
  order = {},         -- serials in display order
  vacuums = {},       -- vacuum device id -> serial ("" = none chosen)
  busy = false,
}

---------------------------------------------------------------------------
-- helpers
---------------------------------------------------------------------------
local function Prop(n) return (Properties and Properties[n]) or "" end

function Dbg(...)
  if not DEBUG_ON then return end
  local t = {}
  for i = 1, select("#", ...) do t[#t + 1] = tostring(select(i, ...)) end
  print("[My Dyson Agent] " .. table.concat(t, " "))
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
    print("[My Dyson Agent] Debug Mode On - turns Off automatically in " .. DEBUG_MINUTES .. " minutes")
    debugTimer = C4:SetTimer(DEBUG_MINUTES * 60000, function()
      debugTimer = nil
      DEBUG_ON = false
      if Properties then Properties["Debug Mode"] = "Off" end
      C4:UpdateProperty("Debug Mode", "Off")
      print("[My Dyson Agent] Debug Mode Off (" .. DEBUG_MINUTES .. " minute limit reached)")
    end)
  elseif was then
    print("[My Dyson Agent] Debug Mode Off")
  end
end

local lastProps = {}
function SetProp(n, v)
  v = tostring(v == nil and "" or v)
  if lastProps[n] == v then return end
  lastProps[n] = v
  C4:UpdateProperty(n, v)
end

function SetError(msg)
  SetProp("Last Error", os.date("%Y-%m-%d %H:%M:%S") .. "  " .. tostring(msg))
  Dbg("ERROR:", msg)
end

local function JsonEncode(t)
  local ok, s = pcall(C4.JsonEncode, C4, t)
  if ok and s then return s end
  return nil
end

local function JsonDecode(s)
  if type(s) ~= "string" or s == "" then return nil end
  local ok, t = pcall(C4.JsonDecode, C4, s)
  if ok and type(t) == "table" then return t end
  return nil
end

local bxor = (bit and bit.bxor) or function(a, b)
  local r, m = 0, 1
  while a > 0 or b > 0 do
    local x, y = a % 2, b % 2
    if x ~= y then r = r + m end
    a, b, m = (a - x) / 2, (b - y) / 2, m * 2
  end
  return r
end

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/"
function Base64(s)
  local out = {}
  for i = 1, #s, 3 do
    local a, b, c = s:byte(i, i + 2)
    local n = a * 65536 + (b or 0) * 256 + (c or 0)
    local c1 = math.floor(n / 262144) % 64
    local c2 = math.floor(n / 4096) % 64
    local c3 = math.floor(n / 64) % 64
    local c4 = n % 64
    out[#out + 1] = B64:sub(c1 + 1, c1 + 1) .. B64:sub(c2 + 1, c2 + 1)
      .. (b and B64:sub(c3 + 1, c3 + 1) or "=") .. (c and B64:sub(c4 + 1, c4 + 1) or "=")
  end
  return table.concat(out)
end

local function RandomBytes(n)
  local t = {}
  for i = 1, n do t[i] = string.char(math.random(0, 255)) end
  return table.concat(t)
end

local function IsoTime()
  return os.date("!%Y-%m-%dT%H:%M:%S") .. ".000Z"
end

local function Clean(s) return (tostring(s or ""):gsub("[|~\r\n]", " ")) end

---------------------------------------------------------------------------
-- HTTP (Dyson cloud API)
---------------------------------------------------------------------------
local function BaseUrl()
  return (Prop("Cloud Region") == "China") and API_CHINA or API_GLOBAL
end

-- cb(ok, code, json, body)
function Api(method, path, body, cb, noAuth)
  local headers = {
    ["User-Agent"] = USER_AGENT,
    ["Accept"] = "application/json",
    ["Content-Type"] = "application/json",
  }
  if S.token and not noAuth then headers["Authorization"] = "Bearer " .. S.token end
  local url = BaseUrl() .. path
  local data = body and JsonEncode(body) or nil
  Dbg("HTTP", method, path)
  local t = C4:url()
  t:SetOption("timeout", 20)
  t:SetOption("fail_on_error", false)
  t:OnDone(function(_, responses, errCode, errMsg)
    local r = responses and responses[#responses] or {}
    local code = tonumber(r.code) or 0
    if errCode and errCode ~= 0 and code == 0 then
      SetError(method .. " " .. path .. " failed: " .. tostring(errMsg))
      if cb then cb(false, 0, nil, nil) end
      return
    end
    Dbg("HTTP", code, path, (r.body or ""):sub(1, 300))
    local ok = code >= 200 and code < 300
    if cb then
      local okcb, err = pcall(cb, ok, code, JsonDecode(r.body), r.body)
      if not okcb then SetError("Handler error: " .. tostring(err)) end
    end
  end)
  if method == "GET" then t:Get(url, headers)
  elseif method == "PUT" then t:Put(url, data or "", headers)
  else t:Post(url, data or "{}", headers) end
end

---------------------------------------------------------------------------
-- account sign-in
---------------------------------------------------------------------------
function SetStatus(s) SetProp("Account Status", s) end

function SaveToken(tok)
  S.token = tok
  C4:PersistSetValue("Token", tok or "")
  C4:PersistSetValue("TokenEmail", tok and Prop("Email") or "")
end

function StartSignIn()
  local email = Prop("Email")
  if email == "" or Prop("Password") == "" then
    SetStatus("Enter the MyDyson email and password, then run Send Verification Code")
    return
  end
  SetStatus("Contacting Dyson...")
  Api("GET", "/v1/provisioningservice/application/Android/version", nil, function()
    Api("POST", "/v3/userregistration/email/userstatus", { email = email }, function(ok, code, j)
      if not ok then
        SetStatus("Sign-in failed (account check, HTTP " .. code .. ")")
        return
      end
      if j and j.accountStatus and j.accountStatus ~= "ACTIVE" then
        SetStatus("MyDyson account is not active (" .. tostring(j.accountStatus) .. ")")
        return
      end
      Api("POST", "/v3/userregistration/email/auth", { email = email }, function(ok2, code2, j2)
        if ok2 and j2 and j2.challengeId then
          S.challengeId = j2.challengeId
          C4:PersistSetValue("Challenge", S.challengeId)
          SetStatus("Code sent - enter the code from Dyson's email in Verification Code")
        elseif code2 == 429 and S.challengeId then
          SetStatus("Too many requests - use the code from the last email Dyson sent")
        else
          SetStatus("Could not request a code (HTTP " .. code2 .. ")")
        end
      end, true)
    end, true)
  end, true)
end

function VerifyCode(code)
  code = tostring(code or ""):gsub("%s", "")
  if code == "" then return end
  if not S.challengeId then
    SetStatus("Run Send Verification Code first")
    return
  end
  SetStatus("Verifying code...")
  Api("POST", "/v3/userregistration/email/verify", {
    challengeId = S.challengeId, email = Prop("Email"),
    otpCode = code, password = Prop("Password"),
  }, function(ok, httpCode, j)
    C4:UpdateProperty("Verification Code", "")
    if ok and j and j.token then
      SaveToken(j.token)
      S.challengeId = nil
      C4:PersistSetValue("Challenge", "")
      SetStatus("Signed in")
      LoadDevices()
    elseif httpCode == 400 or httpCode == 401 then
      SetStatus("Code or password was not accepted - check them and try again")
    else
      SetStatus("Verification failed (HTTP " .. httpCode .. ")")
    end
  end, true)
end

function SignOut()
  for _, r in pairs(S.robots) do Disconnect(r, true) end
  SaveToken(nil)
  S.robots, S.order = {}, {}
  SetStatus("Signed out")
  SetProp("Robots Found", "None")
  CallVacuums()
end

function TokenRejected()
  for _, r in pairs(S.robots) do Disconnect(r, true) end
  SaveToken(nil)
  SetStatus("Re-authorization required - run Send Verification Code")
  C4:FireEvent("Authorization Required")
  CallVacuums()
end

---------------------------------------------------------------------------
-- device list
---------------------------------------------------------------------------
function LoadDevices()
  if not S.token then return end
  Api("GET", "/v3/manifest", nil, function(ok, code, j)
    if code == 401 then TokenRejected(); return end
    if not ok or type(j) ~= "table" then
      SetError("Could not read devices (HTTP " .. code .. ")")
      return
    end
    local seen, names = {}, {}
    local order = {}
    for _, d in ipairs(j) do
      local cc = type(d.connectedConfiguration) == "table" and d.connectedConfiguration or nil
      local mq = cc and type(cc.mqtt) == "table" and cc.mqtt or nil
      local topic = mq and mq.mqttRootTopicLevel or d.type
      if d.serialNumber and topic and MODELS[topic] then
        local sn = d.serialNumber
        local r = S.robots[sn] or { serial = sn, status = {}, online = false, conn = "Idle", backoff = BACKOFF_MIN }
        r.name = (d.name ~= nil and d.name ~= "") and d.name or (d.productName or MODELS[topic])
        r.type = topic
        r.model = MODELS[topic]
        r.firmware = cc and type(cc.firmware) == "table" and cc.firmware.version or ""
        S.robots[sn] = r
        seen[sn] = true
        order[#order + 1] = sn
        names[#names + 1] = r.name .. " (" .. r.model .. ")"
      end
    end
    for sn, r in pairs(S.robots) do
      if not seen[sn] then Disconnect(r, true); S.robots[sn] = nil end
    end
    S.order = order
    SetProp("Robots Found", #names > 0 and table.concat(names, ", ") or "None on this account")
    -- assign network bindings and connect
    for i, sn in ipairs(order) do
      local r = S.robots[sn]
      if i <= MAX_ROBOTS then
        r.binding = NET_BASE + i
        if r.conn == "Idle" or r.conn == "Failed" then Connect(r) end
      else
        r.conn = "Not connected (limit " .. MAX_ROBOTS .. " robots)"
      end
      if r.type == "277" then LoadZones(r) end
    end
    UpdateConnSummary()
    CallVacuums()
  end)
end

-- Vis Nav saved maps and zones
function LoadZones(r)
  Api("GET", "/v1/app/" .. r.serial .. "/persistent-map-metadata", nil, function(ok, code, j)
    if code == 401 then TokenRejected(); return end
    if not ok or type(j) ~= "table" then return end
    r.mapRaw = j
    local best
    for _, m in ipairs(j) do
      if type(m) == "table" and m.id then
        if not best or tostring(m.lastVisited or "") > tostring(best.lastVisited or "") then best = m end
      end
    end
    r.map = nil
    if best then
      local zones = {}
      for _, z in ipairs(best.zones or {}) do
        if z.id then zones[#zones + 1] = { id = tostring(z.id), name = Clean(z.name ~= "" and z.name or ("Zone " .. z.id)), icon = Clean(z.icon or "") } end
      end
      local modes = {}
      for _, zp in ipairs(type(best.zoneProperties) == "table" and best.zoneProperties or {}) do
        local b = type(zp) == "table" and type(zp.zoneBehaviours) == "table" and zp.zoneBehaviours.cleaningStrategy
        if type(b) == "string" then
          for _, zid in ipairs(type(zp.zones) == "table" and zp.zones or {}) do modes[tostring(zid)] = b end
        end
      end
      for _, z in ipairs(zones) do z.mode = modes[z.id] end
      r.map = {
        id = best.id, name = best.name,
        updated = (best.zonesDefinitionLastUpdatedDate ~= nil and best.zonesDefinitionLastUpdatedDate ~= "") and best.zonesDefinitionLastUpdatedDate or nil,
        zones = zones,
      }
      Dbg("Map", best.id, "zones", #zones)
    end
    SendStatus(r)
    LoadDust(r)
    LoadLastCleaned(r)
  end)
end

-- ISO UTC time ("2027-01-01T16:53:25.123Z") to epoch seconds
local function IsoEpoch(t)
  local y, mo, d, h, mi, se = tostring(t or ""):match("^(%d+)-(%d+)-(%d+)T(%d+):(%d+):(%d+)")
  if not y then return nil end
  local utc = os.time({ year = tonumber(y), month = tonumber(mo), day = tonumber(d), hour = tonumber(h), min = tonumber(mi), sec = tonumber(se) })
  local now = os.time()
  return utc + (now - os.time(os.date("!*t", now)))   -- os.time() read the table as local time
end

-- last time each room was cleaned to the end, from the cleaning history (newest first)
function LoadLastCleaned(r)
  if not S.token or r.type ~= "277" then return end
  Api("GET", "/v1/" .. r.serial .. "/clean-maps", nil, function(ok, code, j)
    if code == 401 then TokenRejected(); return end
    if not ok or type(j) ~= "table" then return end
    local last = {}
    for _, c in ipairs(j) do
      if type(c) == "table" and type(c.zoneStatus) == "table" then
        local ended
        for _, e in ipairs(type(c.cleanTimeline) == "table" and c.cleanTimeline or {}) do
          if type(e) == "table" and (e.eventName == "CLEAN_ENDED" or (e.eventName == "RUN_ENDED" and not ended)) then ended = IsoEpoch(e.time) or ended end
        end
        for _, zs in ipairs(c.zoneStatus) do
          if type(zs) == "table" and zs.cleanStatus == "CLEAN_COMPLETE" and zs.zoneId ~= nil and ended then
            local id = tostring(zs.zoneId)
            if not last[id] or ended > last[id] then last[id] = ended end
          end
        end
      end
    end
    r.lastCleaned = last
    SendStatus(r)
  end)
end

-- Dyson's dust prediction per room (recommended cleans): total milligrams per zone id
function LoadDust(r)
  if not S.token or r.type ~= "277" then return end
  r.dustAt = os.time()
  Api("GET", "/v1/app/" .. r.serial .. "/recommended-cleans", nil, function(ok, code, j)
    if code == 401 then TokenRejected(); return end
    if not ok or type(j) ~= "table" then return end
    local dust = {}
    for _, m in ipairs(j) do
      if type(m) == "table" and (not r.map or m.persistentMapId == r.map.id) and type(m.zonePredictions) == "table" then
        for _, zp in ipairs(m.zonePredictions) do
          if type(zp) == "table" and zp.zoneId ~= nil and type(zp.zoneDustMilligrams) == "table" then
            for _, w in ipairs(zp.zoneDustMilligrams) do
              if type(w) == "table" and w.name == "total" and tonumber(w.weight) then dust[tostring(zp.zoneId)] = tonumber(w.weight) end
            end
          end
        end
      end
    end
    r.dust = dust
    SendStatus(r)
  end)
end

---------------------------------------------------------------------------
-- WebSocket + MQTT over the Control4 SSL network connection
---------------------------------------------------------------------------
local function BindingRobot(idBinding)
  for _, r in pairs(S.robots) do
    if r.binding == idBinding then return r end
  end
end

local function SetConn(r, s)
  r.conn = s
  UpdateConnSummary()
  SendStatus(r)
end

function UpdateConnSummary()
  local t = {}
  for _, sn in ipairs(S.order) do
    local r = S.robots[sn]
    if r then t[#t + 1] = r.name .. ": " .. tostring(r.conn) .. (r.connected and (r.online and ", robot online" or ", robot offline") or "") end
  end
  SetProp("Cloud Connections", #t > 0 and table.concat(t, " | ") or "None")
end

local function KillTimers(r)
  for _, k in ipairs({ "pingTimer", "retryTimer", "watchTimer", "pollTimer" }) do
    if r[k] then pcall(function() r[k]:Cancel() end); r[k] = nil end
  end
end

function Disconnect(r, quiet)
  KillTimers(r)
  r.wantConnected = false
  if r.binding and r.netUp then
    if r.ws == "open" then pcall(SendMqtt, r, string.char(0xE0, 0x00)) end
    pcall(C4.NetDisconnect, C4, r.binding, WS_PORT)
  end
  r.netUp, r.ws, r.connected, r.online = false, nil, false, false
  if not quiet then SetConn(r, "Disconnected") else r.conn = "Idle" end
end

function ScheduleRetry(r, why)
  KillTimers(r)
  r.connected, r.ws = false, nil
  if r.binding and r.netUp then pcall(C4.NetDisconnect, C4, r.binding, WS_PORT) end
  r.netUp = false
  if not S.token then return end
  local wait = r.backoff or BACKOFF_MIN
  r.backoff = math.min(wait * 2, BACKOFF_MAX)
  SetConn(r, (why or "Disconnected") .. " - retrying in " .. wait .. "s")
  r.retryTimer = C4:SetTimer(wait * 1000, function() r.retryTimer = nil; Connect(r) end)
end

function Connect(r)
  if not S.token or not r.binding then return end
  KillTimers(r)
  r.wantConnected = true
  SetConn(r, "Requesting cloud credentials")
  Api("POST", "/v2/authorize/iot-credentials", { Serial = r.serial }, function(ok, code, j)
    if code == 401 then TokenRejected(); return end
    if not ok or not j or not j.Endpoint or type(j.IoTCredentials) ~= "table" then
      ScheduleRetry(r, "Credential request failed (HTTP " .. code .. ")")
      return
    end
    r.creds = j
    OpenSocket(r)
  end)
end

function OpenSocket(r)
  local host = r.creds.Endpoint
  r.rx, r.mq, r.ws, r.netUp = "", "", "handshake", false
  SetConn(r, "Connecting to " .. host)
  pcall(C4.NetDisconnect, C4, r.binding, WS_PORT)
  C4:CreateNetworkConnection(r.binding, host, "SSL")
  C4:NetPortOptions(r.binding, WS_PORT, "SSL", {
    AUTO_CONNECT = false, MONITOR_CONNECTION = false, KEEP_CONNECTION = false,
    KEEP_ALIVE = true, DELIMITER = "", SUPPRESS_CONNECTION_EVENTS = true,
  })
  C4:NetConnect(r.binding, WS_PORT)
  -- give up on a stalled connect/handshake
  r.watchTimer = C4:SetTimer(30000, function()
    r.watchTimer = nil
    if not r.connected then ScheduleRetry(r, "Connection timed out") end
  end)
end

function OnConnectionStatusChanged(idBinding, nPort, strStatus)
  local r = BindingRobot(idBinding)
  if not r then return end
  Dbg("Net", idBinding, nPort, strStatus)
  if strStatus == "ONLINE" then
    if r.netUp then return end
    r.netUp = true
    SendHandshake(r)
  else
    local was = r.netUp or r.connected
    r.netUp = false
    if r.wantConnected and was then ScheduleRetry(r, "Connection closed") end
  end
end

function SendHandshake(r)
  local c = r.creds
  local ic = c.IoTCredentials
  r.key = Base64(RandomBytes(16))
  local lines = {
    "GET /mqtt HTTP/1.1",
    "Host: " .. c.Endpoint,
    "Upgrade: websocket",
    "Connection: Upgrade",
    "Sec-WebSocket-Key: " .. r.key,
    "Sec-WebSocket-Version: 13",
    "Sec-WebSocket-Protocol: mqtt",
    tostring(ic.TokenKey or "token") .. ": " .. tostring(ic.TokenValue),
    "X-Amz-CustomAuthorizer-Name: " .. tostring(ic.CustomAuthorizerName),
    "X-Amz-CustomAuthorizer-Signature: " .. tostring(ic.TokenSignature),
    "User-Agent: " .. USER_AGENT,
  }
  C4:SendToNetwork(r.binding, WS_PORT, table.concat(lines, "\r\n") .. "\r\n\r\n")
end

function ReceivedFromNetwork(idBinding, nPort, strData)
  local r = BindingRobot(idBinding)
  if not r then return end
  r.rx = (r.rx or "") .. strData
  if r.ws == "handshake" then
    local e = r.rx:find("\r\n\r\n", 1, true)
    if not e then return end
    local head = r.rx:sub(1, e - 1)
    r.rx = r.rx:sub(e + 4)
    local status = tonumber(head:match("^HTTP/%d%.%d (%d+)"))
    if status ~= 101 then
      Dbg("Handshake rejected:", head)
      ScheduleRetry(r, "Cloud rejected connection (HTTP " .. tostring(status) .. ")")
      return
    end
    r.ws = "open"
    SetConn(r, "Signing in to MQTT")
    SendMqtt(r, MqttConnect(r.creds.IoTCredentials.ClientId))
  end
  if r.ws == "open" then ParseFrames(r) end
end

-- ---- WebSocket framing
function WsFrame(payload, opcode)
  local len = #payload
  local hdr
  if len < 126 then
    hdr = string.char(0x80 + opcode, 0x80 + len)
  elseif len < 65536 then
    hdr = string.char(0x80 + opcode, 0x80 + 126, math.floor(len / 256), len % 256)
  else
    local b = {}
    local n = len
    for i = 8, 1, -1 do b[i] = n % 256; n = math.floor(n / 256) end
    hdr = string.char(0x80 + opcode, 0x80 + 127, unpack(b))
  end
  local mask = RandomBytes(4)
  local m = { mask:byte(1, 4) }
  local out = {}
  for i = 1, len do
    out[i] = string.char(bxor(payload:byte(i), m[(i - 1) % 4 + 1]))
  end
  return hdr .. mask .. table.concat(out)
end

function SendMqtt(r, pkt)
  if not r.binding then return end
  C4:SendToNetwork(r.binding, WS_PORT, WsFrame(pkt, 2))
end

function ParseFrames(r)
  while true do
    local d = r.rx
    if #d < 2 then return end
    local b1, b2 = d:byte(1, 2)
    local opcode = b1 % 16
    local masked = b2 >= 128
    local len = b2 % 128
    local pos = 3
    if len == 126 then
      if #d < 4 then return end
      len = d:byte(3) * 256 + d:byte(4); pos = 5
    elseif len == 127 then
      if #d < 10 then return end
      len = 0
      for i = 3, 10 do len = len * 256 + d:byte(i) end
      pos = 11
    end
    local mask
    if masked then
      if #d < pos + 3 then return end
      mask = { d:byte(pos, pos + 3) }; pos = pos + 4
    end
    if #d < pos + len - 1 then return end
    local payload = d:sub(pos, pos + len - 1)
    r.rx = d:sub(pos + len)
    if mask then
      local t = {}
      for i = 1, #payload do t[i] = string.char(bxor(payload:byte(i), mask[(i - 1) % 4 + 1])) end
      payload = table.concat(t)
    end
    if opcode == 0 or opcode == 1 or opcode == 2 then
      r.mq = (r.mq or "") .. payload
      ParseMqtt(r)
    elseif opcode == 8 then
      ScheduleRetry(r, "Cloud closed connection")
      return
    elseif opcode == 9 then
      C4:SendToNetwork(r.binding, WS_PORT, WsFrame(payload, 10))
    end
  end
end

-- ---- MQTT 3.1.1
local function Str(s) return string.char(math.floor(#s / 256), #s % 256) .. s end
local function RemLen(n)
  local t = {}
  repeat
    local b = n % 128
    n = math.floor(n / 128)
    if n > 0 then b = b + 128 end
    t[#t + 1] = string.char(b)
  until n == 0
  return table.concat(t)
end

function MqttConnect(clientId)
  local vh = Str("MQTT") .. string.char(4, 0x02, math.floor(KEEPALIVE / 256), KEEPALIVE % 256)
  local body = vh .. Str(clientId)
  return string.char(0x10) .. RemLen(#body) .. body
end

local function NextId(r)
  r.pid = ((r.pid or 0) % 65000) + 1
  return r.pid
end

function MqttSubscribe(r, topic)
  local id = NextId(r)
  local body = string.char(math.floor(id / 256), id % 256) .. Str(topic) .. string.char(1)
  return string.char(0x82) .. RemLen(#body) .. body
end

function MqttPublish(r, topic, payload)
  local id = NextId(r)
  local body = Str(topic) .. string.char(math.floor(id / 256), id % 256) .. payload
  return string.char(0x32) .. RemLen(#body) .. body
end

function ParseMqtt(r)
  while true do
    local d = r.mq
    if #d < 2 then return end
    local mult, len, i = 1, 0, 2
    while true do
      if i > #d then return end
      local b = d:byte(i)
      len = len + (b % 128) * mult
      mult = mult * 128
      i = i + 1
      if b < 128 then break end
      if i > 5 then ScheduleRetry(r, "Bad data from cloud"); return end
    end
    if #d < i + len - 1 then return end
    local typ = math.floor(d:byte(1) / 16)
    local flags = d:byte(1) % 16
    local body = d:sub(i, i + len - 1)
    r.mq = d:sub(i + len)
    HandleMqtt(r, typ, flags, body)
  end
end

function HandleMqtt(r, typ, flags, body)
  if typ == 2 then -- CONNACK
    local rc = body:byte(2) or 255
    if rc ~= 0 then
      ScheduleRetry(r, "Cloud refused sign-in (code " .. rc .. ")")
      return
    end
    r.connected = true
    r.backoff = BACKOFF_MIN
    if r.watchTimer then r.watchTimer:Cancel(); r.watchTimer = nil end
    SetConn(r, "Connected")
    SendMqtt(r, MqttSubscribe(r, r.type .. "/" .. r.serial .. "/status"))
    r.lastRx = os.time()
    r.pingTimer = C4:SetTimer(PING_EVERY, function()
      if os.time() - (r.lastRx or 0) > KEEPALIVE * 2 then
        ScheduleRetry(r, "Cloud stopped responding")
        return
      end
      SendMqtt(r, string.char(0xC0, 0x00))
    end, true)
    -- refresh the full state every 10 minutes as a safety net
    r.pollTimer = C4:SetTimer(600000, function()
      RequestState(r)
      if os.time() - (r.dustAt or 0) > 3600 then pcall(LoadDust, r) end   -- dust predictions hourly
    end, true)
  elseif typ == 9 then -- SUBACK
    r.lastRx = os.time()
    RequestState(r)
  elseif typ == 3 then -- PUBLISH
    r.lastRx = os.time()
    local qos = math.floor(flags / 2) % 4
    local tl = body:byte(1) * 256 + body:byte(2)
    local topic = body:sub(3, 2 + tl)
    local p = 3 + tl
    if qos > 0 then
      local hi, lo = body:byte(p, p + 1)
      SendMqtt(r, string.char(0x40, 0x02, hi, lo))
      p = p + 2
    end
    HandleMessage(r, topic, body:sub(p))
  elseif typ == 13 or typ == 4 then -- PINGRESP / PUBACK
    r.lastRx = os.time()
  end
end

function Publish(r, msg, params, rawJson)
  if not r.connected then return false end
  local js = rawJson
  if not js then
    local m = { msg = msg, time = IsoTime() }
    for k, v in pairs(params or {}) do m[k] = v end
    js = JsonEncode(m)
  end
  if not js then return false end
  if msg ~= "REQUEST-CURRENT-STATE" then pcall(HubReporter.Log, "info", "Sent " .. msg .. " to " .. Clean(r.name)) end
  Dbg("Publish", r.serial, js)
  SendMqtt(r, MqttPublish(r, r.type .. "/" .. r.serial .. "/command", js))
  return true
end

function RequestState(r) Publish(r, "REQUEST-CURRENT-STATE", {}) end

---------------------------------------------------------------------------
-- robot status
---------------------------------------------------------------------------
local RESET_KEYS = { "activeFaults", "cleanDuration", "cleanId", "cleaningProgramme", "faults",
  "globalPosition", "persistentMapId", "sessionId", "zoneId", "zonesDefinitionVersion", "zoneStatus" }

function HandleMessage(r, topic, payload)
  local m = JsonDecode(payload)
  if not m then return end
  Dbg("Message", r.serial, payload:sub(1, 400))
  local msg = m.msg
  if msg == "GOODBYE" or msg == "GONE-AWAY" then
    r.online = false
    UpdateConnSummary(); SendStatus(r)
    return
  end
  if msg == "HELLO" then
    r.online = true
    RequestState(r)
    return
  end
  if msg == "STATE-CHANGE" then
    m.state = m.newstate
    m.activeFaults = m.newActiveFaults or m.activeFaults
    m.zoneId = m.newZoneId
    m.newstate, m.oldstate, m.newActiveFaults, m.oldActiveFaults = nil, nil, nil, nil
  elseif msg ~= "CURRENT-STATE" then
    return
  end
  if m.state and m.state ~= r.status.state then
    pcall(HubReporter.Log, "info", Clean(r.name) .. " state " .. tostring(r.status.state) .. " -> " .. tostring(m.state))
    if tostring(m.state):find("^INACTIVE") and not tostring(r.status.state or ""):find("^INACTIVE") then
      C4:SetTimer(60000, function() pcall(LoadDust, r); pcall(LoadLastCleaned, r) end)   -- both change after a clean
    end
  end
  if m.state then
    for _, k in ipairs(RESET_KEYS) do r.status[k] = nil end
    r.online = true
  end
  m.msg, m.time = nil, nil
  for k, v in pairs(m) do r.status[k] = v end
  UpdateConnSummary()
  SendStatus(r)
end

local function FaultText(st)
  local t = {}
  if type(st.activeFaults) == "table" then
    for _, f in ipairs(st.activeFaults) do
      if type(f) == "table" and f.faultCode then t[#t + 1] = tostring(f.faultCode) end
    end
  end
  if type(st.faults) == "table" then
    for k, f in pairs(st.faults) do
      if type(f) == "table" and f.active == true then
        t[#t + 1] = k .. (f.description and (" " .. tostring(f.description)) or "")
      end
    end
  end
  return table.concat(t, ", ")
end

local function PowerOf(r, current)
  local st = r.status
  if r.type == "277" then
    return current and st.currentCleaningStrategy or st.defaultCleaningStrategy
  end
  return current and st.currentVacuumPowerMode or st.defaultVacuumPowerMode
end

function SendStatus(r)
  local p = {
    SERIAL = r.serial, NAME = Clean(r.name), MODEL = r.model or "", TYPE = r.type or "",
    FIRMWARE = tostring(r.firmware or ""),
    CONNECTION = Clean(r.conn), CONNECTED = r.connected and "1" or "0",
    ONLINE = (r.connected and r.online) and "1" or "0",
    STATE = tostring(r.status.state or ""),
    BATTERY = tostring(r.status.batteryChargeLevel or ""),
    POWER = tostring(PowerOf(r, true) or ""),
    DEFAULT_POWER = tostring(PowerOf(r, false) or ""),
    CLEAN_MODE = tostring(r.status.currentCleaningMode or ""),
    FAULTS = Clean(FaultText(r.status)),
    ZONES = "", MAP = "", ZONE_MODES = "", ZONES_ACTIVE = "", CURRENT_ZONE = "",
    CLEAN_DURATION = tostring(r.status.cleanDuration or ""), ESTIMATE = "",
    ZONE_ICONS = "", ZONE_DUST = "", ZONE_CLEAN = "", ZONE_LAST = "",
  }
  if r.map then
    local z, zm, active, byId = {}, {}, {}, {}
    for _, zz in ipairs(r.map.zones) do
      z[#z + 1] = zz.name
      zm[#zm + 1] = zz.name .. "=" .. (zz.mode or "")
      byId[zz.id] = zz.name
    end
    p.ZONES = table.concat(z, "|")
    p.ZONE_MODES = table.concat(zm, "|")
    p.MAP = Clean(r.map.name or "")
    -- rooms queued or being cleaned in the current clean
    local st = r.status
    if type(st.zoneStatus) == "table" then
      for i, zs in ipairs(st.zoneStatus) do
        if type(zs) == "table" and (zs.cleanStatus == "CLEAN_PENDING" or zs.cleanStatus == "CLEAN_IN_PROGRESS") then
          local zid = zs.zoneId ~= nil and tostring(zs.zoneId) or (r.map.zones[i] and r.map.zones[i].id)
          active[#active + 1] = zid and byId[zid] or nil
        end
      end
    elseif type(st.cleaningProgramme) == "table" and type(st.cleaningProgramme.unorderedZones) == "table" then
      for _, zid in ipairs(st.cleaningProgramme.unorderedZones) do active[#active + 1] = byId[tostring(zid)] end
    end
    p.ZONES_ACTIVE = table.concat(active, "|")
    -- room icon type, dust prediction (mg) and this clean's per-room status
    local ic, du, cs, zsById, la = {}, {}, {}, {}, {}
    if type(st.zoneStatus) == "table" then
      for i, zs in ipairs(st.zoneStatus) do
        if type(zs) == "table" and zs.cleanStatus then
          local zid = zs.zoneId ~= nil and tostring(zs.zoneId) or (r.map.zones[i] and r.map.zones[i].id)
          if zid then zsById[zid] = tostring(zs.cleanStatus) end
        end
      end
    end
    for _, zz in ipairs(r.map.zones) do
      if zz.icon and zz.icon ~= "" then ic[#ic + 1] = zz.name .. "=" .. zz.icon end
      local mg = r.dust and r.dust[zz.id]
      if mg then du[#du + 1] = zz.name .. "=" .. string.format("%.1f", mg) end
      if zsById[zz.id] then cs[#cs + 1] = zz.name .. "=" .. zsById[zz.id] end
      if r.lastCleaned and r.lastCleaned[zz.id] then la[#la + 1] = zz.name .. "=" .. r.lastCleaned[zz.id] end
    end
    p.ZONE_ICONS, p.ZONE_DUST, p.ZONE_CLEAN = table.concat(ic, "|"), table.concat(du, "|"), table.concat(cs, "|")
    p.ZONE_LAST = table.concat(la, "|")
    -- room the robot is in now (reported while it moves around the map)
    local here = st.zoneId or st.newZoneId
    if here ~= nil then p.CURRENT_ZONE = byId[tostring(here)] or "" end
  end
  for dev, sn in pairs(S.vacuums) do
    if sn == r.serial then C4:SendToDevice(dev, "DYSON_STATUS", p, true) end
  end
end

---------------------------------------------------------------------------
-- commands from vacuum drivers
---------------------------------------------------------------------------
local POWER_SET = {
  N223 = { Quiet = "halfPower", Max = "fullPower" },
  ["276"] = { Quiet = "1", High = "2", Max = "3" },
  ["277"] = { Auto = "auto", Quick = "quick", Quiet = "quiet", Boost = "boost" },
}

-- set a room's saved cleaning mode in the Dyson cloud (same as the app's room setting)
function SetZoneMode(r, zone, mode, cb)
  Api("PUT", "/v1/app/" .. r.serial .. "/" .. r.map.id .. "/zones/" .. zone.id .. "/zone-behaviours",
    { cleaningStrategy = mode }, function(ok, code)
      if code == 401 then TokenRejected(); return end
      if ok then zone.mode = mode end
      cb(ok, code)
    end)
end

local function JStr(v)
  return '"' .. tostring(v):gsub('[%c"\\]', function(c)
    if c == '"' then return '\\"' elseif c == "\\" then return "\\\\" end
    return string.format("\\u%04x", c:byte())
  end) .. '"'
end

function StartZones(r, ids)
  -- the robot only honours a room clean when the map's zone definition date is included
  local z = {}
  for i, id in ipairs(ids) do z[i] = JStr(id) end
  local prog = '{"persistentMapId":' .. JStr(r.map.id) .. ',"orderedZones":[],"unorderedZones":[' .. table.concat(z, ",") .. "]"
    .. (r.map.updated and (',"zonesDefinitionLastUpdatedDate":' .. JStr(r.map.updated)) or "") .. "}"
  local js = '{"msg":"START","time":' .. JStr(IsoTime()) .. ',"mode-reason":"LAPP","fullCleanType":"immediate","cleaningMode":"zoneConfigured","cleaningProgramme":' .. prog .. "}"
  Dbg("Zone start", js)
  return Publish(r, "START", nil, js)
end

-- a start that the robot ignores gets reported instead of looking like nothing happened
function WatchStart(r, dev)
  local before = tostring(r.status.state or "")
  local token = {}
  r.startWatch = token
  C4:SetTimer(25000, function()
    if r.startWatch ~= token then return end
    r.startWatch = nil
    local now = tostring(r.status.state or "")
    if now == before and not now:find("RUNNING") and not now:find("CLEAN") then
      pcall(HubReporter.Log, "warn", "Robot did not start (state still " .. now .. ")")
      if dev then C4:SendToDevice(dev, "DYSON_ERROR", { MESSAGE = "The robot did not start - check it in the MyDyson app" }, true) end
    end
  end)
end

-- value: room names; mode: "" (keep room settings), a single mode for all rooms,
-- or per-room "Name=mode" pairs separated by "|"
function CleanRooms(r, value, mode, dev)
  if r.type ~= "277" then return "Room cleaning needs a 360 Vis Nav" end
  if not r.map then return "No saved map with rooms" end
  local want, perRoom = {}, {}
  for n in tostring(value or ""):gmatch("[^|,]+") do want[(n:gsub("^%s+", ""):gsub("%s+$", "")):lower()] = true end
  mode = tostring(mode or "")
  local single = nil
  if mode:find("=") then
    for pair in mode:gmatch("[^|]+") do
      local n, m = pair:match("^(.-)=(.*)$")
      if n and m ~= "" then perRoom[n:lower()] = m end
    end
  elseif mode ~= "" then
    single = mode
  end
  local ids, changes = {}, {}
  for _, z in ipairs(r.map.zones) do
    if want[z.name:lower()] then
      ids[#ids + 1] = z.id
      local m = single or perRoom[z.name:lower()]
      local v = m and POWER_SET["277"][m]
      if m and not v then return "Cleaning mode " .. m .. " is not available on the 360 Vis Nav" end
      if v and v ~= z.mode then changes[#changes + 1] = { zone = z, mode = v } end
    end
  end
  if #ids == 0 then return "No matching rooms: " .. tostring(value) end
  if #changes == 0 then
    if not StartZones(r, ids) then return "Robot is not connected to the cloud" end
    WatchStart(r, dev)
    return
  end
  -- update room modes first, then start
  local left, failed = #changes, {}
  for _, c in ipairs(changes) do
    SetZoneMode(r, c.zone, c.mode, function(ok, code)
      if not ok then failed[#failed + 1] = c.zone.name .. " (HTTP " .. tostring(code) .. ")" end
      left = left - 1
      if left == 0 then
        if #failed > 0 and dev then
          C4:SendToDevice(dev, "DYSON_ERROR", { MESSAGE = "Could not set cleaning mode for " .. table.concat(failed, ", ") .. " - cleaning with the app setting" }, true)
        end
        if StartZones(r, ids) then
          WatchStart(r, dev)
          if dev then C4:SendToDevice(dev, "DYSON_ACK", { TEXT = "Sent to the robot" }, true) end
        elseif dev then
          C4:SendToDevice(dev, "DYSON_ERROR", { MESSAGE = "Robot is not connected to the cloud" }, true)
        end
        SendStatus(r)
      end
    end)
  end
  return nil, true   -- started after the room modes are saved
end

function RobotCommand(r, action, value, mode, dev)
  if not r.connected then return "Robot is not connected to the cloud" end
  local st = r.status
  if action == "START" then
    local p = { ["mode-reason"] = "RAPP", fullCleanType = "immediate" }
    if st.defaultCleaningMode ~= nil then p.cleaningMode = "global" end
    if st.defaultCleaningStrategy ~= nil then p.cleaningStrategy = st.defaultCleaningStrategy end
    mode = tostring(mode or "")
    if mode ~= "" then
      local v = (POWER_SET[r.type] or {})[mode]
      if not v then return "Cleaning mode " .. mode .. " is not available on the " .. tostring(r.model) end
      if r.type == "277" then
        p.cleaningMode = "global"
        p.cleaningStrategy = v
      else
        -- older robots have no per-clean setting: change the default, then start
        Publish(r, "STATE-SET", { ["mode-reason"] = "RAPP", data = { defaultVacuumPowerMode = v } })
      end
    end
    if not Publish(r, "START", p) then return "Robot is not connected to the cloud" end
    WatchStart(r, dev)
  elseif action == "PAUSE" or action == "RESUME" or action == "ABORT" then
    if not Publish(r, action, { ["mode-reason"] = "RAPP" }) then return "Robot is not connected to the cloud" end
  elseif action == "ZONES" then
    return CleanRooms(r, value, mode, dev)
  elseif action == "POWER" then
    local map = POWER_SET[r.type] or {}
    local v = map[value]
    if not v then return "Power mode " .. tostring(value) .. " is not supported by " .. tostring(r.model) end
    if r.type == "277" then
      Publish(r, "STATE-SET", { ["mode-reason"] = "RAPP", defaults = { defaultCleaningStrategy = v } })
    else
      Publish(r, "STATE-SET", { ["mode-reason"] = "RAPP", data = { defaultVacuumPowerMode = v } })
    end
  elseif action == "REFRESH" then
    RequestState(r)
    if r.type == "277" then LoadZones(r) end
  else
    return "Unknown action " .. tostring(action)
  end
end

---------------------------------------------------------------------------
-- vacuum driver discovery
---------------------------------------------------------------------------
function VacuumIds()
  local ids = {}
  local ok, devs = pcall(C4.GetDevicesByC4iName, C4, VACUUM_C4Z)
  if ok and type(devs) == "table" then
    for k in pairs(devs) do
      local id = tonumber(k)
      if id then ids[#ids + 1] = id end
    end
  end
  return ids
end

function RobotListText()
  local items = {}
  for _, sn in ipairs(S.order) do
    local r = S.robots[sn]
    if r then items[#items + 1] = Clean(r.name) .. " - " .. r.model .. " [" .. sn .. "]" end
  end
  return table.concat(items, "|")
end

function SendList(dev)
  C4:SendToDevice(dev, "DYSON_ROBOT_LIST", {
    ITEMS = RobotListText(), SIGNED_IN = S.token and "1" or "0",
    BRIDGE = tostring(C4:GetDeviceID()),
  }, true)
end

function CallVacuums()
  for _, dev in ipairs(VacuumIds()) do
    SendList(dev)
    local sn = S.vacuums[dev]
    if sn and S.robots[sn] then SendStatus(S.robots[sn]) end
  end
  UpdateLinked()
end

function UpdateLinked()
  local t = {}
  for dev, sn in pairs(S.vacuums) do
    local r = S.robots[sn]
    t[#t + 1] = (r and r.name or (sn ~= "" and sn or "none")) .. " (device " .. dev .. ")"
  end
  table.sort(t)
  SetProp("Linked Vacuums", #t > 0 and table.concat(t, ", ") or "None")
end

---------------------------------------------------------------------------
-- Control4 entry points
---------------------------------------------------------------------------
function ExecuteCommand(strCommand, tParams)
  tParams = tParams or {}
  if strCommand == "LUA_ACTION" then
    local a = tParams.ACTION
    if a == "SendCode" then StartSignIn()
    elseif a == "Refresh" then LoadDevices()
    elseif a == "Reconnect" then
      for _, r in pairs(S.robots) do Disconnect(r, true); r.backoff = BACKOFF_MIN end
      LoadDevices()
    elseif a == "SignOut" then SignOut()
    end
    return
  end
  if strCommand == "DYSON_HELLO" then
    local dev = tonumber(tParams.DEVICE)
    if dev then
      S.vacuums[dev] = tParams.SERIAL or ""
      SendList(dev)
      local r = S.robots[tParams.SERIAL or ""]
      if r then SendStatus(r) end
      UpdateLinked()
    end
    return
  end
  if strCommand == "DYSON_LIST_VACUUMS" then
    -- for the Dyson Vacuum Panel: every vacuum driver that has registered here
    local dev = tonumber(tParams.DEVICE)
    if dev then
      local seen, items = {}, {}
      local function add(id, sn)
        if seen[id] then return end
        seen[id] = true
        local r = S.robots[sn or ""]
        local label = r and r.name or "Dyson Robot Vacuum"
        items[#items + 1] = id .. "~" .. Clean(label)
      end
      for id, sn in pairs(S.vacuums) do add(id, sn) end
      for _, id in ipairs(VacuumIds()) do add(id, S.vacuums[id]) end
      C4:SendToDevice(dev, "DYSON_VACUUMS", { ITEMS = table.concat(items, "|") }, true)
    end
    return
  end
  if strCommand == "DYSON_BYE" then
    local dev = tonumber(tParams.DEVICE)
    if dev then S.vacuums[dev] = nil; UpdateLinked() end
    return
  end
  if strCommand == "DYSON_COMMAND" then
    local dev = tonumber(tParams.DEVICE)
    local r = S.robots[tParams.SERIAL or ""]
    local err, pending
    if not r then err = "Robot not found on the MyDyson account"
    else err, pending = RobotCommand(r, tParams.ACTION, tParams.VALUE, tParams.MODE, dev) end
    if err and dev then C4:SendToDevice(dev, "DYSON_ERROR", { MESSAGE = err }, true) end
    if err then Dbg("Command failed:", err); pcall(HubReporter.Log, "warn", "Command " .. tostring(tParams.ACTION) .. " failed: " .. err) end
    if not err and dev and tParams.ACTION ~= "REFRESH" then
      C4:SendToDevice(dev, "DYSON_ACK", { TEXT = pending and "Saving room modes, then starting" or "Sent to the robot" }, true)
    end
    return
  end
end

function OnPropertyChanged(strProperty)
  local v = Prop(strProperty)
  if strProperty == "Verification Code" then
    if v ~= "" then VerifyCode(v) end
  elseif strProperty == "Email" then
    if S.token and C4:PersistGetValue("TokenEmail") ~= v then
      SignOut()
      SetStatus("Email changed - run Send Verification Code")
    end
  elseif strProperty == "Cloud Region" then
    if S.token then SignOut(); SetStatus("Region changed - run Send Verification Code") end
  elseif strProperty == "Debug Mode" then
    SetDebug(v == "On")
  end
end

function OnDriverInit()
  math.randomseed(os.time() + (C4:GetDeviceID() or 0))
  C4:AddVariable("SIGNED_IN", "0", "BOOL", true, false)
end

function OnDriverLateInit()
  SetDebug(Prop("Debug Mode") == "On")
  HubSetup()
  lastProps["Debug Mode"] = nil
  local tok = C4:PersistGetValue("Token")
  if type(tok) == "string" and tok ~= "" then S.token = tok end
  local ch = C4:PersistGetValue("Challenge")
  if type(ch) == "string" and ch ~= "" then S.challengeId = ch end
  SetProp("Robots Found", "None")
  SetProp("Linked Vacuums", "None")
  SetProp("Cloud Connections", "None")
  if S.token then
    SetStatus("Signed in")
    C4:SetTimer(2000, function() LoadDevices() end)
  else
    SetStatus("Not signed in - enter email and password, then run Send Verification Code")
  end
  C4:SetTimer(3000, function() CallVacuums() end)
  -- pick up newly added vacuum drivers and refresh maps/devices
  C4:SetTimer(300000, function() CallVacuums() end, true)
  C4:SetTimer(6 * 3600000, function() LoadDevices() end, true)
  C4:SetTimer(1000, function() C4:SetVariable("SIGNED_IN", S.token and "1" or "0") end)
end

---------------------------------------------------------------------------
-- Driver Hub reporting and GitHub updates
---------------------------------------------------------------------------
local function Mask(sn) sn = tostring(sn or ""); return #sn > 4 and ("..." .. sn:sub(-4)) or sn end

function StatusReport()
  local t = {
    "My Dyson Agent " .. DRIVER_VERSION,
    "Account: " .. Prop("Account Status") .. (S.token and " (token held)" or " (no token)"),
    "Region: " .. Prop("Cloud Region"),
    "Robots: " .. #S.order,
  }
  for _, sn in ipairs(S.order) do
    local r = S.robots[sn]
    if r then
      t[#t + 1] = string.format("- %s | %s (type %s) | serial %s | firmware %s | link %s | robot %s | binding %s",
        Clean(r.name), r.model or "?", r.type or "?", Mask(sn), r.firmware ~= "" and r.firmware or "?",
        tostring(r.conn), r.online and "online" or "offline", tostring(r.binding or "-"))
      if r.map then t[#t + 1] = "  saved map: " .. #(r.map.zones or {}) .. " rooms" end
    end
  end
  t[#t + 1] = "Linked vacuums: " .. Prop("Linked Vacuums")
  t[#t + 1] = "Last error: " .. (Prop("Last Error") ~= "" and Prop("Last Error") or "none")
  return table.concat(t, "\n")
end

local function Hide(text, sn)
  local i, j = text:find(sn, 1, true)
  while i do
    text = text:sub(1, i - 1) .. Mask(sn) .. text:sub(j + 1)
    i, j = text:find(sn, i + 1, true)
  end
  return text
end

function RobotStateReport()
  local t = {}
  for _, sn in ipairs(S.order) do
    local r = S.robots[sn]
    if r then
      t[#t + 1] = "[" .. Clean(r.name) .. " " .. Mask(sn) .. "]"
      local keys = {}
      for k in pairs(r.status or {}) do keys[#keys + 1] = tostring(k) end
      table.sort(keys)
      for _, k in ipairs(keys) do
        local v = r.status[k]
        if type(v) == "table" then v = JsonEncode(v) end
        t[#t + 1] = "  " .. k .. " = " .. Hide(tostring(v), sn)
      end
    end
  end
  return #t > 0 and table.concat(t, "\n") or "No robots loaded"
end

-- raw saved-map data from the cloud, for finding fields the driver doesn't use yet
function MapReport()
  local t = {}
  for _, sn in ipairs(S.order) do
    local r = S.robots[sn]
    if r then
      t[#t + 1] = "[" .. Clean(r.name) .. " " .. Mask(sn) .. "]"
      if r.mapRaw == nil then t[#t + 1] = "  no map data loaded"
      else
        local okj, js = pcall(JsonEncode, r.mapRaw)
        t[#t + 1] = Hide(okj and tostring(js) or "unreadable", sn)
      end
    end
  end
  return #t > 0 and table.concat(t, "\n") or "No robots loaded"
end

-- read-only cloud lookups for the Driver Hub (GET only, first Vis Nav robot)
local CLOUD_PATHS = {
  ["recommended-cleans"] = "/v1/app/{serial}/recommended-cleans",
  ["clean-maps"] = "/v1/{serial}/clean-maps",
  ["persistent-map"] = "/v1/app/{serial}/persistent-maps/{map}",
}
function CloudGet(args, ctx)
  local r
  for _, sn in ipairs(S.order) do local x = S.robots[sn]; if x and x.type == "277" and not r then r = x end end
  if not r then return "No Vis Nav robot loaded", false end
  if not S.token then return "Not signed in", false end
  local name = tostring(type(args) == "table" and args.path or "recommended-cleans")
  local path = CLOUD_PATHS[name] or name
  if path:sub(1, 4) ~= "/v1/" or path:find("%.%.") or path:find("[%s?#]") then
    return "Path must be one of " .. "recommended-cleans, clean-maps, persistent-map, or a /v1/ path with {serial} and {map}", false
  end
  path = path:gsub("{serial}", r.serial):gsub("{map}", (r.map and r.map.id) or "")
  Api("GET", path, nil, function(ok, code, j, body)
    local b = tostring(body or ""):gsub('"data":"([A-Za-z0-9+/=]+)"', function(d)
      return #d > 200 and ('"data":"(' .. #d .. ' characters of base64)"') or nil
    end)
    local text = "GET " .. Hide(path, r.serial) .. " -> HTTP " .. tostring(code) .. "\n" .. Hide(b, r.serial)
    if #text > 20000 then text = text:sub(1, 20000) .. "\n... (cut at 20000 characters)" end
    HubReporter.ActionResult(ctx, text, ok)
  end)
  return nil
end

function HubSetup()
  HubReporter.Setup({
    name = "My Dyson Agent",
    version = DRIVER_VERSION,
    actions = {
      { id = "status_report", label = "Status Report", readonly = true,
        description = "Sign-in state, robots, cloud connections and last error (serials shortened, no tokens)",
        run = function() return StatusReport() end },
      { id = "robot_state", label = "Robot State", readonly = true,
        description = "Latest raw status fields each robot sent over MQTT (serials shortened)",
        run = function() return RobotStateReport() end },
      { id = "cloud_get", label = "Cloud Lookup", readonly = true,
        description = "Read-only GET from the Dyson cloud for the Vis Nav: args {path = recommended-cleans | clean-maps | persistent-map | /v1/... with {serial} and {map}}. Serials hidden.",
        run = function(args, ctx) return CloudGet(args, ctx) end },
      { id = "map_report", label = "Map Report", readonly = true,
        description = "Raw saved-map and room data from the Dyson cloud (serials hidden), also reloads it",
        run = function()
          for _, r in pairs(S.robots) do if r.type == "277" then pcall(LoadZones, r) end end
          return MapReport()
        end },
    },
    state = function()
      local online = 0
      for _, r in pairs(S.robots) do if r.online then online = online + 1 end end
      return { signed_in = S.token ~= nil, robots = #S.order, robots_online = online,
        account_status = Prop("Account Status"), connections = Prop("Cloud Connections") }
    end,
  })
  TheoryUpdater.Setup({ repo = UPDATE_REPO, version = DRIVER_VERSION, log = function(m) Dbg("Updater:", m) end })
end

function OnDriverDestroyed()
  for _, r in pairs(S.robots) do Disconnect(r, true) end
end

-- keep SIGNED_IN in step with the token
local _SaveToken = SaveToken
SaveToken = function(tok)
  _SaveToken(tok)
  pcall(C4.SetVariable, C4, "SIGNED_IN", tok and "1" or "0")
end
