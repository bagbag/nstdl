{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.nstdl;
in
{
  options.nstdl = {
    hostName = lib.mkOption {
      type = lib.types.str;
      description = "Host name managed by the nstdl profile.";
    };

    domain = lib.mkOption {
      type = lib.types.nullOr lib.types.str;
      default = null;
      description = "Accepted by the shared host schema; Darwin does not set it.";
    };

    user = {
      name = lib.mkOption {
        type = lib.types.nullOr lib.types.str;
        default = null;
        description = "Primary user. A profile never creates one by default.";
      };

      authorizedKeys = lib.mkOption {
        type = lib.types.listOf lib.types.str;
        default = [ ];
        description = "SSH public keys for the primary user.";
      };

    };
  };

  config = {
    environment.variables.NH_SHOW_ACTIVATION_LOGS = "1";

    assertions = [
      {
        assertion = cfg.user.name != null;
        message = "nstdl Darwin profiles require nstdl.user.name.";
      }
    ];

    nixpkgs.config.allowUnfree = true;
    nix = {
      package = pkgs.lix;
      settings = {
        experimental-features = [
          "nix-command"
          "flakes"
        ];
        substituters = [ "https://nix-community.cachix.org" ];
        trusted-public-keys = [
          "nix-community.cachix.org-1:mB9FSh9qf2dCimDSUo8Zy7bkq5CX+/rkCWyvRCYg3Fs="
        ];
      };
      gc = {
        automatic = lib.mkDefault true;
        interval = {
          Hour = lib.mkDefault 8;
          Minute = lib.mkDefault 0;
        };
        options = lib.mkDefault "--delete-older-than 7d";
      };
      optimise = {
        automatic = lib.mkDefault true;
        interval = {
          Hour = lib.mkDefault 8;
          Minute = lib.mkDefault 0;
        };
      };
    };
    networking.hostName = cfg.hostName;
    environment.shells = [ pkgs.nushell ];

    # Apple's /etc/ssh/crypto/apple.conf (included via 100-macos.conf) prepends
    # classical ecdh-sha2-nistp256 ahead of mlkem768x25519-sha256 for both
    # /usr/bin/ssh and Nix's openssh (--sysconfdir=/etc/ssh). Sorting before
    # 100-macos.conf restores hybrid PQ key exchange first-match-wins without
    # breaking /usr/bin/ssh (10.5p1).
    environment.etc."ssh/ssh_config.d/00-nstdl-pq.conf".text = ''
      Host *
        KexAlgorithms ^mlkem768x25519-sha256,mlkem768nistp256-sha256,sntrup761x25519-sha512
    '';

    users.users = lib.mkIf (cfg.user.name != null) {
      ${cfg.user.name} = {
        home = "/Users/${cfg.user.name}";
        shell = pkgs.zsh;
        openssh.authorizedKeys.keys = cfg.user.authorizedKeys;
      };
    };

    system.primaryUser = lib.mkIf (cfg.user.name != null) cfg.user.name;
  };
}
