-- Copy to ~/.hammerspoon/desk-config.lua and fill in. Keep it out of git.
return {
  me = "pirx",                -- this Mac
  myInput = 0x31,             -- 0x31 Thunderbolt, 0x11 HDMI, 0x0F DisplayPort
  otherInput = 0x11,          -- the other Mac's input
  display = "P40w",           -- betterdisplaycli -nameLike
  -- pbpLeft = 0x31,          -- PBP left half (default 0x31 Thunderbolt); same on both Macs
  -- pbpRight = 0x11,         -- PBP right half (default 0x11 HDMI; 0x0F for DisplayPort)
  -- pbpStartFrom = 0x31,     -- HDMI side only: start PBP via this input (P40w-20 shows
  --                          -- "PBP error" when PBP starts while HDMI is on screen)
  spotify = {
    clientId = "<your Spotify developer app client ID>",
    myDevice = "<Spotify device name of this Mac>",
    otherDevice = "<Spotify device name of the other Mac>",
    redirectPort = 39517,     -- redirect URI http + 127.0.0.1 + this port + /callback (must match the Spotify app)
  },
  -- USB devices whose arrival means "the KVM switched to this Mac"
  kvmDevices = {
    { vendor = 14248, product = 1 },  -- UHK 60 v1
    { vendor = 1133 },                -- Logitech receivers (any product)
  },
}
