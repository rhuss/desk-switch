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
local PBP_ON, PXP_OFF, PBP_INPUTS = 512, 0, 4401   -- 4401 = 0x1131: Thunderbolt left, HDMI right

function desk.pbpPlan(a5, cfg)
  if a5 == 0 then
    return { { VCP_PXP, PBP_ON, 2 }, { VCP_INPUT, PBP_INPUTS, 0 } }
  end
  -- Input first, then PBP off: otherwise the monitor falls back to HDMI.
  return { { VCP_INPUT, cfg.myInput, 2 }, { VCP_PXP, PXP_OFF, 0 } }
end

function desk.switchPlan(pbpOn, cfg)
  if pbpOn then return "alert" end
  return { { VCP_INPUT, cfg.otherInput, 0 } }
end

-- Runs a plan through a ddc adapter {set(vcp, value, cb), get(vcp, cb), after(sec, fn)}.
-- DDC write results are unreliable (betterdisplaycli prints "Failed." on writes
-- that took effect), so success is judged only by reading back each written
-- vcp; a mismatch gets one rewrite. done(ok, details) is called once.
function desk.runPlan(plan, ddc, done)
  local i = 0
  local function verify(k)
    if k > #plan then return done(true, "verified") end
    local vcp, value = plan[k][1], plan[k][2]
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
      if sec and sec > 0 then hs.timer.doAfter(sec, fn) else fn() end
    end,
  }
end

local state = { cfg = nil, ddc = nil, hotkeys = {} }

local function alert(msg) if hs and hs.alert then hs.alert.show(msg, 2) end end

-- Hotkey: switch to the other Mac (full screen only)
function desk.switch()
  local cfg, ddc = state.cfg, state.ddc
  ddc.get(VCP_PXP, function(a5)
    local plan = desk.switchPlan(a5 ~= nil and a5 ~= 0, cfg)
    if plan == "alert" then return alert("PBP: move the keyboard with double Shift") end
    desk.runPlan(plan, ddc, function(ok, details)
      if not ok then alert("Switch failed: " .. details) end
    end)
  end)
end

-- Hotkey: PBP on, or off landing on this Mac
function desk.pbpToggle()
  local cfg, ddc = state.cfg, state.ddc
  ddc.get(VCP_PXP, function(a5)
    if a5 == nil then return alert("Could not read the monitor state") end
    desk.runPlan(desk.pbpPlan(a5, cfg), ddc, function(ok, details)
      if ok then alert(a5 == 0 and "PBP on" or "PBP off") else alert("PBP failed: " .. details) end
    end)
  end)
end

function desk.start(cfg)
  state.cfg = cfg
  state.ddc = desk.ddcAdapter(cfg.display)
  for _, hk in ipairs(state.hotkeys) do hk:delete() end
  local mods = { "ctrl", "alt", "cmd" }
  state.hotkeys = {
    hs.hotkey.bind(mods, "M", desk.switch),
    hs.hotkey.bind(mods, "P", desk.pbpToggle),
  }
  return desk
end

return desk
