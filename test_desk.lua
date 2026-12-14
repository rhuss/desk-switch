-- Tests for desk.lua. Run with a standalone Lua from the repo:
--   lua test_desk.lua
-- or inside Hammerspoon:
--   hs -c 'return dofile(os.getenv("HOME").."/.hammerspoon/desk-switch/test_desk.lua")'
local here = (arg and arg[0] and arg[0]:match("^(.*)/")) or "."
if not (arg and arg[0]) then here = os.getenv("HOME") .. "/.hammerspoon/desk-switch" end
package.path = here .. "/?.lua;" .. package.path
package.loaded.desk = nil
local desk = require("desk")

local n = 0
local function eq(got, want, what)
  if got ~= want then
    error(string.format("FAIL %s: got %s, want %s", what, tostring(got), tostring(want)), 2)
  end
  n = n + 1
end
local function stepEq(step, vcp, value, wait, what)
  eq(step and step[1], vcp, what .. " vcp")
  eq(step and step[2], value, what .. " value")
  eq(step and step[3], wait, what .. " wait")
end

local cfg = {
  me = "pirx", myInput = 0x31, otherInput = 0x11, display = "P40w",
  spotify = { myDevice = "pirx", otherDevice = "trurl" },
  kvmDevices = { { vendor = 14248, product = 1 }, { vendor = 1133 } },
}
local function player(name, playing) return { is_playing = playing, device = { name = name } } end

-- decideHandoff: automatic path
eq(desk.decideHandoff(nil, cfg, false, false), "none", "204 / no active device")
eq(desk.decideHandoff(player("trurl", true), cfg, false, false), "transfer", "other Mac playing, full screen")
eq(desk.decideHandoff(player("trurl", true), cfg, false, true), "none", "other Mac playing, PBP on")
eq(desk.decideHandoff(player("trurl", true), cfg, false, nil), "none", "other Mac playing, PBP unknown")
eq(desk.decideHandoff(player("trurl", false), cfg, false, false), "none", "other Mac paused")
eq(desk.decideHandoff(player("Phone", true), cfg, false, false), "none", "phone playing, automatic")
eq(desk.decideHandoff(player("pirx", true), cfg, false, false), "none", "already playing here")
-- decideHandoff: manual path
eq(desk.decideHandoff(player("Phone", true), cfg, true, nil), "transfer", "manual from phone")
eq(desk.decideHandoff(player("Phone", false), cfg, true, nil), "none", "manual, phone paused")
eq(desk.decideHandoff(player("pirx", true), cfg, true, nil), "none", "manual, already here")
eq(desk.decideHandoff(nil, cfg, true, nil), "none", "manual, nothing active")

-- findDeviceId
local devices = { devices = { { id = "a", name = "trurl" }, { id = "b", name = "pirx" } } }
eq(desk.findDeviceId(devices, "pirx"), "b", "find pirx")
eq(desk.findDeviceId(devices, "Phone"), nil, "unknown device")
eq(desk.findDeviceId(nil, "pirx"), nil, "no device list")

-- matchesKvm
eq(desk.matchesKvm({ vendorID = 14248, productID = 1 }, cfg.kvmDevices), true, "UHK")
eq(desk.matchesKvm({ vendorID = 1133, productID = 50504 }, cfg.kvmDevices), true, "Logitech receiver, vendor-only entry")
eq(desk.matchesKvm({ vendorID = 1578, productID = 16642 }, cfg.kvmDevices), false, "other mouse")
eq(desk.matchesKvm({ vendorID = 14248, productID = 2 }, cfg.kvmDevices), false, "UHK vendor, other product")

-- pbpPlan
local on = desk.pbpPlan(0, cfg)
eq(#on, 2, "PBP on: two steps")
stepEq(on[1], 0xA5, 512, 2, "PBP on step 1")
stepEq(on[2], 0x60, 4401, 0, "PBP on step 2")
local off = desk.pbpPlan(512, cfg)
eq(#off, 2, "PBP off: two steps")
stepEq(off[1], 0x60, 0x31, 2, "PBP off step 1")
stepEq(off[2], 0xA5, 0, 0, "PBP off step 2")

-- switchPlan
local sw = desk.switchPlan(false, cfg)
eq(#sw, 1, "switch: one step")
stepEq(sw[1], 0x60, 0x11, 0, "switch step")
eq(desk.switchPlan(true, cfg), "alert", "switch refuses in PBP")

-- PBP inputs from the config: value = right << 8 | left
local cfgDP = { me = "pirx", myInput = 0x31, otherInput = 0x0F, display = "P40w", pbpLeft = 0x31, pbpRight = 0x0F }
local onDP = desk.pbpPlan(0, cfgDP)
stepEq(onDP[2], 0x60, 3889, 0, "PBP on with DisplayPort: inputs are 0x0F31")

-- swapPlan: exchange the two halves while PBP is on
local sp = desk.swapPlan(512, 3889)
eq(#sp, 1, "swap: one step")
stepEq(sp[1], 0x60, 12559, 0, "swap 0x0F31 to 0x310F")
stepEq(desk.swapPlan(512, 12559)[1], 0x60, 3889, 0, "swap back 0x310F to 0x0F31")
stepEq(desk.swapPlan(512, 4401)[1], 0x60, 12561, 0, "swap HDMI layout 0x1131 to 0x3111")
eq(desk.swapPlan(0, 3889), "off", "swap refuses when PBP is off")
eq(desk.swapPlan(nil, 3889), "unknown", "swap with unknown PBP state")
eq(desk.swapPlan(512, nil), "unknown", "swap with unknown inputs")

-- runPlan with a fake monitor
local function fakeDdc(opts)
  opts = opts or {}
  local f = { values = { [0xA5] = 0, [0x60] = 49 }, writes = {}, lose = opts.lose or {} }
  function f.set(vcp, value, cb)
    f.writes[#f.writes + 1] = { vcp, value }
    local losing = f.lose[vcp] or 0
    if losing > 0 then f.lose[vcp] = losing - 1 else f.values[vcp] = value end
    cb(not opts.reportFail)
  end
  function f.get(vcp, cb) cb(f.values[vcp]) end
  function f.after(_, fn) fn() end
  function f.count(vcp)
    local c = 0
    for _, w in ipairs(f.writes) do if w[1] == vcp then c = c + 1 end end
    return c
  end
  return f
end
local function run(plan, ddc)
  local result
  desk.runPlan(plan, ddc, function(ok) result = ok end)
  return result
end

local d1 = fakeDdc()
eq(run(desk.pbpPlan(0, cfg), d1), true, "PBP on succeeds")
eq(d1.values[0xA5], 512, "PBP on: A5 is 512")
eq(d1.values[0x60], 4401, "PBP on: inputs are 0x1131")

local d2 = fakeDdc({ lose = { [0x60] = 1 } })
eq(run(desk.pbpPlan(0, cfg), d2), true, "lost first 0x60 write: retry fixes it")
eq(d2.values[0x60], 4401, "lost first write: final inputs")
eq(d2.count(0x60), 2, "lost first write: exactly two 0x60 writes")

local d3 = fakeDdc({ lose = { [0x60] = 99 } })
eq(run(desk.pbpPlan(0, cfg), d3), false, "every 0x60 write lost: fails")
eq(d3.count(0x60), 2, "every write lost: no third attempt")

local d6 = fakeDdc()
d6.values[0xA5], d6.values[0x60] = 512, 3889
eq(run(desk.swapPlan(512, 3889), d6), true, "swap succeeds on the monitor")
eq(d6.values[0x60], 12559, "swap: the monitor's inputs are exchanged")
eq(d6.values[0xA5], 512, "swap: PBP stays on")

local d4 = fakeDdc({ reportFail = true })
eq(run(desk.switchPlan(false, cfg), d4), true, "write reports Failed. but took effect")
eq(d4.values[0x60], 0x11, "switch landed on the other input")

-- PKCE and base64url
local function opensslSha256(s)
  local tmp = os.tmpname()
  local f = assert(io.open(tmp, "wb")); f:write(s); f:close()
  local p = assert(io.popen("openssl dgst -sha256 -binary < '" .. tmp .. "'", "r"))
  local out = p:read("a"); p:close(); os.remove(tmp)
  return out
end
local sha256 = (hs and hs.hash and hs.hash.bSHA256) or opensslSha256
eq(desk.pkceChallenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk", sha256),
  "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM", "RFC 7636 Appendix B challenge")
eq(desk.base64url(string.char(0xFB, 0xFF, 0xBF)), "-_-_", "base64url swaps + and /")
eq(desk.base64url("a"), "YQ", "base64url drops padding")

-- spotifyCall: token refresh on 401
local function fakeHttp(statuses)
  local h = { requests = {} }
  function h.request(method, url, headers, body, cb)
    h.requests[#h.requests + 1] = { method = method, url = url, auth = headers.Authorization }
    local s = table.remove(statuses, 1)
    cb(s, s == 200 and { ok = true } or nil)
  end
  return h
end
local function fakeTokens()
  local t = { token = "old", refreshes = 0 }
  function t.get(cb) cb(t.token) end
  function t.refresh(cb) t.refreshes = t.refreshes + 1; t.token = "new"; cb(t.token) end
  return t
end
local function call(h, t)
  local status, decoded
  desk.spotifyCall("GET", "/v1/me/player", nil, h, t, function(s, d) status, decoded = s, d end)
  return status, decoded
end

local h1, t1 = fakeHttp({ 401, 200 }), fakeTokens()
eq(call(h1, t1), 200, "401 then 200: success after refresh")
eq(t1.refreshes, 1, "401 then 200: one refresh")
eq(#h1.requests, 2, "401 then 200: two requests")
eq(h1.requests[2].auth, "Bearer new", "retry carries the new token")
eq(h1.requests[1].url, "https://api.spotify.com/v1/me/player", "full API URL")

local h2, t2 = fakeHttp({ 401, 401 }), fakeTokens()
eq(call(h2, t2), 401, "401 twice: gives up")
eq(t2.refreshes, 1, "401 twice: one refresh only")
eq(#h2.requests, 2, "401 twice: exactly two requests")

local h3, t3 = fakeHttp({ 204 }), fakeTokens()
local s3, d3b = call(h3, t3)
eq(s3, 204, "204 passes through")
eq(d3b, nil, "204 has no body")

-- USB trigger debounce
local st = desk.triggerState(1000)
eq(desk.onUsbAdded(st, 1005, true), "ignore", "within 10 s of start")
eq(desk.onUsbAdded(st, 1020, true), "schedule", "first match after start window")
eq(desk.onUsbAdded(st, 1020.5, true), "ignore", "burst: second device")
eq(desk.onUsbAdded(st, 1021, true), "ignore", "burst: third device")
eq(desk.onUsbAdded(st, 1025, true), "ignore", "still in quiet period")
eq(desk.onUsbAdded(st, 1040, true), "schedule", "next switch later")
eq(desk.onUsbAdded(st, 1060, false), "ignore", "non-matching device")

-- PBP start via the other input (HDMI side workaround)
local cfgT = { me = "trurl", myInput = 0x11, otherInput = 0x31, pbpStartFrom = 0x31,
  spotify = { myDevice = "rhuss-mac", otherDevice = "pirx" } }
local onT = desk.pbpPlan(0, cfgT)
eq(#onT, 3, "PBP on via pirx input: three steps")
stepEq(onT[1], 0x60, 0x31, 4, "PBP on via pirx: step 1 switch input")
stepEq(onT[2], 0xA5, 512, 3, "PBP on via pirx: step 2 PBP on")
stepEq(onT[3], 0x60, 4401, 0, "PBP on via pirx: step 3 halves")
local offT = desk.pbpPlan(512, cfgT)
stepEq(offT[1], 0x60, 0x11, 2, "PBP off on trurl lands on HDMI")

-- runPlan verifies only the last value written per vcp
local d5 = fakeDdc()
eq(run(desk.pbpPlan(0, cfgT), d5), true, "PBP on via pirx succeeds")
eq(d5.values[0x60], 4401, "final inputs stay 0x1131")
eq(d5.count(0x60), 2, "no rewrite of the intermediate 0x31")

-- I2: switch with an unreadable PBP state
eq(desk.switchPlan(nil, cfg), "unknown", "switch: PBP state unknown")

-- musicHere with fakes (I1, I3)
local function fakeSpotify(player, devices, putStatus, refreshFails)
  local sp = { calls = {} }
  sp.tokens = { get = function(cb) cb("tok") end, refresh = function(cb) cb(not refreshFails and "tok2" or nil) end, login = function() end }
  sp.http = { request = function(method, url, headers, body, cb)
    sp.calls[#sp.calls + 1] = method .. " " .. url:gsub("https://api.spotify.com", "")
    if url:find("/devices") then return cb(200, devices) end
    if method == "PUT" then return cb(putStatus or 204, nil) end
    if type(player) == "number" then return cb(player, nil) end
    return cb(player and 200 or 204, player)
  end }
  return sp
end
local function withState(cfgX, ddcValuesSeq, sp)
  local reads = { [0xA5] = 0, [0x60] = 0 }
  local alerts = {}
  local ddc = {
    get = function(vcp, cb)
      reads[vcp] = reads[vcp] + 1
      local seq = ddcValuesSeq[vcp]
      cb(seq[math.min(reads[vcp], #seq)])
    end,
    set = function(_, _, cb) cb(true) end,
    after = function(_, fn) fn() end,
  }
  desk._state.cfg, desk._state.ddc, desk._state.http, desk._state.tokens = cfgX, ddc, sp.http, sp.tokens
  desk._alert = function(msg) alerts[#alerts + 1] = msg end
  return alerts
end
local function transferred(sp)
  for _, c in ipairs(sp.calls) do if c == "PUT /v1/me/player" then return true end end
  return false
end
local devs = { devices = { { id = "here", name = "pirx" }, { id = "there", name = "trurl" } } }

local sp1 = fakeSpotify(player("trurl", true), devs)
withState(cfg, { [0xA5] = { 0, 0 }, [0x60] = { 0x31 } }, sp1)
desk.musicHere(false)
eq(transferred(sp1), true, "auto: full screen twice, my input, other plays -> transfer")

local sp2 = fakeSpotify(player("trurl", true), devs)
withState(cfg, { [0xA5] = { 0, 512 }, [0x60] = { 0x31 } }, sp2)
desk.musicHere(false)
eq(transferred(sp2), false, "auto: PBP started during the wait -> no transfer (I1)")

local sp3 = fakeSpotify(player("trurl", true), devs)
withState(cfg, { [0xA5] = { 0, 0 }, [0x60] = { 0x11 } }, sp3)
desk.musicHere(false)
eq(transferred(sp3), false, "auto: monitor shows the other input -> no transfer (I1)")

local sp4 = fakeSpotify(401, devs, nil, true)
local al4 = withState(cfg, { [0xA5] = { 0, 0 }, [0x60] = { 0x31 } }, sp4)
desk.musicHere(false)
eq(#al4 >= 1 and al4[#al4]:find("401") ~= nil, true, "auto: 401 after refresh is reported (I3)")

local sp5 = fakeSpotify(player("trurl", true), devs, 500)
local al5 = withState(cfg, { [0xA5] = { 0, 0 }, [0x60] = { 0x31 } }, sp5)
desk.musicHere(false)
eq(#al5 >= 1 and al5[#al5]:find("500") ~= nil, true, "auto: failed transfer is reported (I3)")

local sp6 = fakeSpotify(player("trurl", false), devs)
local al6 = withState(cfg, { [0xA5] = { 0, 0 }, [0x60] = { 0x31 } }, sp6)
desk.musicHere(false)
eq(#al6, 0, "auto: paused music stays quiet")

-- I3: pending timers are kept until they fire
local fired, impl = false, { pending = {} }
function impl.doAfter(sec, fn) local t = { fn = fn }; impl.pending[#impl.pending + 1] = t; return t end
desk.later(3, function() fired = true end, impl)
local kept = 0; for _ in pairs(desk._state.timers) do kept = kept + 1 end
eq(kept, 1, "timer kept while pending")
impl.pending[1].fn()
kept = 0; for _ in pairs(desk._state.timers) do kept = kept + 1 end
eq(fired and kept, 0, "timer released after firing")

-- usbActions: wake on every KVM arrival, schedule the music handoff debounced
local st2 = desk.triggerState(2000)
local uhk = { eventType = "added", vendorID = 14248, productID = 1 }
local a1 = desk.usbActions(st2, uhk, 2005, cfg.kvmDevices)
eq(a1.wake, true, "wake even in the start grace")
eq(a1.schedule, false, "no handoff in the start grace")
local a2 = desk.usbActions(st2, uhk, 2020, cfg.kvmDevices)
eq(a2.wake and a2.schedule, true, "first arrival: wake and schedule")
local a3 = desk.usbActions(st2, uhk, 2021, cfg.kvmDevices)
eq(a3.wake, true, "burst: still wake")
eq(a3.schedule, false, "burst: no second handoff")
local a4 = desk.usbActions(st2, { eventType = "removed", vendorID = 14248, productID = 1 }, 2050, cfg.kvmDevices)
eq(a4.wake or a4.schedule, false, "removal: nothing")
local a5 = desk.usbActions(st2, { eventType = "added", vendorID = 1578, productID = 16642 }, 2060, cfg.kvmDevices)
eq(a5.wake or a5.schedule, false, "other device: nothing")

local result = "ok " .. n
if arg and arg[0] then print(result) end
return result
