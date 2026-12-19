{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.services.nstdl.stalwart;
  runtimePathType = import ../../../lib/runtime-path.nix lib;

  # Upstream docker.io/stalwartlabs/stalwart runs as UID/GID 2000 (`stalwart`).
  stalwartUid = 2000;
  stalwartGid = 2000;

  provisionStateDir = "/var/lib/stalwart-provision";
  provisionPasswordFile = "${provisionStateDir}/password";
  mailPorts = [
    25
    465
    993
    4190
  ];

  acmeChallengeMap = {
    "dns-01" = "Dns01";
    "dns-persist-01" = "DnsPersist01";
    "tls-alpn-01" = "TlsAlpn01";
    "http-01" = "Http01";
  };

  dnsAcmeChallenges = [
    "dns-01"
    "dns-persist-01"
  ];

  reservedSettingsObjects = [
    "Account"
    "Domain"
    "NetworkListener"
    "DnsServer"
    "AcmeProvider"
  ];

  reservedDnsExtraKeys = [
    "@type"
    "description"
  ]
  ++ lib.attrNames cfg.dns.secretEnvVars;

  reservedAcmeExtraKeys = [
    "directory"
    "challengeType"
    "contact"
    "description"
  ];

  reservedDomainExtraKeys = [
    "name"
    "enable"
  ];

  reservedGroupExtraKeys = [
    "@type"
    "name"
    "domainId"
    "description"
    "aliases"
  ];

  reservedUserExtraKeys = [
    "@type"
    "name"
    "domainId"
    "description"
    "timeZone"
    "roles"
    "aliases"
    "memberGroupIds"
    "credentials"
  ];

  # Recursively merge Stalwart JSON objects, replacing instead of merging when
  # an override switches a tagged-union `"@type"` variant (so switching e.g.
  # `dkimManagement` from `Automatic` to `Manual` does not leak `algorithms`).
  mergeStalwartAttrs =
    lhs: rhs:
    if builtins.isAttrs lhs && builtins.isAttrs rhs then
      if rhs ? "@type" && (lhs."@type" or null) != rhs."@type" then
        rhs
      else
        lhs
        // lib.mapAttrs (
          name: rval: if lhs ? ${name} then mergeStalwartAttrs lhs.${name} rval else rval
        ) rhs
    else
      rhs;

  shortHash = s: builtins.substring 0 16 (builtins.hashString "sha256" s);
  domainKey = name: "domain-${shortHash name}";
  domainRef = name: "#${domainKey name}";
  groupKey = email: "group-${shortHash email}";
  groupRef = email: "#${groupKey email}";
  userKey = email: "user-${shortHash email}";
  credId = email: "pw-${shortHash email}";

  isValidHostname =
    s:
    builtins.match "^[a-z0-9]([a-z0-9-]*[a-z0-9])?(\\.[a-z0-9]([a-z0-9-]*[a-z0-9])?)+$" s != null;

  isValidEmail =
    s:
    s == lib.toLower s
    && builtins.match "^[^@[:space:]]+@[^@[:space:]]+$" s != null;

  isValidEnvVarName = s: builtins.match "^[A-Za-z_][A-Za-z0-9_]*$" s != null;

  splitEmail =
    s:
    let
      parts = lib.splitString "@" s;
    in
    {
      local = builtins.elemAt parts 0;
      domain = builtins.elemAt parts 1;
    };

  hasBadPathSegment = p: lib.any (seg: seg == "." || seg == "..") (lib.splitString "/" p);

  isValidStateDir =
    p:
    p != "/"
    && !(lib.hasSuffix "/" p)
    && !(hasBadPathSegment p)
    && builtins.match "^[^[:space:]:]+$" p != null
    && p != provisionStateDir
    && !(lib.hasPrefix "${provisionStateDir}/" p)
    && !(lib.hasPrefix "${p}/" provisionStateDir);

  domainNames = lib.attrNames cfg.domains;
  provisionEmail = if cfg.primaryDomain != null then "provision@${cfg.primaryDomain}" else null;

  effectiveEnvironmentFiles = lib.unique (
    lib.optional (cfg.dns.environmentFile != null) cfg.dns.environmentFile ++ cfg.environmentFiles
  );

  mkAliases =
    aliases:
    builtins.listToAttrs (
      lib.imap0 (
        i: email:
        let
          parsed = splitEmail email;
        in
        {
          name = toString i;
          value = {
            name = parsed.local;
            domainId = domainRef parsed.domain;
          };
        }
      ) aliases
    );

  # Static RocksDB pointer mounted read-only at /etc/stalwart; skips Bootstrap Mode on fresh installs.
  configDir = pkgs.writeTextDir "config.json" (
    builtins.toJSON {
      "@type" = "RocksDb";
      path = "/var/lib/stalwart/";
    }
  );

  listenersPlan = {
    "@type" = "reconcile";
    object = "NetworkListener";
    matchOn = [ "name" ];
    value = {
      listener-http = {
        name = "http";
        protocol = "http";
        bind = {
          "127.0.0.1:${toString cfg.httpPort}" = true;
          "[::1]:${toString cfg.httpPort}" = true;
        };
      };
      listener-smtp = {
        name = "smtp";
        protocol = "smtp";
        bind."[::]:25" = true;
      };
      listener-submissions = {
        name = "submissions";
        protocol = "smtp";
        bind."[::]:465" = true;
        implicitTls = true;
      };
      listener-imaps = {
        name = "imaps";
        protocol = "imap";
        bind."[::]:993" = true;
        implicitTls = true;
      };
      listener-sieve = {
        name = "sieve";
        protocol = "manageSieve";
        bind."[::]:4190" = true;
      };
    };
  };

  defaultNonSystemSettings = {
    DnsResolver."@type" = "Cloudflare";
    Http = {
      clientIpSource = "xForwardedFor";
      enableHsts = true;
    };
    Security = {
      authBanPeriod = 3600000; # 1h
      authBanRate = {
        count = 20;
        period = 900000; # 15m
      };
      scanBanPeriod = 86400000; # 24h
      abuseBanPeriod = 86400000; # 24h
      loiterBanPeriod = 3600000; # 1h
    };
    SpamSettings.scoreReject = 12.0;
    SenderAuth.arcVerify = {
      match."0" = {
        "if" = "local_port == 25";
        "then" = "relaxed";
      };
      "else" = "disable";
    };
    MtaSts.mode = "enforce";
  }
  // lib.optionalAttrs (cfg.search.languages != null) {
    Search.supportedLanguages = lib.genAttrs cfg.search.languages (_: true);
  };

  nonSystemSettingsKeys = lib.unique (
    lib.attrNames defaultNonSystemSettings
    ++ lib.attrNames (removeAttrs cfg.settings [ "SystemSettings" ])
  );

  mergedSettingsUpdates = lib.concatMap (
    obj:
    let
      hasOverride = cfg.settings ? ${obj};
      override = cfg.settings.${obj};
      hasDefault = defaultNonSystemSettings ? ${obj};
    in
    if hasOverride && override == null then
      [ ]
    else
      [
        {
          "@type" = "update";
          object = obj;
          value =
            if hasOverride && hasDefault then
              mergeStalwartAttrs defaultNonSystemSettings.${obj} override
            else if hasOverride then
              override
            else
              defaultNonSystemSettings.${obj};
        }
      ]
  ) nonSystemSettingsKeys;

  effectiveDnsServer =
    if cfg.dns.provider == null then
      null
    else
      cfg.dns.extraConfig
      // (lib.mapAttrs (_: varName: {
        "@type" = "EnvironmentVariable";
        variableName = varName;
      }) cfg.dns.secretEnvVars)
      // {
        "@type" = cfg.dns.provider;
        description = if cfg.dns.description != null then cfg.dns.description else cfg.dns.provider;
      };

  effectiveAcmeProvider =
    if !cfg.acme.enable then
      null
    else
      cfg.acme.extraConfig
      // {
        challengeType = acmeChallengeMap.${cfg.acme.challenge};
        contact = lib.genAttrs cfg.acme.contact (_: true);
        description = cfg.acme.description;
        directory = cfg.acme.directory;
      };

  mkDomainObj =
    name: dom:
    let
      defaults = {
        certificateManagement =
          if dom.automaticTls then
            {
              "@type" = "Automatic";
              acmeProviderId = "#acme-letsencrypt";
            }
          else
            { "@type" = "Manual"; };
        dkimManagement =
          if dom.automaticDkim then
            {
              "@type" = "Automatic";
              algorithms = {
                Dkim1Ed25519Sha256 = true;
                Dkim1RsaSha256 = true;
                Dkim2Ed25519Sha256 = true;
                Dkim2RsaSha256 = true;
                Dkim2MlDsa44 = true;
              };
            }
          else
            { "@type" = "Manual"; };
        # CAA is omitted by default: Stalwart's automatic CAA pins accounturi
        # to its own Let's Encrypt account, which blocks external ACME clients
        # (such as NixOS security.acme for nginx vhosts).
        dnsManagement =
          if dom.automaticDns then
            {
              "@type" = "Automatic";
              dnsServerId = "#dns-primary";
              publishRecords = {
                autoConfig = true;
                autoConfigLegacy = true;
                autoDiscover = true;
                dkim = true;
                dmarc = true;
                mtaSts = true;
                mx = true;
                spf = true;
                srv = true;
                tlsRpt = true;
              }
              // lib.optionalAttrs dom.publishCaa { caa = true; };
            }
          else
            { "@type" = "Manual"; };
      };
    in
    (mergeStalwartAttrs defaults dom.extraConfig)
    // {
      inherit name;
      inherit (dom) enable;
    };

  systemSettingsValue =
    (
      if cfg.settings ? SystemSettings && cfg.settings.SystemSettings == null then
        { }
      else
        mergeStalwartAttrs { "services/pop3" = null; } (cfg.settings.SystemSettings or { })
    )
    // {
      defaultHostname = cfg.hostname;
      defaultDomainId = domainRef cfg.primaryDomain;
    };

  accountUpsertValues =
    lib.mapAttrs' (
      email: grp:
      let
        parsed = splitEmail email;
      in
      lib.nameValuePair (groupKey email) (
        grp.extraConfig
        // {
          "@type" = "Group";
          name = parsed.local;
          domainId = domainRef parsed.domain;
          description = grp.description;
          aliases = mkAliases grp.aliases;
        }
      )
    ) cfg.groups
    // lib.mapAttrs' (
      email: usr:
      let
        parsed = splitEmail email;
      in
      lib.nameValuePair (userKey email) (
        (removeAttrs usr.extraConfig [ "credentials" ])
        // {
          "@type" = "User";
          name = parsed.local;
          domainId = domainRef parsed.domain;
          description = usr.description;
          timeZone = usr.timeZone;
          roles."@type" = if usr.admin then "Admin" else "User";
          aliases = mkAliases usr.aliases;
          memberGroupIds = builtins.listToAttrs (
            map (g: {
              name = groupRef g;
              value = true;
            }) usr.groups
          );
        }
      )
    ) cfg.users;

  # Main declarative plan applied by `nstdl-stalwart` via `stalwart-cli apply`.
  # Stateless infrastructure is reconciled; data-bearing Domain and Account
  # objects are upserted (undeclared objects are locked/disabled, never deleted),
  # and Password credentials are patched separately via JSON pointers to preserve
  # user-managed 2FA (`otpUrl`), passkeys, app passwords, and API keys.
  mainPlan =
    mergedSettingsUpdates
    ++ [ listenersPlan ]
    ++ lib.optional (effectiveDnsServer != null) {
      "@type" = "reconcile";
      object = "DnsServer";
      matchOn = [ "description" ];
      value.dns-primary = effectiveDnsServer;
    }
    ++ lib.optional (effectiveAcmeProvider != null) {
      "@type" = "reconcile";
      object = "AcmeProvider";
      matchOn = [
        "directory"
        "challengeType"
      ];
      value.acme-letsencrypt = effectiveAcmeProvider;
    }
    ++ [
      {
        "@type" = "upsert";
        object = "Domain";
        matchOn = [ "name" ];
        value = lib.mapAttrs' (name: dom: lib.nameValuePair (domainKey name) (mkDomainObj name dom)) cfg.domains;
      }
      {
        "@type" = "update";
        object = "SystemSettings";
        value = systemSettingsValue;
      }
    ]
    ++ lib.optional (accountUpsertValues != { }) {
      "@type" = "upsert";
      object = "Account";
      matchOn = [
        "name"
        "domainId"
      ];
      value = accountUpsertValues;
    }
    ++ cfg.extraPlan;

  specFile = pkgs.writeText "stalwart-spec.json" (
    builtins.toJSON {
      primaryDomain = cfg.primaryDomain;
      provisionUser = provisionEmail;
      domains = domainNames;
      groups = lib.mapAttrs (_: grp: { inherit (grp) aliases; }) cfg.groups;
      users = lib.mapAttrs (email: usr: {
        managePassword = usr.managePassword;
        credentialId = if usr.managePassword && usr.passwordFile != null then credId email else null;
        inherit (usr) aliases;
      }) cfg.users;
      plan = mainPlan;
    }
  );

  nstdlStalwart = pkgs.callPackage ../../../packages/nstdl-stalwart { };

  # Minimal bootstrap plan: depends ONLY on listeners (httpPort) and
  # primaryDomain, so editing users, groups, domains, passwords, or settings
  # never changes bootstrapScript and never restarts podman-stalwart.service.
  bootstrapPlanFile = pkgs.writeText "stalwart-bootstrap-plan.ndjson" (
    lib.concatMapStringsSep "\n" builtins.toJSON [
      listenersPlan
      {
        "@type" = "upsert";
        object = "Domain";
        matchOn = [ "name" ];
        value.${domainKey cfg.primaryDomain} = {
          name = cfg.primaryDomain;
          enable = true;
        };
      }
      {
        "@type" = "upsert";
        object = "Account";
        matchOn = [
          "name"
          "domainId"
        ];
        value.user-provision = {
          "@type" = "User";
          name = "provision";
          domainId = domainRef cfg.primaryDomain;
          description = "Declarative provisioning";
          roles."@type" = "Admin";
        };
      }
    ]
    + "\n"
  );

  bootstrapRenderJq = ''
    if .object == "Account" then
      .value."user-provision".credentials."0" = {
        "@type": "Password",
        "allowedIps": { "127.0.0.1/32": true, "::1/128": true },
        "secret": ($provision_pw | sub("[\r\n]+$"; ""))
      }
    else
      .
    end
  '';

  bootstrapApplyScript = pkgs.writeShellApplication {
    name = "stalwart-bootstrap-apply";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.curl
      pkgs.jq
      pkgs.stalwart-cli
    ];
    text = ''
      target_url=""
      for _ in $(seq 1 60); do
        for candidate in $STALWART_CANDIDATE_URLS; do
          code="$(curl -sS --max-time 2 -o /dev/null -w '%{http_code}' "$candidate/.well-known/jmap" 2>/dev/null || true)"
          if [[ "$code" == "307" ]]; then
            target_url="$candidate"
            break 2
          fi
        done
        sleep 1
      done
      if [[ -z "$target_url" ]]; then
        echo "stalwart-bootstrap-apply: Stalwart not reachable on $STALWART_CANDIDATE_URLS after 60s" >&2
        exit 1
      fi
      export STALWART_URL="$target_url"
      jq -c --rawfile provision_pw "$PROVISION_PASSWORD_FILE" \
        ${lib.escapeShellArg bootstrapRenderJq} \
        ${bootstrapPlanFile} \
        | exec timeout 120 stalwart-cli --no-color apply --stdin
    '';
  };

  bootstrapScript = pkgs.writeShellApplication {
    name = "stalwart-bootstrap";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.podman
      pkgs.util-linux
    ];
    text = ''
      # Do not leak podman-stalwart.service's Type=notify socket into the
      # temporary bootstrap container, or stopping it sends STOPPING=1 and
      # makes systemd reject the real container's READY=1.
      unset NOTIFY_SOCKET

      state_dir=${lib.escapeShellArg cfg.stateDir}
      pw_file=${lib.escapeShellArg provisionPasswordFile}

      if [[ -e "$state_dir/CURRENT" && -e "$pw_file" ]]; then
        exit 0
      fi

      staging=""
      tmp="$(mktemp -d)"
      cleanup() {
        podman rm -f stalwart-bootstrap >/dev/null 2>&1 || true
        if [[ -n "$staging" ]]; then
          rm -rf "$staging"
        fi
        rm -rf "$tmp"
      }
      trap cleanup EXIT

      if [[ -e "$state_dir/CURRENT" ]]; then
        fresh=0
        data_dir="$state_dir"
        candidate_urls=${
          lib.escapeShellArg (
            if cfg.httpPort == 8080 then
              "http://127.0.0.1:8080"
            else
              "http://127.0.0.1:${toString cfg.httpPort} http://127.0.0.1:8080"
          )
        }
      else
        if [[ -n "$(ls -A "$state_dir" 2>/dev/null || true)" ]]; then
          echo "stalwart-bootstrap: refusing to initialize non-empty stateDir '$state_dir' without RocksDB CURRENT file" >&2
          exit 1
        fi
        fresh=1
        staging="$(mktemp -d "$(dirname "$state_dir")/.stalwart-bootstrap.XXXXXX")"
        chown ${toString stalwartUid}:${toString stalwartGid} "$staging"
        chmod 0750 "$staging"
        data_dir="$staging"
        candidate_urls="http://127.0.0.1:8080"
      fi

      recovery_pw="$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"
      provision_pw_file="$tmp/provision-password"
      env_file="$tmp/bootstrap.env"
      (
        umask 077
        od -An -tx1 -N32 /dev/urandom | tr -d ' \n' > "$provision_pw_file"
        printf 'STALWART_RECOVERY_ADMIN=bootstrap:%s\n' "$recovery_pw" > "$env_file"
      )

      podman run -d --replace --name stalwart-bootstrap \
        --sdnotify=ignore \
        --network=none \
        --env-file "$env_file" \
        -v "${configDir}:/etc/stalwart:ro" \
        -v "$data_dir:/var/lib/stalwart" \
        ${lib.escapeShellArg cfg.image} >/dev/null

      pid="$(podman inspect -f '{{.State.Pid}}' stalwart-bootstrap)"
      XDG_CACHE_HOME="$tmp/cache" \
        STALWART_CANDIDATE_URLS="$candidate_urls" \
        STALWART_USER="bootstrap" \
        STALWART_PASSWORD="$recovery_pw" \
        PROVISION_PASSWORD_FILE="$provision_pw_file" \
        nsenter -t "$pid" -n -- ${lib.getExe bootstrapApplyScript}

      podman stop -t 15 stalwart-bootstrap >/dev/null

      if (( fresh )); then
        install -d -m 0750 -o ${toString stalwartUid} -g ${toString stalwartGid} "$state_dir"
        shopt -s dotglob nullglob
        mv "$staging"/* "$state_dir/"
      fi

      install -d -m 0700 -o root -g root ${lib.escapeShellArg provisionStateDir}
      install -m 0400 -o root -g root "$provision_pw_file" "$pw_file.tmp"
      mv -f "$pw_file.tmp" "$pw_file"
    '';
  };

  userCredentials = lib.concatLists (
    lib.mapAttrsToList (
      email: usr:
      lib.optional (usr.managePassword && usr.passwordFile != null) "${credId email}:${usr.passwordFile}"
    ) cfg.users
  );

  ageSecrets = config.age.secrets or { };
  userPasswordPaths = lib.filter (p: p != null) (
    lib.mapAttrsToList (_: u: if u.managePassword then u.passwordFile else null) cfg.users
  );
  agePasswordTriggers = map (s: s.file) (
    lib.filter (s: lib.elem s.path userPasswordPaths) (lib.attrValues ageSecrets)
  );
  ageEnvTriggers = map (s: s.file) (
    lib.filter (s: lib.elem s.path effectiveEnvironmentFiles) (lib.attrValues ageSecrets)
  );

  allGroupAliases = lib.concatLists (lib.mapAttrsToList (_: g: g.aliases) cfg.groups);
  allUserAliases = lib.concatLists (lib.mapAttrsToList (_: u: u.aliases) cfg.users);
  allDeclaredEmails =
    lib.attrNames cfg.groups
    ++ lib.attrNames cfg.users
    ++ allGroupAliases
    ++ allUserAliases;

  duplicateEmails = lib.filter (
    email: lib.count (candidate: candidate == email) allDeclaredEmails > 1
  ) (lib.unique allDeclaredEmails);

  badEmails = lib.filter (email: !isValidEmail email) allDeclaredEmails;

  unknownEmailDomains = lib.unique (
    lib.filter (d: !(cfg.domains ? ${d})) (
      map (email: (splitEmail email).domain) (lib.filter isValidEmail allDeclaredEmails)
    )
  );

  unknownUserGroups = lib.unique (
    lib.filter (g: !(cfg.groups ? ${g})) (
      lib.concatLists (lib.mapAttrsToList (_: u: u.groups) cfg.users)
    )
  );

  badDomains = lib.filter (d: d != lib.toLower d || !isValidHostname d) domainNames;

  badDnsSecretEnvVars = lib.filter (v: !isValidEnvVarName v) (lib.attrValues cfg.dns.secretEnvVars);

  badDnsExtraKeys = lib.filter (k: lib.elem k reservedDnsExtraKeys) (lib.attrNames cfg.dns.extraConfig);

  badAcmeExtraKeys = lib.filter (k: lib.elem k reservedAcmeExtraKeys) (lib.attrNames cfg.acme.extraConfig);

  forbiddenSettingsKeys = lib.filter (k: lib.elem k reservedSettingsObjects) (lib.attrNames cfg.settings);

  badDomainExtraKeys = lib.unique (
    lib.concatMap (
      d: lib.filter (k: lib.elem k reservedDomainExtraKeys) (lib.attrNames d.extraConfig)
    ) (lib.attrValues cfg.domains)
  );

  badGroupExtraKeys = lib.unique (
    lib.concatMap (
      g: lib.filter (k: lib.elem k reservedGroupExtraKeys) (lib.attrNames g.extraConfig)
    ) (lib.attrValues cfg.groups)
  );

  badUserExtraKeys = lib.unique (
    lib.concatMap (
      u: lib.filter (k: lib.elem k reservedUserExtraKeys) (lib.attrNames u.extraConfig)
    ) (lib.attrValues cfg.users)
  );

  systemSettingsOverride =
    if cfg.settings ? SystemSettings && cfg.settings.SystemSettings != null then
      cfg.settings.SystemSettings
    else
      { };

  discoveryHostnames = lib.concatMap (
    d:
    map (sub: "${sub}.${d}") [
      "mta-sts"
      "autoconfig"
      "autodiscover"
      "ua-auto-config"
    ]
  ) domainNames;
in
{
  imports = [ ./systemd-sandbox.nix ];

  options.services.nstdl.stalwart = {
    enable = lib.mkEnableOption ''
      declarative Stalwart Mail & Collaboration Server (1.3+ via Podman OCI
      container). Domains, groups, and users are upserted rather than deleted:
      removed users are locked out (`credentials: {}`, `roles: User`,
      `aliases: {}`), removed groups have aliases cleared, and removed domains
      are disabled (`enable: false`) while preserving stored mailboxes.
      Password credentials are patched in place without touching user-managed
      2FA (`otpUrl`), passkeys, app passwords, or API keys'';

    image = lib.mkOption {
      type = lib.types.nonEmptyStr;
      default = "docker.io/stalwartlabs/stalwart:v1.3.1";
      description = "OCI container image for Stalwart.";
    };

    stateDir = lib.mkOption {
      type = runtimePathType;
      default = "/var/lib/stalwart";
      description = "Host directory storing Stalwart's RocksDB database (owned by UID/GID 2000).";
    };

    httpPort = lib.mkOption {
      type = lib.types.ints.between 1 65535;
      default = 8080;
      description = ''
        Loopback HTTP port (`127.0.0.1` and `[::1]`) for reverse-proxying WebUI,
        JMAP, CalDAV, CardDAV, MTA-STS, and autoconfig. Changing this after
        initial bootstrap requires re-bootstrapping (`rm /var/lib/stalwart-provision/password
        && systemctl restart podman-stalwart.service`).
      '';
    };

    openFirewall = lib.mkOption {
      type = lib.types.bool;
      default = true;
      description = "Open TCP ports 25 (SMTP), 465 (SMTPS), 993 (IMAPS), and 4190 (ManageSieve).";
    };

    environmentFiles = lib.mkOption {
      type = lib.types.listOf runtimePathType;
      default = [ ];
      description = ''
        Additional runtime environment files passed to the live Stalwart
        container (beyond `dns.environmentFile`). `age.secrets` files
        automatically trigger `podman-stalwart.service` restarts when updated;
        rotating `nstdl.secrets.local` files should add
        `"podman-stalwart.service"` to their `restartServices`.
      '';
    };

    primaryDomain = lib.mkOption {
      type = lib.types.nullOr lib.types.nonEmptyStr;
      default = if builtins.length domainNames == 1 then builtins.head domainNames else null;
      description = ''
        Primary mail domain used for `SystemSettings.defaultDomainId` and the
        internal loopback-locked `provision@<primaryDomain>` account. Defaults
        to the sole entry in `domains` when only one domain is declared.
        Changing this after initial bootstrap requires re-bootstrapping.
      '';
    };

    hostname = lib.mkOption {
      type = lib.types.nullOr lib.types.nonEmptyStr;
      default = if cfg.primaryDomain != null then "mail.${cfg.primaryDomain}" else null;
      description = "Public mail server hostname (`SystemSettings.defaultHostname`). Defaults to `mail.<primaryDomain>`.";
    };

    dns = {
      provider = lib.mkOption {
        type = lib.types.nullOr lib.types.nonEmptyStr;
        default = null;
        example = "Hetzner";
        description = ''
          Stalwart `DnsServer` provider name (e.g. `"Hetzner"`, `"Cloudflare"`,
          `"DigitalOcean"`, `"DeSEC"`, `"Route53"`, `"PowerDns"`, `"Tsig"`).
          When set, automatic DNS record publishing and ACME DNS-01 default to
          enabled for declared domains.
        '';
      };

      description = lib.mkOption {
        type = lib.types.nullOr lib.types.nonEmptyStr;
        default = null;
        description = "Display description for the Stalwart `DnsServer` object. Defaults to `dns.provider`.";
      };

      environmentFile = lib.mkOption {
        type = lib.types.nullOr runtimePathType;
        default = null;
        example = lib.literalExpression "config.age.secrets.acme-hetzner-environment.path";
        description = ''
          Optional runtime environment file supplying credentials referenced by
          `dns.secretEnvVars`. Automatically passed to the Stalwart container
          and wired into `age.secrets` restart triggers.
        '';
      };

      secretEnvVars = lib.mkOption {
        type = lib.types.attrsOf lib.types.nonEmptyStr;
        default = { };
        example = {
          secret = "HETZNER_API_TOKEN";
        };
        description = ''
          Map of Stalwart `DnsServer` secret field names (such as `secret`,
          `apiKey`, `token`, `secretKey`, or `key`) to environment variable
          names read from `dns.environmentFile` or `environmentFiles`.
        '';
      };

      extraConfig = lib.mkOption {
        type = lib.types.attrs;
        default = { };
        example = {
          region = "eu-central-1";
          hostedZoneId = "Z1234567890";
        };
        description = "Additional provider-specific Stalwart `DnsServer` fields (cannot set `@type`, `description`, or keys in `secretEnvVars`).";
      };
    };

    acme = {
      enable = lib.mkOption {
        type = lib.types.bool;
        default = cfg.dns.provider != null;
        description = "Manage TLS certificates automatically via ACME. Defaults to `true` when `dns.provider` is set.";
      };

      directory = lib.mkOption {
        type = lib.types.nonEmptyStr;
        default = "https://acme-v02.api.letsencrypt.org/directory";
        description = "ACME directory URL.";
      };

      challenge = lib.mkOption {
        type = lib.types.enum (lib.attrNames acmeChallengeMap);
        default = "dns-01";
        description = "ACME challenge type (`dns-01`, `dns-persist-01`, `tls-alpn-01`, or `http-01`).";
      };

      contact = lib.mkOption {
        type = lib.types.listOf lib.types.nonEmptyStr;
        default = lib.optional (cfg.primaryDomain != null) "postmaster@${cfg.primaryDomain}";
        example = [ "postmaster@example.com" ];
        description = "Contact email addresses for the ACME account. Defaults to `[ \"postmaster@<primaryDomain>\" ]`.";
      };

      description = lib.mkOption {
        type = lib.types.nonEmptyStr;
        default = "Let's Encrypt";
        description = "Display description for the Stalwart `AcmeProvider` object.";
      };

      extraConfig = lib.mkOption {
        type = lib.types.attrs;
        default = { };
        example = {
          renewBefore = "R23";
        };
        description = "Additional Stalwart `AcmeProvider` fields (cannot set `directory`, `challengeType`, `contact`, or `description`).";
      };
    };

    domains = lib.mkOption {
      default = { };
      description = "Mail domains managed declaratively by Stalwart.";
      type = lib.types.attrsOf (
        lib.types.submodule (
          { config, ... }:
          {
            options = {
              enable = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = "Whether this domain is enabled in Stalwart.";
              };
              automaticDns = lib.mkOption {
                type = lib.types.bool;
                default = cfg.dns.provider != null;
                description = "Publish DNS records automatically via `dns.provider` (CAA omitted unless `publishCaa = true`).";
              };
              automaticTls = lib.mkOption {
                type = lib.types.bool;
                default =
                  cfg.acme.enable
                  && (!(lib.elem cfg.acme.challenge dnsAcmeChallenges) || config.automaticDns);
                description = "Provision TLS certificates automatically via `acme`.";
              };
              automaticDkim = lib.mkOption {
                type = lib.types.bool;
                default = true;
                description = "Manage DKIM signing keys automatically (DKIM1/DKIM2 Ed25519, RSA, and ML-DSA-44).";
              };
              publishCaa = lib.mkOption {
                type = lib.types.bool;
                default = false;
                description = ''
                  Publish CAA records automatically via `dns.provider`. Off by
                  default because Stalwart pins `accounturi` to its own ACME
                  account, which blocks external ACME clients (such as NixOS
                  `security.acme` for nginx vhosts).
                '';
              };
              extraConfig = lib.mkOption {
                type = lib.types.attrs;
                default = { };
                description = "Additional Stalwart `Domain` fields merged over module defaults (cannot set `name` or `enable`).";
              };
            };
          }
        )
      );
    };

    groups = lib.mkOption {
      default = { };
      description = "Mail groups keyed by canonical lowercase email address (`name@domain`).";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            description = lib.mkOption {
              type = lib.types.nullOr lib.types.nonEmptyStr;
              default = null;
              description = "Optional display description.";
            };
            aliases = lib.mkOption {
              type = lib.types.listOf lib.types.nonEmptyStr;
              default = [ ];
              description = "Canonical lowercase alias email addresses for this group.";
            };
            extraConfig = lib.mkOption {
              type = lib.types.attrs;
              default = { };
              description = "Additional unmanaged Stalwart `Group` account fields (cannot set managed keys such as `@type`, `name`, `domainId`, `description`, or `aliases`).";
            };
          };
        }
      );
    };

    users = lib.mkOption {
      default = { };
      description = "User accounts keyed by canonical lowercase email address (`name@domain`).";
      type = lib.types.attrsOf (
        lib.types.submodule {
          options = {
            description = lib.mkOption {
              type = lib.types.nullOr lib.types.nonEmptyStr;
              default = null;
              description = "Optional display description.";
            };
            admin = lib.mkOption {
              type = lib.types.bool;
              default = false;
              description = "Grant Stalwart's built-in `Admin` role instead of `User`.";
            };
            managePassword = lib.mkOption {
              type = lib.types.bool;
              default = true;
              description = ''
                Whether `nstdl-stalwart` manages this user's `@type == "Password"`
                credential. When `true` (default), `passwordFile` patches the
                Password secret in place (preserving 2FA `otpUrl`, passkeys, app
                passwords, and API keys), and `passwordFile = null` removes any
                Password credential (for passwordless OIDC/Passkey accounts).
                Set to `false` (with `passwordFile = null`) to let the user
                manage their own password in Stalwart WebUI; removing the user
                from `users` still locks out all credentials.
              '';
            };
            passwordFile = lib.mkOption {
              type = lib.types.nullOr runtimePathType;
              default = null;
              description = ''
                Runtime path to a password or Argon2id hash file, loaded as a
                systemd credential. Patches only the `@type == "Password"` entry
                in place so user-managed 2FA (`otpUrl`), passkeys, app passwords,
                and API keys are preserved. `age.secrets` files automatically
                trigger `stalwart-provision.service` restarts when updated;
                rotating `nstdl.secrets.local` files should add
                `"stalwart-provision.service"` to their `restartServices`.
              '';
            };
            aliases = lib.mkOption {
              type = lib.types.listOf lib.types.nonEmptyStr;
              default = [ ];
              description = "Canonical lowercase alias email addresses for this user.";
            };
            groups = lib.mkOption {
              type = lib.types.listOf lib.types.nonEmptyStr;
              default = [ ];
              description = "Declared group email addresses this user belongs to.";
            };
            timeZone = lib.mkOption {
              type = lib.types.nullOr lib.types.nonEmptyStr;
              default = null;
              description = "Optional IANA time zone (e.g. `Europe/Berlin`).";
            };
            extraConfig = lib.mkOption {
              type = lib.types.attrs;
              default = { };
              description = "Additional unmanaged Stalwart `User` account fields such as `quotas`, `locale`, or `permissions` (cannot set managed keys or `credentials`).";
            };
          };
        }
      );
    };

    search.languages = lib.mkOption {
      type = lib.types.nullOr (lib.types.listOf lib.types.nonEmptyStr);
      default = null;
      example = [
        "de-DE"
        "en-US"
      ];
      description = "Optional list of BCP-47 full-text search languages (`Search.supportedLanguages`).";
    };

    settings = lib.mkOption {
      type = lib.types.attrsOf (lib.types.nullOr lib.types.attrs);
      default = { };
      example = lib.literalExpression ''
        {
          SpamSettings.scoreReject = 10.0;
          MtaSts.mode = "testing";
          DnsResolver = null;
        }
      '';
      description = ''
        Raw Stalwart singleton `update` overrides keyed by Stalwart object name
        (e.g. `SpamSettings`, `Security`, `DnsResolver`), merged over nstdl
        defaults (`@type`-variant switches replace cleanly). Set an object to
        `null` to omit its default update.
      '';
    };

    extraPlan = lib.mkOption {
      type = lib.types.listOf lib.types.attrs;
      default = [ ];
      example = lib.literalExpression ''
        [
          {
            "@type" = "update";
            object = "Queue";
            value.maxAttempts = 10;
          }
        ]
      '';
      description = ''
        Additional raw Stalwart NDJSON plan entries appended untouched after
        managed upserts (intended for non-User/Group/Domain objects such as
        `DataBackup`, `Directory`, `OidcProvider`, or `Resource` accounts).
      '';
    };

    discoveryHostnames = lib.mkOption {
      type = lib.types.listOf lib.types.str;
      readOnly = true;
      default = discoveryHostnames;
      description = "Derived `mta-sts`, `autoconfig`, `autodiscover`, and `ua-auto-config` hostnames for all declared domains, for reverse-proxy `serverAliases`.";
    };
  };

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = config.virtualisation.oci-containers.backend == "podman";
        message = "services.nstdl.stalwart requires virtualisation.oci-containers.backend = \"podman\".";
      }
      {
        assertion = !(lib.elem cfg.httpPort mailPorts);
        message = "services.nstdl.stalwart.httpPort (${toString cfg.httpPort}) must not collide with mail ports (25, 465, 993, 4190).";
      }
      {
        assertion = isValidStateDir cfg.stateDir;
        message = "services.nstdl.stalwart.stateDir ('${cfg.stateDir}') must be a normalized absolute path without trailing '/', '.', '..', whitespace, ':', or overlap with ${provisionStateDir}.";
      }
      {
        assertion = domainNames != [ ];
        message = "services.nstdl.stalwart.domains must declare at least one mail domain.";
      }
      {
        assertion = badDomains == [ ];
        message = "services.nstdl.stalwart.domains must use canonical lowercase hostnames; invalid: ${lib.concatStringsSep ", " badDomains}.";
      }
      {
        assertion = cfg.primaryDomain != null && cfg.domains ? ${cfg.primaryDomain};
        message = "services.nstdl.stalwart.primaryDomain must be set to a domain declared in services.nstdl.stalwart.domains.";
      }
      {
        assertion =
          cfg.primaryDomain == null
          || !(cfg.domains ? ${cfg.primaryDomain})
          || cfg.domains.${cfg.primaryDomain}.enable;
        message = "services.nstdl.stalwart.domains.${toString cfg.primaryDomain}.enable cannot be false on primaryDomain.";
      }
      {
        assertion = cfg.hostname != null && cfg.hostname == lib.toLower cfg.hostname && isValidHostname cfg.hostname;
        message = "services.nstdl.stalwart.hostname must be a canonical lowercase hostname.";
      }
      {
        assertion = badEmails == [ ];
        message = "services.nstdl.stalwart users, groups, and aliases must be canonical lowercase 'local@domain' addresses; invalid: ${lib.concatStringsSep ", " badEmails}.";
      }
      {
        assertion = unknownEmailDomains == [ ];
        message = "services.nstdl.stalwart users, groups, and aliases reference undeclared domain(s): ${lib.concatStringsSep ", " unknownEmailDomains}.";
      }
      {
        assertion = unknownUserGroups == [ ];
        message = "services.nstdl.stalwart users reference undeclared group(s): ${lib.concatStringsSep ", " unknownUserGroups}.";
      }
      {
        assertion = provisionEmail == null || !(lib.elem provisionEmail allDeclaredEmails);
        message = "services.nstdl.stalwart reserves '${toString provisionEmail}' for declarative provisioning.";
      }
      {
        assertion = duplicateEmails == [ ];
        message = "services.nstdl.stalwart has duplicate email/alias address(es): ${lib.concatStringsSep ", " duplicateEmails}.";
      }
      {
        assertion =
          cfg.dns.provider != null
          || (
            cfg.dns.description == null
            && cfg.dns.environmentFile == null
            && cfg.dns.secretEnvVars == { }
            && cfg.dns.extraConfig == { }
          );
        message = "services.nstdl.stalwart.dns.{description,environmentFile,secretEnvVars,extraConfig} require services.nstdl.stalwart.dns.provider.";
      }
      {
        assertion = badDnsSecretEnvVars == [ ];
        message = "services.nstdl.stalwart.dns.secretEnvVars values must be valid POSIX environment variable names; invalid: ${lib.concatStringsSep ", " badDnsSecretEnvVars}.";
      }
      {
        assertion = badDnsExtraKeys == [ ];
        message = "services.nstdl.stalwart.dns.extraConfig cannot set managed key(s): ${lib.concatStringsSep ", " badDnsExtraKeys}.";
      }
      {
        assertion = badAcmeExtraKeys == [ ];
        message = "services.nstdl.stalwart.acme.extraConfig cannot set managed key(s): ${lib.concatStringsSep ", " badAcmeExtraKeys}.";
      }
      {
        assertion = cfg.dns.provider != null || lib.all (d: !d.automaticDns) (lib.attrValues cfg.domains);
        message = "services.nstdl.stalwart.domains.<name>.automaticDns requires services.nstdl.stalwart.dns.provider.";
      }
      {
        assertion = cfg.acme.enable || lib.all (d: !d.automaticTls) (lib.attrValues cfg.domains);
        message = "services.nstdl.stalwart.domains.<name>.automaticTls requires services.nstdl.stalwart.acme.enable.";
      }
      {
        assertion =
          !(lib.elem cfg.acme.challenge dnsAcmeChallenges)
          || lib.all (d: !d.automaticTls || d.automaticDns) (lib.attrValues cfg.domains);
        message = "services.nstdl.stalwart.domains.<name>.automaticTls with '${cfg.acme.challenge}' requires automaticDns = true on that domain.";
      }
      {
        assertion = lib.all (d: !d.publishCaa || d.automaticDns) (lib.attrValues cfg.domains);
        message = "services.nstdl.stalwart.domains.<name>.publishCaa requires automaticDns = true on that domain.";
      }
      {
        assertion = lib.all (u: u.managePassword || u.passwordFile == null) (lib.attrValues cfg.users);
        message = "services.nstdl.stalwart.users.<email>.managePassword = false cannot be combined with passwordFile.";
      }
      {
        assertion =
          cfg.search.languages == null
          || (
            !(cfg.settings ? Search && cfg.settings.Search == null)
            && !(cfg.settings ? Search && cfg.settings.Search ? supportedLanguages)
          );
        message = "services.nstdl.stalwart.search.languages cannot be combined with settings.Search = null or settings.Search.supportedLanguages.";
      }
      {
        assertion = forbiddenSettingsKeys == [ ];
        message = "services.nstdl.stalwart.settings cannot target managed object(s): ${lib.concatStringsSep ", " forbiddenSettingsKeys}.";
      }
      {
        assertion = !(systemSettingsOverride ? defaultHostname || systemSettingsOverride ? defaultDomainId);
        message = "services.nstdl.stalwart.settings.SystemSettings cannot override defaultHostname or defaultDomainId (use services.nstdl.stalwart.hostname / primaryDomain).";
      }
      {
        assertion = badDomainExtraKeys == [ ];
        message = "services.nstdl.stalwart.domains.<name>.extraConfig cannot set managed key(s): ${lib.concatStringsSep ", " badDomainExtraKeys}.";
      }
      {
        assertion = badGroupExtraKeys == [ ];
        message = "services.nstdl.stalwart.groups.<email>.extraConfig cannot set managed key(s): ${lib.concatStringsSep ", " badGroupExtraKeys}.";
      }
      {
        assertion = badUserExtraKeys == [ ];
        message = "services.nstdl.stalwart.users.<email>.extraConfig cannot set managed key(s): ${lib.concatStringsSep ", " badUserExtraKeys}.";
      }
    ];

    environment.systemPackages = [ pkgs.stalwart-cli ];

    networking.firewall.allowedTCPPorts = lib.mkIf cfg.openFirewall mailPorts;

    users.users.stalwart = {
      isSystemUser = true;
      group = "stalwart";
      uid = stalwartUid;
    };
    users.groups.stalwart.gid = stalwartGid;

    systemd.tmpfiles.rules = [
      "d ${cfg.stateDir} 0750 stalwart stalwart - -"
    ];

    virtualisation.oci-containers = {
      backend = lib.mkDefault "podman";

      containers.stalwart = {
        image = cfg.image;

        extraOptions = [
          "--network=host"
        ];

        # Keep built-in default roles matching a fresh install across Stalwart
        # upgrades; upstream's warning only applies to hand-removing permissions
        # instead of using `disabledPermissions` or a custom Role.
        environment.STALWART_UPDATE_ROLE_PERMISSIONS = "true";

        environmentFiles = effectiveEnvironmentFiles;

        volumes = [
          "${configDir}:/etc/stalwart:ro"
          "${cfg.stateDir}:/var/lib/stalwart"
        ];
      };
    };

    systemd.services.podman-stalwart = {
      restartTriggers = ageEnvTriggers;
      serviceConfig.ExecStartPre = lib.mkAfter [ (lib.getExe bootstrapScript) ];
    };

    systemd.services.stalwart-provision = {
      description = "Apply declarative Stalwart configuration";
      after = [ "podman-stalwart.service" ];
      requires = [ "podman-stalwart.service" ];
      wantedBy = [
        "multi-user.target"
        "podman-stalwart.service"
      ];
      restartTriggers = [
        specFile
        nstdlStalwart
      ]
      ++ agePasswordTriggers;

      environment.XDG_CACHE_HOME = "/run/stalwart-provision";

      serviceConfig = {
        Type = "oneshot";
        RemainAfterExit = true;
        TimeoutStartSec = "5min";
        DynamicUser = true;
        RuntimeDirectory = "stalwart-provision";
        IPAddressAllow = "localhost";
        IPAddressDeny = "any";
        LoadCredential = [
          "provision-password:${provisionPasswordFile}"
        ]
        ++ userCredentials;
        ExecStart = "${lib.getExe nstdlStalwart} provision --spec ${specFile} --url http://127.0.0.1:${toString cfg.httpPort}";
      };
    };

    services.nstdl.systemd.services.stalwart-provision.sandbox = {
      enable = true;
      extend.RestrictAddressFamilies = [
        "AF_INET"
        "AF_INET6"
      ];
    };
  };
}
