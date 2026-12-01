let
  javascriptTools =
    pkgs: with pkgs; [
      nodejs_26
      pnpm
      bun
      deno
      typescript
      typescript-language-server
      oxlint
    ];

  nativeDevelopmentTools =
    pkgs: with pkgs; [
      rustup
      gcc
    ];

  documentAuthoringTools =
    pkgs: with pkgs; [
      typst
      pandoc
    ];

  fullStackTools =
    pkgs:
    javascriptTools pkgs
    ++ [ pkgs.python3 ]
    ++ nativeDevelopmentTools pkgs;

  developerExtras =
    pkgs:
    with pkgs;
    [
      aria2
      bc
      d2
      graphviz
      libpst
      repomix
      openssl
      _7zz
      unzip
    ]
    ++
      pkgs.lib.optionals
        (
          pkgs.stdenv.hostPlatform.system == "x86_64-linux"
          || pkgs.stdenv.hostPlatform.system == "aarch64-linux"
        )
        [
          e2fsprogs
          iotop
          nmon
          wl-clipboard-rs
          iputils
        ];
in
{
  config.nstdl.profiles = {
    nixos = {
      office-suite = { pkgs, ... }: { environment.systemPackages = [ pkgs.libreoffice-fresh ]; };
      ai-agent-tools = { };
      foreign-binaries = {
        programs.nix-ld.enable = true;
      };
      container-development = { pkgs, ... }: { environment.systemPackages = [ pkgs.podman-compose ]; };
      remote-desktop = { pkgs, ... }: {
        networking.networkmanager.plugins = [ pkgs.networkmanager-openvpn ];
      };
      full-stack-developer = { pkgs, ... }: {
        programs.nix-ld.enable = true;
        environment.systemPackages = [ pkgs.podman-compose ] ++ fullStackTools pkgs;
      };
    };
    darwin.office-suite = {
      homebrew.casks = [ "libreoffice" ];
    };
    darwin.messaging = {
      homebrew.casks = [
        "discord"
        "signal"
      ];
    };
    darwin.apple-development = { pkgs, ... }: {
      environment.systemPackages = [ pkgs.cocoapods ];
      # Neither tool is in nixpkgs. The taps are declared so cleanup = "zap" never untaps them.
      homebrew.taps = [
        "getsentry/xcodebuildmcp"
        "cameroncooke/axe"
      ];
      homebrew.brews = [
        "getsentry/xcodebuildmcp/mobilebuildmcp"
        "cameroncooke/axe/axe"
      ];
    };
    darwin.ai-agent-tools = {
      homebrew.casks = [
        "codex"
        "claude-code@latest"
        "antigravity"
        "antigravity-cli"
        "claude"
        "chatgpt"
      ];
    };
    home = {
      javascript-development = { pkgs, ... }: { home.packages = javascriptTools pkgs; };
      python-development = { pkgs, ... }: { home.packages = [ pkgs.python3 ]; };
      native-development = { pkgs, ... }: { home.packages = nativeDevelopmentTools pkgs; };
      database-client = { pkgs, ... }: {
        home.packages = with pkgs; [
          postgresql_18
          dbeaver-bin
        ];
      };
      developer-extras = { pkgs, ... }: {
        home.packages = developerExtras pkgs;
      };
      system-utilities = { pkgs, ... }: {
        home.packages = with pkgs; [
          nano
          bind
          curl
          inetutils
          ipcalc
          tcpdump
          wget
          htop
        ];
      };
      document-tools = { pkgs, ... }: {
        home.packages = documentAuthoringTools pkgs ++ (with pkgs; [
          imagemagick
          pdfcpu
          poppler-utils
          qpdf
        ]);
      };
      office-tools = { pkgs, ... }: {
        home.packages = with pkgs; [
          hunspell
          hunspellDicts.en_US
          hunspellDicts.de_DE
          hyphenDicts.en_US
          hyphenDicts.de_DE
        ];
      };
      creative-media = { pkgs, ... }: {
        home.packages = with pkgs; [
          ffmpeg
          gimp
          easyeffects
        ];
      };
      remote-desktop = { pkgs, ... }: {
        home.packages = with pkgs; [
          rclone
          remmina
          rustdesk-flutter
        ];
      };
      messaging = { pkgs, ... }: {
        home.packages = pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ pkgs.signal-desktop ];
      };
      syncthing = { lib, pkgs, ... }: {
        services.syncthing = {
          enable = true;
          overrideDevices = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin false;
          overrideFolders = lib.mkIf pkgs.stdenv.hostPlatform.isDarwin false;
        };
      };
      gnome-extras = { pkgs, ... }: {
        home.packages = with pkgs; [
          gnome-tweaks
          keepassxc
          gnome-disk-utility
          dconf-editor
          devhelp
          gnome-builder
          gnomeExtensions.appindicator
          gnomeExtensions.launch-new-instance
          gnomeExtensions.status-icons
          gnomeExtensions.uptime-kuma-indicator
          usbutils
        ];
      };
      vscode = { ... }: { programs.vscode.enable = true; };
      ai-agent-tools =
        { lib, pkgs, ... }:
        {
          home.packages = [
            pkgs.beads
          ]
          ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [
            pkgs.codex
            pkgs.claude-code
          ];
          home.sessionPath = lib.optionals pkgs.stdenv.hostPlatform.isDarwin [ "/opt/homebrew/bin" ];
          # Codex runs each command as `zsh -lc` and offers no shell setting;
          # agents write bash, so split words, keep unmatched globs and leave
          # `=word` literal as bash does. Drop once Codex can select its shell.
          programs.zsh.profileExtra = ''
            if [[ ! -o interactive ]]; then
              setopt sh_word_split no_nomatch
              unsetopt equals
            fi
          '';
        };
      secret-admin =
        { pkgs, ... }:
        let
          diff-gen = pkgs.writeShellApplication {
            name = "diff-gen";
            runtimeInputs = [ pkgs.nvd ];
            text = ''
              current=/run/current-system
              profile=/nix/var/nix/profiles/system
              case $# in
                0) from=$current; to=$profile ;;
                1) from=$current; to="''${profile}-$1-link" ;;
                2) from="''${profile}-$1-link"; to="''${profile}-$2-link" ;;
                *) echo "Usage: diff-gen [generation [generation]]" >&2; exit 2 ;;
              esac
              test -e "$from" && test -e "$to"
              ${pkgs.nvd}/bin/nvd diff "$from" "$to"
            '';
          };
        in
        {
          home.packages = [
            pkgs.age
            pkgs.nix-du
            pkgs.nix-tree
            pkgs.deploy-rs
            diff-gen
          ];
        };
      full-stack-developer = { pkgs, ... }: {
        home.packages =
          with pkgs;
          fullStackTools pkgs
          ++ [ postgresql_18 ]
          ++ pkgs.lib.optionals pkgs.stdenv.hostPlatform.isLinux [ dbeaver-bin ];
      };
    };
  };
}
