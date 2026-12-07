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

local result = "ok " .. n
if arg and arg[0] then print(result) end
return result
