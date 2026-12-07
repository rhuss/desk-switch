-- Copy to ~/.hammerspoon/desk-config.lua and fill in. Keep it out of git.
return {
  me = "pirx",                -- this Mac
  myInput = 0x31,             -- 0x31 Thunderbolt, 0x11 HDMI, 0x0F DisplayPort
  otherInput = 0x11,          -- the other Mac's input
  display = "P40w",           -- betterdisplaycli -nameLike
  spotify = {
    clientId = "<your Spotify developer app client ID>",
    myDevice = "<Spotify device name of this Mac>",
    otherDevice = "<Spotify device name of the other Mac>",
    redirectPort = 8765,      -- redirect URI: http://127.0.0.1:8765/callback
  },
  -- USB devices whose arrival means "the KVM switched to this Mac"
  kvmDevices = {
    { vendor = 14248, product = 1 },  -- UHK 60 v1
    { vendor = 1133 },                -- Logitech receivers (any product)
  },
}
