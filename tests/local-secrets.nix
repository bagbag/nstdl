{ pkgs, module }:

let
  switchTo = name: "/run/booted-system/specialisation/${name}/bin/switch-to-configuration test";
in
pkgs.testers.runNixOSTest {
  name = "nstdl-local-secrets";

  requiredFeatures.kvm = pkgs.lib.mkForce false;

  nodes.machine =
    { config, lib, ... }:
    {
      imports = [ module ];

      users.users.reader-a = {
        isSystemUser = true;
        group = "reader-a";
      };
      users.groups.reader-a = { };

      users.users.reader-b = {
        isSystemUser = true;
        group = "reader-b";
      };
      users.groups.reader-b = { };

      nstdl.secrets.local = {
        fixed = {
          format = "hex";
          bytes = 32;
        };
        shared = {
          format = "alphanumeric";
          length = 24;
          owner = "reader-a";
          users = [ "reader-b" ];
          rotate = true;
          restartServices = [
            "secret-watcher.service"
            "stopped-watcher.service"
          ];
        };
      };

      # Active consumer that copies the secret hash to a marker file on each start.
      systemd.services.secret-watcher = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          LoadCredential = [ "shared:${config.nstdl.secrets.local.shared.path}" ];
          ExecStart = pkgs.writeShellScript "watch-secret" ''
            ${pkgs.coreutils}/bin/sha256sum "$CREDENTIALS_DIRECTORY/shared" | ${pkgs.coreutils}/bin/cut -d' ' -f1 > /run/watched-hash
          '';
        };
      };

      # Deliberately not enabled/started: try-restart on rotation must not start it.
      systemd.services.stopped-watcher = {
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
          ExecStart = "${pkgs.coreutils}/bin/touch /run/stopped-watcher-ran";
        };
      };

      specialisation = {
        # Adds a brand-new local secret and a brand-new consumer service in the
        # same live switch: activationScripts must create the file before
        # systemd starts the new service.
        added.configuration =
          { config, ... }:
          {
            nstdl.secrets.local.live-added = {
              format = "base64url";
              bytes = 24;
            };
            systemd.services.live-consumer = {
              wantedBy = [ "multi-user.target" ];
              serviceConfig = {
                Type = "oneshot";
                RemainAfterExit = true;
                LoadCredential = [ "added:${config.nstdl.secrets.local.live-added.path}" ];
                ExecStart = pkgs.writeShellScript "consume-added" ''
                  test -s "$CREDENTIALS_DIRECTORY/added"
                  ${pkgs.coreutils}/bin/touch /run/live-consumer-ok
                '';
              };
            };
          };

        # Changes the declared length of `shared`: sync must not silently
        # overwrite it; status must flag it out of sync.
        resized.configuration.nstdl.secrets.local.shared.length = lib.mkForce 32;
      };
    };

  testScript = ''
    machine.wait_for_unit("multi-user.target")
    machine.wait_for_unit("secret-watcher.service")

    # Directory is traversable without listing; files have exact permissions and no newline.
    machine.succeed("[ $(stat -c %a /var/lib/nstdl-secrets) = 711 ]")
    machine.succeed("[ $(stat -c %a /var/lib/nstdl-secrets/fixed) = 400 ]")
    machine.succeed("[ $(stat -c %a /var/lib/nstdl-secrets/shared) = 440 ]")
    machine.succeed("[ $(wc -c < /var/lib/nstdl-secrets/fixed) = 64 ]")
    machine.succeed("[ $(wc -c < /var/lib/nstdl-secrets/shared) = 24 ]")

    # Both owner and group-granted user can read `shared`, neither can list the directory.
    machine.succeed("su -s /bin/sh reader-a -c 'test -r /var/lib/nstdl-secrets/shared'")
    machine.succeed("su -s /bin/sh reader-b -c 'test -r /var/lib/nstdl-secrets/shared'")
    machine.fail("su -s /bin/sh reader-b -c 'ls /var/lib/nstdl-secrets'")
    machine.fail("su -s /bin/sh reader-b -c 'test -r /var/lib/nstdl-secrets/fixed'")

    # Status reports healthy, never prints secret values, and fails cleanly without root.
    machine.succeed("nstdl secret status --check")
    machine.fail("nstdl secret status | grep -qF \"$(cat /var/lib/nstdl-secrets/fixed)\"")
    machine.succeed("su -s /bin/sh reader-b -c 'nstdl secret status 2>&1; test $? -eq 1' | grep -q 'permission denied'")
    machine.fail("su -s /bin/sh reader-b -c 'nstdl secret status 2>&1' | grep -q 'Traceback'")

    # Permission drift is flagged by status and converged by restarting the sync unit without overwriting the value.
    before_perm_fixed = machine.succeed("cat /var/lib/nstdl-secrets/fixed")
    machine.succeed("chmod 0644 /var/lib/nstdl-secrets/fixed")
    machine.fail("nstdl secret status --check")
    machine.succeed("nstdl secret status | grep -Eq 'fixed[[:space:]]+permissions out of sync: restart nstdl-local-secrets\\.service'")
    machine.succeed("systemctl restart nstdl-local-secrets.service")
    machine.succeed("[ $(stat -c %a /var/lib/nstdl-secrets/fixed) = 400 ]")
    assert machine.succeed("cat /var/lib/nstdl-secrets/fixed") == before_perm_fixed
    machine.succeed("nstdl secret status --check")

    # Non-rotatable secret refuses rotation.
    before_fixed = machine.succeed("cat /var/lib/nstdl-secrets/fixed")
    machine.fail("nstdl secret rotate --yes fixed")
    assert machine.succeed("cat /var/lib/nstdl-secrets/fixed") == before_fixed

    # Rotating `shared` replaces it, restarts the active watcher, and leaves the stopped watcher down.
    before_hash = machine.succeed("cat /run/watched-hash").strip()
    machine.succeed("nstdl secret rotate --yes shared")
    after_hash = machine.succeed("cat /run/watched-hash").strip()
    assert after_hash != before_hash
    machine.fail("test -e /run/stopped-watcher-ran")

    # Live switch adding a new secret + consumer starts cleanly with no race.
    machine.succeed("${switchTo "added"}")
    machine.wait_for_unit("live-consumer.service")
    machine.succeed("test -e /run/live-consumer-ok")

    # Resizing an existing secret does not overwrite it on switch; status reports drift.
    before_shared = machine.succeed("cat /var/lib/nstdl-secrets/shared")
    machine.succeed("${switchTo "resized"}")
    assert machine.succeed("cat /var/lib/nstdl-secrets/shared") == before_shared
    machine.fail("nstdl secret status --check")
    machine.succeed("nstdl secret status | grep -Eq 'shared[[:space:]]+out of sync: run rotate'")
    machine.succeed("nstdl secret rotate --yes shared")
    machine.succeed("[ $(wc -c < /var/lib/nstdl-secrets/shared) = 32 ]")
    # `live-added` is now an orphan after switching away from `added`.
    machine.succeed("nstdl secret status | grep -Eq 'live-added[[:space:]]+orphan'")
    machine.succeed("rm /var/lib/nstdl-secrets/live-added")
    machine.succeed("nstdl secret status --check")
  '';
}
