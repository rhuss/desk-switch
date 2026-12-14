-- desk-switch: one-key switching between two Macs that share a Lenovo
-- ThinkVision P40w-20 (built-in KVM), plus Spotify playback that follows a
-- full-screen switch. Pure decision functions first; side effects (DDC via
-- betterdisplaycli, Spotify Web API) run through small adapters.
local desk = {}

-- Spotify handoff decision.
-- player: decoded GET /v1/me/player, or nil (HTTP 204: no active device)
-- manual: true for the hotkey, false for the automatic USB trigger
-- pbpOn: false (full screen), true (PBP), nil (unknown); only the automatic path cares
function desk.decideHandoff(player, cfg, manual, pbpOn)
  if not player or not player.is_playing or not player.device then return "none" end
  local active = player.device.name
  if active == cfg.spotify.myDevice then return "none" end
  if manual then return "transfer" end
  if pbpOn ~= false then return "none" end
  if active == cfg.spotify.otherDevice then return "transfer" end
  return "none"
end

-- devices: decoded GET /v1/me/player/devices
function desk.findDeviceId(devices, name)
  if not devices or not devices.devices then return nil end
  for _, d in ipairs(devices.devices) do
    if d.name == name then return d.id end
  end
  return nil
end

-- dev: hs.usb.watcher event table (vendorID, productID); entries without
-- `product` match any product of that vendor
function desk.matchesKvm(dev, kvmDevices)
  for _, k in ipairs(kvmDevices or {}) do
    if dev.vendorID == k.vendor and (k.product == nil or dev.productID == k.product) then
      return true
    end
  end
  return false
end

-- Monitor plans: lists of { vcp, value, waitAfterSeconds }
local VCP_INPUT, VCP_PXP = 0x60, 0xA5
local PBP_ON, PXP_OFF = 512, 0

-- In PBP, VCP 0x60 holds both inputs: the right half in the high byte, the
-- left half in the low byte (0x1131 = Thunderbolt left, HDMI right).
-- Defaults keep the original Thunderbolt-left, HDMI-right layout.
function desk.pbpInputs(cfg)
  return ((cfg.pbpRight or 0x11) << 8) | (cfg.pbpLeft or 0x31)
end

function desk.pbpPlan(a5, cfg)
  if a5 == 0 then
    local inputs = desk.pbpInputs(cfg)
    if cfg.pbpStartFrom then
      -- Starting PBP while the HDMI input is shown makes the P40w-20 report a
      -- "PBP error" and show HDMI on both halves; starting from the
      -- Thunderbolt input works. So switch there first (the KVM follows).
      return { { VCP_INPUT, cfg.pbpStartFrom, 4 }, { VCP_PXP, PBP_ON, 3 }, { VCP_INPUT, inputs, 0 } }
    end
    return { { VCP_PXP, PBP_ON, 2 }, { VCP_INPUT, inputs, 0 } }
  end
  -- Input first, then PBP off: otherwise the monitor falls back to HDMI.
  return { { VCP_INPUT, cfg.myInput, 2 }, { VCP_PXP, PXP_OFF, 0 } }
end

function desk.switchPlan(pbpOn, cfg)
  if pbpOn == nil then return "unknown" end
  if pbpOn then return "alert" end
  return { { VCP_INPUT, cfg.otherInput, 0 } }
end

-- Exchanges the left and right halves while PBP is on (the monitor menu's
-- swap): writes VCP 0x60 back with its two bytes exchanged.
function desk.swapPlan(a5, inputs)
  if a5 == nil or inputs == nil then return "unknown" end
  if a5 == 0 then return "off" end
  return { { VCP_INPUT, ((inputs & 0xFF) << 8) | (inputs >> 8), 0 } }
end

-- Runs a plan through a ddc adapter {set(vcp, value, cb), get(vcp, cb), after(sec, fn)}.
-- DDC write results are unreliable (betterdisplaycli prints "Failed." on writes
-- that took effect), so success is judged only by reading back each written
-- vcp; a mismatch gets one rewrite. done(ok, details) is called once.
function desk.runPlan(plan, ddc, done)
  local i = 0
  -- verify only the last value written to each vcp (in order of first write)
  local final, order = {}, {}
  for _, s in ipairs(plan) do
    if final[s[1]] == nil then order[#order + 1] = s[1] end
    final[s[1]] = s[2]
  end
  local function verify(k)
    if k > #order then return done(true, "verified") end
    local vcp, value = order[k], final[order[k]]
    ddc.get(vcp, function(got)
      if got == value then return verify(k + 1) end
      ddc.set(vcp, value, function()
        ddc.after(1, function()
          ddc.get(vcp, function(again)
            if again == value then return verify(k + 1) end
            done(false, string.format("0x%02X is %s, wanted %d", vcp, tostring(again), value))
          end)
        end)
      end)
    end)
  end
  local function step()
    i = i + 1
    if i > #plan then return verify(1) end
    local vcp, value, wait = plan[i][1], plan[i][2], plan[i][3]
    ddc.set(vcp, value, function() ddc.after(wait, step) end)
  end
  step()
end

-- betterdisplaycli adapter, asynchronous through hs.task
function desk.ddcAdapter(display)
  local cli = "/opt/homebrew/bin/betterdisplaycli"
  local function vcpArg(vcp) return string.format("-vcp=0x%02X", vcp) end
  return {
    set = function(vcp, value, cb)
      hs.task.new(cli, function(code) cb(code == 0) end,
        { "set", "-nameLike=" .. display, "-ddc", vcpArg(vcp), "-value=" .. value }):start()
    end,
    get = function(vcp, cb)
      hs.task.new(cli, function(_, out) cb(tonumber((out or ""):match("^%s*(%d+)"))) end,
        { "get", "-nameLike=" .. display, "-ddc", vcpArg(vcp) }):start()
    end,
    after = function(sec, fn)
      if sec and sec > 0 then desk.later(sec, fn) else fn() end
    end,
  }
end

-- ---------------------------------------------------------------- Spotify

local B64 = "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-_"

-- base64url without padding (RFC 4648 section 5)
function desk.base64url(bytes)
  local out = {}
  for i = 1, #bytes, 3 do
    local a, b, c = bytes:byte(i, i + 2)
    local n = (a << 16) | ((b or 0) << 8) | (c or 0)
    local chars = 2 + (b and 1 or 0) + (c and 1 or 0)
    for k = 1, chars do
      local idx = (n >> (18 - 6 * (k - 1))) & 63
      out[#out + 1] = B64:sub(idx + 1, idx + 1)
    end
  end
  return table.concat(out)
end

-- PKCE S256 challenge; sha256 returns raw digest bytes (default hs.hash.bSHA256)
function desk.pkceChallenge(verifier, sha256)
  sha256 = sha256 or hs.hash.bSHA256
  return desk.base64url(sha256(verifier))
end

local API = "https://api.spotify.com"
local ACCOUNTS = "https://accounts.spotify.com"

-- Calls the Web API with the current access token; on 401 refreshes once and
-- retries once. cb(status, decoded) where decoded is nil for empty bodies.
function desk.spotifyCall(method, path, body, http, tokens, cb)
  local function send(token, after)
    http.request(method, API .. path,
      { Authorization = "Bearer " .. token, ["Content-Type"] = "application/json" }, body, after)
  end
  tokens.get(function(token)
    if not token then return cb(nil, nil) end
    send(token, function(status, decoded)
      if status ~= 401 then return cb(status, decoded) end
      tokens.refresh(function(fresh)
        if not fresh then return cb(401, nil) end
        send(fresh, cb)
      end)
    end)
  end)
end

-- hs.http adapter: request(method, url, headers, body, cb(status, decoded))
function desk.httpAdapter()
  return {
    request = function(method, url, headers, body, cb)
      if type(body) == "table" then body = hs.json.encode(body) end
      hs.http.doAsyncRequest(url, method, body, headers, function(status, text)
        local decoded = (text and #text > 0) and hs.json.decode(text) or nil
        cb(status, decoded)
      end)
    end,
  }
end

local function urlencode(s)
  return (tostring(s):gsub("[^%w%-%._~]", function(ch) return string.format("%%%02X", ch:byte()) end))
end

local function form(t)
  local parts = {}
  for k, v in pairs(t) do parts[#parts + 1] = urlencode(k) .. "=" .. urlencode(v) end
  return table.concat(parts, "&")
end

local function randomToken(bytes)
  local f = assert(io.open("/dev/urandom", "rb"))
  local raw = f:read(bytes); f:close()
  return desk.base64url(raw)
end

-- Token store: access token in memory, refresh token in the login keychain
-- (service "desk-spotify", account cfg.me). get/refresh call cb(token|nil).
function desk.tokenStore(cfg)
  local store = { access = nil, expires = 0 }
  local sp = cfg.spotify
  local security = "/usr/bin/security"

  local function readRefresh(cb)
    hs.task.new(security, function(code, out)
      cb(code == 0 and out:gsub("%s+$", "") or nil)
    end, { "find-generic-password", "-s", "desk-spotify", "-a", cfg.me, "-w" }):start()
  end

  local function writeRefresh(token, cb)
    hs.task.new(security, function() if cb then cb() end end,
      { "add-generic-password", "-U", "-s", "desk-spotify", "-a", cfg.me, "-w", token }):start()
  end

  local function tokenRequest(params, cb)
    hs.http.doAsyncRequest(ACCOUNTS .. "/api/token", "POST", form(params),
      { ["Content-Type"] = "application/x-www-form-urlencoded" },
      function(status, text)
        local t = (status == 200 and text) and hs.json.decode(text) or nil
        if not t or not t.access_token then return cb(nil) end
        store.access = t.access_token
        store.expires = os.time() + (t.expires_in or 3600) - 60
        if t.refresh_token then writeRefresh(t.refresh_token) end
        cb(store.access)
      end)
  end

  function store.refresh(cb)
    readRefresh(function(rt)
      if not rt or rt == "" then return cb(nil) end
      tokenRequest({ grant_type = "refresh_token", refresh_token = rt, client_id = sp.clientId }, cb)
    end)
  end

  function store.get(cb)
    if store.access and os.time() < store.expires then return cb(store.access) end
    store.refresh(cb)
  end

  -- Interactive PKCE login: local callback server plus the browser.
  function store.login(done)
    local verifier, stateParam = randomToken(32), randomToken(16)
    local redirect = "http://127.0.0.1:" .. sp.redirectPort .. "/callback"
    if store.server then store.server:stop() end
    local server = hs.httpserver.new(false, false)
    store.server = server  -- keep a reference for the whole login, or it gets collected
    server:setInterface("127.0.0.1")
    server:setPort(sp.redirectPort)
    server:setCallback(function(_, path)
      local code = path:match("[?&]code=([^&]+)")
      local st = path:match("[?&]state=([^&]+)")
      if not code or st ~= stateParam then
        return "Login failed or was cancelled. You can close this tab.", 400, {}
      end
      tokenRequest({ grant_type = "authorization_code", code = code, redirect_uri = redirect,
        client_id = sp.clientId, code_verifier = verifier }, function(token)
        desk.later(1, function() server:stop(); store.server = nil end)
        if done then done(token ~= nil) end
      end)
      return "Spotify is connected to desk-switch. You can close this tab.", 200, {}
    end)
    server:start()
    -- hs.httpserver does not report a failed bind; check that the port is ours.
    -- (Corgi, for example, binds loopback ports it sees in terminal output.)
    hs.timer.usleep(300000)
    local pids = hs.execute("/usr/sbin/lsof -nP -iTCP:" .. sp.redirectPort .. " -sTCP:LISTEN -Fp")
    if not pids:match("p" .. hs.processInfo.processID .. "\n") then
      server:stop(); store.server = nil
      if done then done(false) end
      return hs.alert.show("Spotify login: port " .. sp.redirectPort .. " is in use by another app; change spotify.redirectPort", 4)
    end
    hs.urlevent.openURL(ACCOUNTS .. "/authorize?" .. form({
      client_id = sp.clientId, response_type = "code", redirect_uri = redirect,
      code_challenge_method = "S256", code_challenge = desk.pkceChallenge(verifier),
      scope = "user-read-playback-state user-modify-playback-state", state = stateParam,
    }))
  end

  return store
end

-- ------------------------------------------------------- handoff trigger

local START_GRACE, DELAY, QUIET = 10, 3, 10

-- Debounce state for USB "added" events; now = seconds (any monotonic clock)
function desk.triggerState(now)
  return { startedAt = now, quietUntil = 0 }
end

-- Returns "schedule" for the first matching device of a KVM switch, else "ignore".
function desk.onUsbAdded(st, now, isMatch)
  if not isMatch then return "ignore" end
  if now < st.startedAt + START_GRACE then return "ignore" end
  if now < st.quietUntil then return "ignore" end
  st.quietUntil = now + DELAY + QUIET
  return "schedule"
end

-- Per USB event: wake = wake this Mac's display (every KVM arrival, so the
-- monitor finds a picture before it falls back to the other input);
-- schedule = run the debounced Spotify handoff.
function desk.usbActions(st, ev, now, kvmDevices)
  if ev.eventType ~= "added" or not desk.matchesKvm(ev, kvmDevices) then
    return { wake = false, schedule = false }
  end
  return { wake = true, schedule = desk.onUsbAdded(st, now, true) == "schedule" }
end

local state = { cfg = nil, ddc = nil, hotkeys = {}, timers = {} }
desk._state = state  -- exposed for tests

-- Alerts go through desk._alert so tests can capture them.
function desk._alert(msg) if hs and hs.alert then hs.alert.show(msg, 2) end end
local function alert(msg) desk._alert(msg) end

-- hs.timer.doAfter, but the timer is kept referenced until it fires, so the
-- garbage collector cannot stop a pending timer. impl defaults to hs.timer.
function desk.later(sec, fn, impl)
  impl = impl or hs.timer
  local t
  t = impl.doAfter(sec, function()
    state.timers[t] = nil
    fn()
  end)
  state.timers[t] = true
  return t
end

-- Hotkey: switch to the other Mac (full screen only)
function desk.switch()
  local cfg, ddc = state.cfg, state.ddc
  local function go(a5)
    local pbpOn = nil
    if a5 ~= nil then pbpOn = (a5 ~= 0) end
    local plan = desk.switchPlan(pbpOn, cfg)
    if plan == "unknown" then return alert("Could not read the monitor state") end
    if plan == "alert" then return alert("PBP: move the keyboard with double Shift") end
    desk.runPlan(plan, ddc, function(ok, details)
      if not ok then alert("Switch failed: " .. details) end
    end)
  end
  -- one retry: DDC reads fail transiently
  ddc.get(VCP_PXP, function(a5)
    if a5 ~= nil then return go(a5) end
    ddc.get(VCP_PXP, go)
  end)
end

-- Hotkey: PBP on, or off landing on this Mac
function desk.pbpToggle()
  local cfg, ddc = state.cfg, state.ddc
  ddc.get(VCP_PXP, function(a5)
    if a5 == nil then return alert("Could not read the monitor state") end
    desk.runPlan(desk.pbpPlan(a5, cfg), ddc, function(ok, details)
      if not ok then return alert("PBP failed: " .. details) end
      if a5 ~= 0 then return alert("PBP off") end
      alert(cfg.pbpStartFrom and "PBP on (keyboard is on the other Mac: double Shift)" or "PBP on")
    end)
  end)
end

-- Hotkey: exchange the left and right halves while PBP is on.
function desk.pbpSwap()
  local ddc = state.ddc
  ddc.get(VCP_PXP, function(a5)
    ddc.get(VCP_INPUT, function(inputs)
      local plan = desk.swapPlan(a5, inputs)
      if plan == "off" then return alert("PBP is off") end
      if plan == "unknown" then return alert("Could not read the monitor state") end
      desk.runPlan(plan, ddc, function(ok, details)
        if not ok then return alert("Swap failed: " .. details) end
        alert("PBP swapped")
      end)
    end)
  end)
end

-- Moves Spotify playback to this Mac.
-- manual = true (hotkey): from any other device, alerts on every outcome.
-- manual = false (KVM switch): only from the other Mac, only full screen, quiet.
function desk.musicHere(manual)
  local cfg, http, tokens = state.cfg, state.http, state.tokens
  local function say(msg) if manual then alert(msg) end end
  local function proceed(pbpOn)
    desk.spotifyCall("GET", "/v1/me/player", nil, http, tokens, function(status, player)
      if status == nil then
        if manual then
          alert("Connecting Spotify…")
          return tokens.login(function(ok) alert(ok and "Spotify connected, press ⌃⌥⌘S again" or "Spotify login failed") end)
        end
        return alert("Spotify not connected, press ⌃⌥⌘S")
      end
      if status ~= 200 and status ~= 204 then return alert("Spotify error " .. tostring(status)) end
      if desk.decideHandoff(status == 200 and player or nil, cfg, manual, pbpOn) == "none" then
        if not player or not player.is_playing then return say("Nothing is playing") end
        return say("Music is already here")
      end
      desk.spotifyCall("GET", "/v1/me/player/devices", nil, http, tokens, function(_, devices)
        local id = desk.findDeviceId(devices, cfg.spotify.myDevice)
        if not id then return say("Spotify is not running here") end
        desk.spotifyCall("PUT", "/v1/me/player", { device_ids = { id }, play = true }, http, tokens,
          function(s)
            if s == 200 or s == 202 or s == 204 then alert("Music moved to " .. cfg.me)
            else alert("Spotify transfer failed (" .. tostring(s) .. ")") end
          end)
      end)
    end)
  end
  if manual then return proceed(nil) end
  -- Automatic path: act only on a real full-screen switch to this Mac. Check
  -- PBP twice (a PBP start via pbpStartFrom passes through full screen for a
  -- few seconds) and check that this Mac's input is on screen.
  local ddc = state.ddc
  ddc.get(VCP_PXP, function(a5)
    if a5 ~= 0 then return end
    ddc.after(5, function()
      ddc.get(VCP_PXP, function(again)
        if again ~= 0 then return end
        ddc.get(VCP_INPUT, function(input)
          if input ~= cfg.myInput then return end
          proceed(false)
        end)
      end)
    end)
  end)
end

function desk.start(cfg)
  state.cfg = cfg
  state.ddc = desk.ddcAdapter(cfg.display)
  state.http = desk.httpAdapter()
  state.tokens = desk.tokenStore(cfg)
  for _, hk in ipairs(state.hotkeys) do hk:delete() end
  local mods = { "ctrl", "alt", "cmd" }
  state.hotkeys = {
    hs.hotkey.bind(mods, "M", desk.switch),
    hs.hotkey.bind(mods, "P", desk.pbpToggle),
    hs.hotkey.bind(mods, "T", desk.pbpSwap),
    hs.hotkey.bind(mods, "S", function() desk.musicHere(true) end),
  }
  if state.usb then state.usb:stop() end
  state.trigger = desk.triggerState(hs.timer.secondsSinceEpoch())
  state.usb = hs.usb.watcher.new(function(ev)
    local act = desk.usbActions(state.trigger, ev, hs.timer.secondsSinceEpoch(), cfg.kvmDevices)
    if act.wake then hs.caffeinate.declareUserActivity() end
    if act.schedule then desk.later(DELAY, function() desk.musicHere(false) end) end
  end):start()
  return desk
end

return desk
