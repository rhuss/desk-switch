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

return desk
