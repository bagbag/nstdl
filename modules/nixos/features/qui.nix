{ config, ... }:
{
  imports = [ ../secrets.nix ];

  # qui derives the encryption key for stored qBittorrent credentials in
  # qui.db from sessionSecret, so keep rotate = false (the default).
  nstdl.secrets.local.qui-session-secret = {
    format = "hex";
    bytes = 32;
  };

  services.qui = {
    enable = true;
    secretFile = config.nstdl.secrets.local.qui-session-secret.path;
  };
}
