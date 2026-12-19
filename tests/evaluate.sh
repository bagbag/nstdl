#!/usr/bin/env bash
set -euo pipefail

repo_dir="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
fixture="path:${repo_dir}/tests/fixture-flake"
# Lix 2.95.2 rebuilds string context wrongly on eval-cache hits ("store path … has a name longer than
# 211 characters"), so reruns against an unchanged tree fail; edits change the fingerprint anyway.
override=(--override-input nstdl "path:${repo_dir}" --no-write-lock-file --no-eval-cache)

nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-server.config.system.build.toplevel.drvPath"
direct_host_name="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-direct.config.networking.hostName")"
[[ "${direct_host_name}" == "test-direct" ]]
server_allow_users="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-server.config.services.openssh.settings.AllowUsers")"
server_ssh_host_keys="$(nix eval "${override[@]}" --json --apply 'keys: map (k: k.type) keys' "${fixture}#nixosConfigurations.test-server.config.services.openssh.hostKeys")"
server_root_keys="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-server.config.users.users.root.openssh.authorizedKeys.keys")"
server_kernel="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-server.config.boot.kernelPackages.kernel.version")"
server_default_kernel="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-server.pkgs.linuxPackages.kernel.version")"
server_systemd_boot="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-server.config.boot.loader.systemd-boot.enable")"
server_boot_counting="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-server.config.boot.loader.systemd-boot.bootCounting.enable")"
server_build_log_retention="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-server.config.nix.buildLogRetention")"
server_efi_mutation="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-server.config.boot.loader.efi.canTouchEfiVariables")"
server_zram="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-server.config.zramSwap.enable")"
server_firmware="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-server.config.hardware.enableRedistributableFirmware")"
nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-server.config.security.sudo.extraRules"
qemu_guest_enabled="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-server.config.services.qemuGuest.enable")"
[[ "${server_allow_users}" == *'"admin"'* && "${server_allow_users}" == *'"root"'* && "${server_allow_users}" == *'"deploy"'* ]]
[[ "${server_ssh_host_keys}" == '["mldsa44-ed25519","ed25519"]' ]]
[[ "${server_root_keys}" == *"alice"* ]]
[[ "${server_kernel}" == "${server_default_kernel}" && "${server_systemd_boot}" == "true" && "${server_boot_counting}" == "true" && "${server_build_log_retention}" == "30d" && "${server_efi_mutation}" == "true" && "${server_zram}" == "true" && "${server_firmware}" == "false" ]]
deploy_target="$(nix eval "${override[@]}" --raw "${fixture}#deploy.nodes.test-server.hostname")"
deploy_user="$(nix eval "${override[@]}" --raw "${fixture}#deploy.nodes.test-server.sshUser")"
network_addresses="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-server.config.systemd.network.networks.10-nstdl.networkConfig.Address")"
[[ "${deploy_target}" == "test-server.example" && "${deploy_user}" == "admin" && "${network_addresses}" == '["192.0.2.10/24"]' ]]
nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-root-only.config.system.build.toplevel.drvPath"
root_only_allow_users="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-root-only.config.services.openssh.settings.AllowUsers")"
root_only_keys="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-root-only.config.users.users.root.openssh.authorizedKeys.keys")"
root_only_firmware="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-root-only.config.hardware.enableRedistributableFirmware")"
[[ "${root_only_allow_users}" == '["root"]' && "${root_only_keys}" == *"tester"* && "${root_only_firmware}" == "true" ]]

root_ssh_bypass_output="$(mktemp)"
if nix eval --impure --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
  (flake.inputs.nixpkgs.lib.nixosSystem {
    system = \"x86_64-linux\";
    modules = [
      (import "${repo_dir}/modules/nixos/profiles/accounts.nix")
      {
        nstdl.accounts = {
          role = \"server\";
          extraSshUsers = [ \"root\" ];
        };
        boot.loader.grub = {
          enable = true;
          devices = [ \"nodev\" ];
        };
        fileSystems.\"/\" = {
          device = \"/dev/null\";
          fsType = \"ext4\";
        };
        system.stateVersion = \"25.11\";
      }
    ];
  }).config.system.build.toplevel.drvPath
" >"${root_ssh_bypass_output}" 2>&1; then
  echo "root SSH bypass must be rejected" >&2
  rm -f "${root_ssh_bypass_output}"
  exit 1
fi
if ! rg -q "root SSH access requires accounts.root.enable" "${root_ssh_bypass_output}"; then
  echo "root SSH bypass failure must identify the break-glass requirement" >&2
  rm -f "${root_ssh_bypass_output}"
  exit 1
fi
rm -f "${root_ssh_bypass_output}"

nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-workstation.config.system.build.toplevel.drvPath"
vmware_guest_enabled="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.virtualisation.vmware.guest.enable")"
workstation_ssh_enabled="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.services.openssh.enable")"
workstation_ssh_password_auth="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.services.openssh.settings.PasswordAuthentication")"
workstation_podman_enabled="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.virtualisation.podman.enable")"
workstation_podman_auto_prune="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.virtualisation.podman.autoPrune.enable")"
workstation_podman_registries_settings="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.virtualisation.containers.registries.settings")"
workstation_podman_shortnames="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.virtualisation.containers.shortnames.enable")"
workstation_podman_policy="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.virtualisation.containers.policy")"
workstation_nh_enabled="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.programs.nh.enable")"
workstation_nh_clean_enabled="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.programs.nh.clean.enable")"
workstation_nh_clean_args="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-workstation.config.programs.nh.clean.extraArgs")"
workstation_gc_automatic="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.nix.gc.automatic")"
workstation_optimise_automatic="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.nix.optimise.automatic")"
workstation_trusted_users="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.nix.settings.trusted-users")"
workstation_console_mode="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-workstation.config.boot.loader.systemd-boot.consoleMode")"
workstation_boot_limit="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.boot.loader.systemd-boot.configurationLimit")"
workstation_tmp_huge_pages="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-workstation.config.boot.tmp.tmpfsHugeMemoryPages")"
workstation_xkb_layout="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-workstation.config.services.xserver.xkb.layout")"
workstation_xkb_variant="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-workstation.config.services.xserver.xkb.variant")"
workstation_locale_format="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-workstation.config.i18n.extraLocaleSettings.LC_TIME")"
workstation_ozone="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-workstation.config.home-manager.users.tester.home.sessionVariables.NIXOS_OZONE_WL")"
workstation_intel_pstate="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.boot.kernelParams")"
workstation_va_driver="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-workstation.config.environment.sessionVariables.LIBVA_DRIVER_NAME")"
workstation_auto_cpufreq="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.services.auto-cpufreq.enable")"
workstation_thermald="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.services.thermald.enable")"
workstation_power_profiles="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.services.power-profiles-daemon.enable")"
workstation_intel_microcode="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.hardware.cpu.intel.updateMicrocode")"
workstation_qui_enabled="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.services.qui.enable")"
workstation_qui_secret="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-workstation.config.services.qui.secretFile")"
workstation_qui_rotate="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.nstdl.secrets.local.qui-session-secret.rotate")"
workstation_home_packages="$(nix eval "${override[@]}" --json --apply 'packages: builtins.map (package: package.name) packages' "${fixture}#nixosConfigurations.test-workstation.config.home-manager.users.tester.home.packages")"
workstation_home_packages_unique="$(nix eval "${override[@]}" --json --apply 'packages: let names = builtins.map (package: package.name) packages; in builtins.all (name: builtins.length (builtins.filter (candidate: candidate == name) names) == 1) names' "${fixture}#nixosConfigurations.test-workstation.config.home-manager.users.tester.home.packages")"
workstation_ghostty_settings="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.home-manager.users.tester.programs.ghostty.settings")"
developer_home_packages="$(nix eval "${override[@]}" --json --apply 'packages: builtins.map (package: package.name) packages' "${fixture}#nixosConfigurations.test-workstation.config.home-manager.users.alice.home.packages")"
developer_fzf_nushell_integration="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.home-manager.users.alice.programs.fzf.enableNushellIntegration")"
workstation_system_packages="$(nix eval "${override[@]}" --json --apply 'packages: builtins.map (package: package.name) packages' "${fixture}#nixosConfigurations.test-workstation.config.environment.systemPackages")"
nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.nix.settings.substituters"
nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.nix.gc.automatic"
nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.programs.firefox.enable"
nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.programs.thunderbird.enable"
nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-workstation.config.home-manager.users.tester.services.flatpak.update.auto"
[[ "${qemu_guest_enabled}" == "true" && "${vmware_guest_enabled}" == "true" && "${workstation_ssh_enabled}" == "true" && "${workstation_ssh_password_auth}" == "false" && "${workstation_podman_enabled}" == "true" && "${workstation_podman_auto_prune}" == "true" && "${workstation_podman_registries_settings}" == '{}' && "${workstation_podman_shortnames}" == "true" && "${workstation_podman_policy}" == *'"default":[{"type":"reject"}]'* && "${workstation_podman_policy}" == *'"docker.io":[{"type":"insecureAcceptAnything"}]'* && "${workstation_podman_policy}" == *'"quay.io":[{"type":"insecureAcceptAnything"}]'* && "${workstation_podman_policy}" == *'"docker-daemon":{"":['* && "${workstation_nh_enabled}" == "true" && "${workstation_nh_clean_enabled}" == "true" && "${workstation_nh_clean_args}" == "--keep 5 --keep-since 14d --optimise" && "${workstation_gc_automatic}" == "false" && "${workstation_optimise_automatic}" == "false" && "${workstation_trusted_users}" == *'"tester"'* ]]
[[ "${workstation_console_mode}" == "max" && "${workstation_boot_limit}" == "10" && "${workstation_tmp_huge_pages}" == "within_size" && "${workstation_xkb_layout}" == "de" && "${workstation_xkb_variant}" == "nodeadkeys" && "${workstation_locale_format}" == "de_DE.UTF-8" && "${workstation_ozone}" == "1" ]]
[[ "${workstation_intel_pstate}" == *'"intel_pstate=active"'* && "${workstation_va_driver}" == "iHD" && "${workstation_auto_cpufreq}" == "true" && "${workstation_thermald}" == "true" && "${workstation_power_profiles}" == "false" && "${workstation_intel_microcode}" == "false" ]]
[[ "${workstation_qui_enabled}" == "true" && "${workstation_qui_secret}" == "/var/lib/nstdl-secrets/qui-session-secret" && "${workstation_qui_rotate}" == "false" ]]
[[ "${workstation_ghostty_settings}" == *'"background-blur":[false]'* && "${workstation_ghostty_settings}" == *'"background-opacity":[0.9]'* && "${workstation_ghostty_settings}" == *'"scrollback-limit":[10000000]'* && "${workstation_ghostty_settings}" == *'"unfocused-split-opacity":[0.9]'* && "${workstation_ghostty_settings}" == *'"window-vsync":[true]'* ]]
[[ "${workstation_home_packages_unique}" == "true" ]]
[[ "${developer_fzf_nushell_integration}" == "true" ]]
[[ "${workstation_home_packages}" == *'signal-desktop-'* ]]
[[ "${workstation_home_packages}" == *'7zz-'* && "${workstation_home_packages}" == *'bc-'* && "${workstation_home_packages}" == *'e2fsprogs-'* && "${workstation_home_packages}" == *'openssl-'* && "${workstation_home_packages}" == *'unzip-'* && "${workstation_home_packages}" == *'codex-'* && "${workstation_home_packages}" == *'claude-code-'* && "${workstation_home_packages}" == *'dbeaver-bin-'* && "${workstation_home_packages}" == *'typst-'* && "${workstation_home_packages}" == *'pandoc-'* && "${workstation_home_packages}" == *'imagemagick-'* && "${workstation_home_packages}" == *'pdfcpu-'* && "${workstation_home_packages}" != *'agenix-'* && "${workstation_home_packages}" != *'sysprof-'* && "${developer_home_packages}" != *'dbeaver-bin-'* ]]
[[ "${workstation_system_packages}" == *'devenv-'* && "${workstation_system_packages}" == *'nodejs-'* && "${workstation_system_packages}" == *'oxlint-'* && "${workstation_system_packages}" != *'typst-'* && "${workstation_system_packages}" != *'pandoc-'* ]]
nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-postgresql.config.services.postgresql.ensureDatabases"
nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-postgresql.config.services.postgresql.ensureUsers"
postgresql_backup_timer="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-postgresql.config.systemd.timers.nstdl-postgresql-backup.timerConfig")"
postgresql_backup_script="$(nix eval "${override[@]}" --apply 'builtins.unsafeDiscardStringContext' --raw "${fixture}#nixosConfigurations.test-postgresql.config.systemd.services.nstdl-postgresql-backup.script")"
postgresql_backup_user="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-postgresql.config.systemd.services.nstdl-postgresql-backup.serviceConfig.User")"
postgresql_backup_after="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-postgresql.config.systemd.services.nstdl-postgresql-backup.after")"
postgresql_backup_location="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-postgresql.config.systemd.tmpfiles.settings.nstdl-postgresql-backup")"
postgresql_restore_command="$(nix eval "${override[@]}" --json --apply 'commands: commands.postgresql.restore.description' "${fixture}#nixosConfigurations.test-postgresql.config.nstdl.commands")"
postgresql_system_packages="$(nix eval "${override[@]}" --json --apply 'packages: builtins.map (package: package.name) packages' "${fixture}#nixosConfigurations.test-postgresql.config.environment.systemPackages")"
postgresql_reconcile_script="$(nix eval "${override[@]}" --apply 'builtins.unsafeDiscardStringContext' --raw "${fixture}#nixosConfigurations.test-postgresql.config.systemd.services.nstdl-postgresql-reconcile.script")"
postgresql_reconcile_credentials="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-postgresql.config.systemd.services.nstdl-postgresql-reconcile.serviceConfig.LoadCredential")"
postgresql_reconcile_wanted_by="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-postgresql.config.systemd.services.nstdl-postgresql-reconcile.wantedBy")"
[[ "${postgresql_reconcile_script}" == *"GRANT \"app_readers\" TO \"app\""* && "${postgresql_reconcile_script}" == *"CREATE EXTENSION IF NOT EXISTS \"pgcrypto\""* ]]
[[ "${postgresql_reconcile_credentials}" == *"postgresql-role-app:/run/agenix/app-db-password"* && "${postgresql_reconcile_script}" == *"/bin/nstdl-postgresql set-password app \"\$CREDENTIALS_DIRECTORY/postgresql-role-app\""* ]]
[[ "${postgresql_reconcile_wanted_by}" == *"multi-user.target"* && "${postgresql_backup_after}" == *"postgresql-setup.service"* ]]

# Extension updates run with every server start, also where nstdl manages no
# roles or databases (as on a host whose application provisions its own).
postgresql_setup_script="$(nix eval "${override[@]}" --apply 'builtins.unsafeDiscardStringContext' --raw "${fixture}#nixosConfigurations.test-postgresql.config.systemd.services.postgresql-setup.script")"
[[ "${postgresql_setup_script}" == *"/bin/nstdl-postgresql update-extensions"* ]]
unmanaged_postgresql="$(nix eval --impure --json --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
    config = (flake.inputs.nixpkgs.lib.nixosSystem {
      system = \"x86_64-linux\";
      modules = [
        (import ${repo_dir}/modules/nixos/features/postgresql.nix)
        {
          services.postgresql.enable = true;
          system.stateVersion = \"25.11\";
        }
      ];
    }).config;
  in
  {
    updates = builtins.match \".*/bin/nstdl-postgresql update-extensions.*\" (builtins.unsafeDiscardStringContext config.systemd.services.postgresql-setup.script) != null;
    reconcile = config.systemd.services ? nstdl-postgresql-reconcile;
  }
")"
[[ "${unmanaged_postgresql}" == '{"reconcile":false,"updates":true}' ]]

# Every host gets `pkgs.unstable` for its own system, with its nixpkgs config.
[[ "$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-server.pkgs.unstable.stdenv.hostPlatform.system")" == "x86_64-linux" ]]
[[ "$(nix eval "${override[@]}" --raw "${fixture}#darwinConfigurations.test-darwin.pkgs.unstable.stdenv.hostPlatform.system")" == "aarch64-darwin" ]]
[[ "$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-server.pkgs.unstable.config.allowUnfree")" == "true" ]]
[[ "${postgresql_backup_timer}" == *'"OnCalendar":"hourly"'* && "${postgresql_backup_timer}" == *'"Persistent":true'* ]]
[[ "${postgresql_backup_script}" == *"/bin/nstdl-postgresql backup --location /var/backup/postgresql --keep-daily 3 --keep-weekly 2 --keep-monthly 1 --exclude app_staging"* ]]
[[ "${postgresql_backup_user}" == "postgres" && "${postgresql_backup_after}" == *"postgresql-setup.service"* ]]
[[ "${postgresql_backup_location}" == *'"/var/backup/postgresql":{"d":{'*'"group":"postgres","mode":"0700"'*'"user":"postgres"'* ]]
[[ "${postgresql_restore_command}" == *"restore the roles and every database"* && "${postgresql_system_packages}" == *'"nstdl"'* ]]
nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-secrets.config.age.rekey.hostPubkey"
nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-secrets.config.age.rekey.extraEncryptionPubkeys"
master_identity_count="$(nix eval "${override[@]}" --raw --apply 'identities: builtins.toString (builtins.length identities)' "${fixture}#nixosConfigurations.test-secrets.config.age.rekey.masterIdentities")"
[[ "${master_identity_count}" == "2" ]]
nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-secrets.config.age.rekey.localStorageDir"
password_hash_file="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-secrets.config.users.users.admin.hashedPasswordFile")"
agenix_password_hash_file="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-secrets.config.age.secrets.database-password.path")"
[[ "${password_hash_file}" == "${agenix_password_hash_file}" ]]
database_secret_group="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-secrets.config.age.secrets.database-password.group")"
secret_acl_group="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-secrets.config.users.groups.${database_secret_group}.members")"
secret_acl_mode="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-secrets.config.age.secrets.database-password.mode")"
[[ "${secret_acl_group}" == '["postgres"]' && "${secret_acl_mode}" == "0440" ]]
hyphenated_secret_group="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-secrets.config.age.secrets.db-prod.group")"
dotted_secret_group="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-secrets.config.age.secrets.\"db.prod\".group")"
hyphenated_secret_members="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-secrets.config.users.groups.${hyphenated_secret_group}.members")"
dotted_secret_members="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-secrets.config.users.groups.${dotted_secret_group}.members")"
[[ "${hyphenated_secret_group}" != "${dotted_secret_group}" && "${hyphenated_secret_members}" == '["nobody"]' && "${dotted_secret_members}" == '["postgres"]' ]]
nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-storage.config.system.build.toplevel.drvPath"
storage_luks_enabled="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-storage.config.disko.devices.disk.main.content.partitions.main.content.settings.allowDiscards")"
storage_esp_size="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-storage.config.disko.devices.disk.main.content.partitions.esp.size")"
storage_subvolumes="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-storage.config.disko.devices.disk.main.content.partitions.main.content.content.subvolumes")"
storage_snapshots="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-storage.config.services.btrbk.instances.nstdl.settings.snapshot_preserve")"
storage_calendar="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-storage.config.services.btrbk.instances.nstdl.onCalendar")"
storage_scrub="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-storage.config.services.btrfs.autoScrub.interval")"
nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-storage-plain.config.system.build.toplevel.drvPath"
plain_storage_type="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-storage-plain.config.disko.devices.disk.main.content.partitions.main.content.type")"
plain_storage_snapshots="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-storage-plain.config.services.btrbk.instances")"
plain_storage_scrub="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-storage-plain.config.services.btrfs.autoScrub.interval")"
[[ "${storage_luks_enabled}" == "true" && "${storage_esp_size}" == "1G" && "${storage_subvolumes}" == *'"/@root"'* && "${storage_subvolumes}" == *'"/@home"'* && "${storage_subvolumes}" == *'"/@nix"'* && "${storage_subvolumes}" == *'"/@var"'* && "${storage_subvolumes}" == *'"/@snapshots"'* && "${storage_snapshots}" == "72h 14d 4w" && "${storage_calendar}" == "hourly" && "${storage_scrub}" == "monthly" && "${plain_storage_type}" == "btrfs" && "${plain_storage_snapshots}" == "{}" && "${plain_storage_scrub}" == "monthly" ]]

check_invalid_host() {
  local expected_error="$1"
  local expression="$2"
  local invalid_host_output
  invalid_host_output="$(mktemp)"
  if nix eval --impure --expr "${expression}" >"${invalid_host_output}" 2>&1; then
    echo "invalid host must be rejected" >&2
    rm -f "${invalid_host_output}"
    exit 1
  fi
  if ! rg -q "${expected_error}" "${invalid_host_output}"; then
    echo "invalid host must identify its rejected configuration" >&2
    rm -f "${invalid_host_output}"
    exit 1
  fi
  rm -f "${invalid_host_output}"
}

check_invalid_host "nstdl standard storage is supported only for NixOS hosts" "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
    (flake.inputs.flake-parts.lib.mkFlake { inputs = flake.inputs; } {
      imports = [ flake.flakeModules.default ];
      nstdl.hosts.invalid = {
        platform = \"darwin\";
        system = \"aarch64-darwin\";
        role = \"workstation\";
        systemStateVersion = 6;
        storage = { device = \"/dev/disk0\"; encryption = \"none\"; };
      };
    }).darwinConfigurations.invalid.config.system.primaryUser
"

check_invalid_host "feature 'apple-development' is only available on darwin hosts, not nixos" "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
    (flake.inputs.flake-parts.lib.mkFlake { inputs = flake.inputs; } {
      imports = [ flake.flakeModules.default ];
      nstdl.hosts.invalid = {
        platform = \"nixos\";
        system = \"x86_64-linux\";
        role = \"server\";
        systemStateVersion = \"25.11\";
        features = [ \"apple-development\" ];
      };
    }).nixosConfigurations.invalid.config.networking.hostName
"

check_invalid_host "nstdl static networking is supported only for NixOS hosts" "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
    (flake.inputs.flake-parts.lib.mkFlake { inputs = flake.inputs; } {
      imports = [ flake.flakeModules.default ];
      nstdl.hosts.invalid = {
        platform = \"darwin\";
        system = \"aarch64-darwin\";
        role = \"workstation\";
        systemStateVersion = 6;
        network = { interface = \"en0\"; addresses = [ \"192.0.2.10/24\" ]; };
      };
    }).darwinConfigurations.invalid.config.system.primaryUser
"

check_invalid_host "must set deployment.targetHost" "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
    (flake.inputs.flake-parts.lib.mkFlake { inputs = flake.inputs; } {
      imports = [ flake.flakeModules.default ];
      nstdl.hosts.invalid = {
        platform = \"nixos\";
        system = \"x86_64-linux\";
        role = \"server\";
        systemStateVersion = \"25.11\";
        deployment.enable = true;
      };
    }).nixosConfigurations.invalid.config.system.build.toplevel.drvPath
"

check_invalid_host "must use an age or ssh-ed25519 public recipient key" "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
    pqKey = \"age1pq1\" + flake.inputs.nixpkgs.lib.concatStrings (builtins.genList (_: \"q\") 1952);
  in
    (flake.inputs.flake-parts.lib.mkFlake { inputs = flake.inputs; } {
      imports = [ flake.flakeModules.default ];
      nstdl.secrets = {
        administrators.alice.keys.main.publicKey = pqKey;
        storage = {
          mode = \"local\";
          root = /tmp/rekeyed;
        };
      };
      nstdl.hosts.invalid = {
        platform = \"nixos\";
        system = \"x86_64-linux\";
        role = \"server\";
        systemStateVersion = \"26.11\";
        features = [ \"secrets\" ];
        secrets.hostPubkey = \"ssh-mldsa44-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG3v8M9d5M9Q9Y1S0V2W3X4Y5Z6a7b8c9d0e1f2g3h4i\";
      };
    }).nixosConfigurations.invalid.config.system.build.toplevel.drvPath
"

check_invalid_host "must use an age or ssh-ed25519 public recipient key" "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
    pqKey = \"age1pq1\" + flake.inputs.nixpkgs.lib.concatStrings (builtins.genList (_: \"q\") 1952);
  in
    (flake.inputs.flake-parts.lib.mkFlake { inputs = flake.inputs; } {
      imports = [ flake.flakeModules.default ];
      nstdl.secrets = {
        administrators.alice.keys.main.publicKey = pqKey;
        storage = {
          mode = \"local\";
          root = /tmp/rekeyed;
        };
      };
      nstdl.hosts.invalid = {
        platform = \"nixos\";
        system = \"x86_64-linux\";
        role = \"server\";
        systemStateVersion = \"26.11\";
        features = [ \"secrets\" ];
        secrets.hostPubkey = \"ssh-rsa AAAAB3NzaC1yc2EAAAADAQABAAABAQDK9d5M9Q9Y1S0V2W3X4Y5Z6a7b8c9d0e1f2g3h4i\";
      };
    }).nixosConfigurations.invalid.config.system.build.toplevel.drvPath
"

check_invalid_host "cannot mix post-quantum age1pq1 recipients with classic age1 or SSH recipients" "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
    pqKey = \"age1pq1\" + flake.inputs.nixpkgs.lib.concatStrings (builtins.genList (_: \"q\") 1952);
  in
    (flake.inputs.flake-parts.lib.mkFlake { inputs = flake.inputs; } {
      imports = [ flake.flakeModules.default ];
      nstdl.secrets = {
        administrators.alice.keys.main = {
          identity = \"/tmp/pq\";
          publicKey = pqKey;
        };
        recoveryRecipients = [ \"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIPreoKvy4sUQE3UIOa5JjWqpDa2PE7DXSWWKwCcCgPcl\" ];
        storage = {
          mode = \"local\";
          root = /tmp/rekeyed;
        };
      };
      nstdl.hosts.invalid = {
        platform = \"nixos\";
        system = \"x86_64-linux\";
        role = \"server\";
        systemStateVersion = \"26.11\";
        features = [ \"secrets\" ];
        secrets.hostPubkey = \"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIG3v8M9d5M9Q9Y1S0V2W3X4Y5Z6a7b8c9d0e1f2g3h4i\";
      };
    }).nixosConfigurations.invalid.config.system.build.toplevel.drvPath
"

pq_host_identity_paths="$(nix eval --impure --json --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
    pqKey = \"age1pq1\" + flake.inputs.nixpkgs.lib.concatStrings (builtins.genList (_: \"q\") 1952);
    pqHostKey = \"age1pq1\" + flake.inputs.nixpkgs.lib.concatStrings (builtins.genList (_: \"p\") 1952);
  in
    (flake.inputs.flake-parts.lib.mkFlake { inputs = flake.inputs; } {
      imports = [ flake.flakeModules.default ];
      nstdl.secrets = {
        administrators.alice.keys.main.publicKey = pqKey;
        storage = {
          mode = \"local\";
          root = /tmp/rekeyed;
        };
      };
      nstdl.hosts.pq-ok = {
        platform = \"nixos\";
        system = \"x86_64-linux\";
        role = \"server\";
        systemStateVersion = \"26.11\";
        features = [ \"secrets\" ];
        secrets.hostPubkey = pqHostKey;
      };
    }).nixosConfigurations.pq-ok.config.age.identityPaths
")"
[[ "${pq_host_identity_paths}" == '["/etc/age/host_key"]' ]]

nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-proxmox-backup.config.system.build.toplevel.drvPath"
nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-proxmox-backup.config.systemd.services.nstdl-proxmox-backup-system.serviceConfig.LoadCredential"
nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-proxmox-backup.config.systemd.timers.nstdl-proxmox-backup-system.timerConfig"
nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-proxmox-backup.config.environment.systemPackages"

pbs_script="$(nix eval "${override[@]}" --apply 'builtins.unsafeDiscardStringContext' --raw "${fixture}#nixosConfigurations.test-proxmox-backup.config.systemd.services.nstdl-proxmox-backup-system.script")"
pbs_credentials="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-proxmox-backup.config.systemd.services.nstdl-proxmox-backup-system.serviceConfig.LoadCredential")"
pbs_after="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-proxmox-backup.config.systemd.services.nstdl-proxmox-backup-system.after")"
pbs_defaulted_script="$(nix eval "${override[@]}" --apply 'builtins.unsafeDiscardStringContext' --raw "${fixture}#nixosConfigurations.test-proxmox-backup.config.systemd.services.nstdl-proxmox-backup-defaulted.script")"
pbs_defaulted_user="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-proxmox-backup.config.systemd.services.nstdl-proxmox-backup-defaulted.serviceConfig.User")"
pbs_defaulted_group="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-proxmox-backup.config.systemd.services.nstdl-proxmox-backup-defaulted.serviceConfig.Group")"
pbs_defaulted_timer="$(nix eval "${override[@]}" --json "${fixture}#nixosConfigurations.test-proxmox-backup.config.systemd.timers.nstdl-proxmox-backup-defaulted.timerConfig")"
pbs_system_user="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-proxmox-backup.config.systemd.services.nstdl-proxmox-backup-system.serviceConfig.User")"
pbs_system_group="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-proxmox-backup.config.systemd.services.nstdl-proxmox-backup-system.serviceConfig.Group")"

[[ "${pbs_script}" == *"--keep-weekly=4"* && "${pbs_script}" != *"--keep-daily=7"* ]]
[[ "${pbs_script}" == *"--ns' 'servers"* && "${pbs_script}" == *"--exclude' '/nix/store"* && "${pbs_script}" == *"--change-detection-mode' 'metadata"* ]]
[[ "${pbs_credentials}" == *"/run/agenix/pbs-token"* && "${pbs_credentials}" != *"/nix/store/"* ]]
[[ "${pbs_after}" == *"network-online.target"* ]]
[[ "${pbs_defaulted_script}" == *"--ns' 'default-namespace"* && "${pbs_defaulted_script}" == *"--change-detection-mode' 'metadata"* && "${pbs_defaulted_script}" == *"--exclude' '/var/cache"* ]]
[[ "${pbs_defaulted_user}" == "root" && "${pbs_defaulted_group}" == "root" ]]
[[ "${pbs_system_user}" == "nobody" && "${pbs_system_group}" == "nogroup" ]]
[[ "${pbs_defaulted_timer}" == *'"OnCalendar":"hourly"'* && "${pbs_defaulted_timer}" == *'"Persistent":false'* ]]

pbs_wrapper_drv="$(nix eval "${override[@]}" --raw --apply '
  packages:
  (builtins.head (builtins.filter (package: package.name == "proxmox-backup-client-system") packages)).drvPath
' "${fixture}#nixosConfigurations.test-proxmox-backup.config.environment.systemPackages")"
nix build --no-link "${pbs_wrapper_drv}^out"
pbs_wrapper="$(nix-store -q --outputs "${pbs_wrapper_drv}")"
pbs_wrapper_test="$(mktemp)"
trap 'rm -f "${pbs_wrapper_test}"' EXIT
# awk and the host bash instead of GNU sed and the Linux shebang, so this also runs on darwin.
awk '/^exec .*systemd-run / { print "printf \"%s\\n\" \"$@\""; next } { print }' "${pbs_wrapper}/bin/proxmox-backup-client-system" > "${pbs_wrapper_test}"

pbs_wrapper_default="$(bash "${pbs_wrapper_test}" backup root.pxar:/)"
pbs_wrapper_override="$(bash "${pbs_wrapper_test}" backup root.pxar:/ --ns=alternate --keyfd=3)"
pbs_wrapper_snapshot="$(bash "${pbs_wrapper_test}" snapshot upload-log)"
[[ "${pbs_wrapper_default}" == *$'--ns\nservers'* && "${pbs_wrapper_default}" == *$'--keyfile\n/run/agenix/pbs-key'* ]]
[[ "${pbs_wrapper_override}" != *"servers"* && "${pbs_wrapper_override}" != *"/run/agenix/pbs-key"* ]]
[[ "${pbs_wrapper_snapshot}" == *$'--ns\nservers'* && "${pbs_wrapper_snapshot}" == *$'--keyfile\n/run/agenix/pbs-key'* ]]
if "${pbs_wrapper_test}" garbage-collect; then
  echo "PBS wrappers must reject client-side garbage collection" >&2
  exit 1
fi

check_invalid_pbs_job() {
  local expected_error="$1"
  local job="$2"
  local invalid_pbs_output
  invalid_pbs_output="$(mktemp)"
  if nix eval --impure --expr "
    let
      flake = builtins.getFlake \"path:${repo_dir}\";
    in
    (flake.inputs.nixpkgs.lib.nixosSystem {
      system = \"x86_64-linux\";
      modules = [
        (import "${repo_dir}/modules/nixos/features/proxmox-backup.nix")
        {
          services.nstdl.proxmoxBackup = {
            enable = true;
            jobs.invalid = ${job};
          };
          boot.loader.grub = {
            enable = true;
            devices = [ \"nodev\" ];
          };
          fileSystems.\"/\" = {
            device = \"/dev/null\";
            fsType = \"ext4\";
          };
          system.stateVersion = \"25.11\";
        }
      ];
    }).config.system.build.toplevel.drvPath
  " >"${invalid_pbs_output}" 2>&1; then
    echo "invalid PBS client job must be rejected" >&2
    rm -f "${invalid_pbs_output}"
    exit 1
  fi
  if ! rg -q "${expected_error}" "${invalid_pbs_output}"; then
    echo "invalid PBS client job must identify its invariant" >&2
    rm -f "${invalid_pbs_output}"
    exit 1
  fi
  rm -f "${invalid_pbs_output}"
}

check_invalid_pbs_job "requires fingerprint" '{
  repository = "backup@pbs!fixture@pbs.example:store";
  passwordFile = "/run/agenix/pbs-token";
  archives.root = "/";
}'
check_invalid_pbs_job "must use an API-token auth ID" '{
  repository = "backup@pbs.example:store";
  passwordFile = "/run/agenix/pbs-token";
  fingerprint = "aa:bb:cc:dd";
  archives.root = "/";
}'
check_invalid_pbs_job "archive sources must be absolute runtime paths" '{
  repository = "backup@pbs!fixture@pbs.example:store";
  passwordFile = "/run/agenix/pbs-token";
  fingerprint = "aa:bb:cc:dd";
  archives.root = "relative";
}'
check_invalid_pbs_job "must set encryption.keyFile" '{
  repository = "backup@pbs!fixture@pbs.example:store";
  passwordFile = "/run/agenix/pbs-token";
  fingerprint = "aa:bb:cc:dd";
  archives.root = "/";
  encryption.cryptMode = "encrypt";
}'
nix eval "${override[@]}" --raw "${fixture}#darwinConfigurations.test-darwin.config.system.primaryUser"
nix eval "${override[@]}" --raw "${fixture}#darwinConfigurations.test-darwin.config.system.build.toplevel.drvPath"
nix eval "${override[@]}" --raw "${fixture}#darwinConfigurations.test-darwin.config.age.rekey.localStorageDir"
darwin_casks="$(nix eval "${override[@]}" --json --apply 'casks: builtins.map (cask: cask.name) casks' "${fixture}#darwinConfigurations.test-darwin.config.homebrew.casks")"
nix eval "${override[@]}" --json "${fixture}#darwinConfigurations.test-darwin.config.nix.gc.automatic"
darwin_podman_packages="$(nix eval "${override[@]}" --json --apply 'packages: builtins.map (package: package.name) packages' "${fixture}#darwinConfigurations.test-darwin.config.environment.systemPackages")"
darwin_sudo_extra_config="$(nix eval "${override[@]}" --raw "${fixture}#darwinConfigurations.test-darwin.config.security.sudo.extraConfig")"
darwin_qui_program="$(nix eval "${override[@]}" --json "${fixture}#darwinConfigurations.test-darwin.config.launchd.user.agents.qui.serviceConfig.ProgramArguments")"
darwin_qui_keepalive="$(nix eval "${override[@]}" --json "${fixture}#darwinConfigurations.test-darwin.config.launchd.user.agents.qui.serviceConfig.KeepAlive")"
darwin_home_packages="$(nix eval "${override[@]}" --json --apply 'packages: builtins.map (package: package.name) packages' "${fixture}#darwinConfigurations.test-darwin.config.home-manager.users.tester.home.packages")"
darwin_brews="$(nix eval "${override[@]}" --json --apply 'brews: builtins.map (brew: brew.name) brews' "${fixture}#darwinConfigurations.test-darwin.config.homebrew.brews")"
darwin_activation_script="$(nix eval "${override[@]}" --raw "${fixture}#darwinConfigurations.test-darwin.config.system.activationScripts.script.text")"
darwin_nushell_config="$(nix eval "${override[@]}" --raw "${fixture}#darwinConfigurations.test-darwin.config.home-manager.users.tester.programs.nushell.extraConfig")"
darwin_linux_builder_enabled="$(nix eval "${override[@]}" --json "${fixture}#darwinConfigurations.test-darwin.config.nix.linux-builder.enable")"
darwin_linux_builder_systems="$(nix eval "${override[@]}" --json "${fixture}#darwinConfigurations.test-darwin.config.nix.linux-builder.systems")"
darwin_linux_builder_package="$(nix eval "${override[@]}" --raw "${fixture}#darwinConfigurations.test-darwin.config.nix.linux-builder.package.name")"
darwin_distributed_builds="$(nix eval "${override[@]}" --json "${fixture}#darwinConfigurations.test-darwin.config.nix.distributedBuilds")"
darwin_builder_substitutes="$(nix eval "${override[@]}" --json "${fixture}#darwinConfigurations.test-darwin.config.nix.settings.builders-use-substitutes")"
darwin_builder_zram="$(nix eval "${override[@]}" --json "${fixture}#darwinConfigurations.test-darwin.config.nix.linux-builder.package.nixosConfig.zramSwap.enable")"
darwin_taps="$(nix eval "${override[@]}" --json --apply 'taps: builtins.map (tap: tap.name) taps' "${fixture}#darwinConfigurations.test-darwin.config.homebrew.taps")"
darwin_mas_xcode="$(nix eval "${override[@]}" --json "${fixture}#darwinConfigurations.test-darwin.config.homebrew.masApps.Xcode")"
[[ "${darwin_casks}" == *'"signal"'* ]]
[[ "${darwin_home_packages}" == *'imagemagick-'* ]]
[[ "${darwin_podman_packages}" == *'"cocoapods-'* && "${darwin_brews}" == *'"getsentry/xcodebuildmcp/mobilebuildmcp"'* && "${darwin_brews}" == *'"cameroncooke/axe/axe"'* && "${darwin_taps}" == *'"getsentry/xcodebuildmcp"'* && "${darwin_taps}" == *'"cameroncooke/axe"'* && "${darwin_mas_xcode}" == "497799835" ]]
for cask in coteditor firefox@developer-edition keka keepassxc linearmouse rustdesk spotify visual-studio-code whatsapp; do
  [[ "${darwin_casks}" == *"\"${cask}\""* ]]
done
darwin_ssh_pq_conf="$(nix eval "${override[@]}" --raw "${fixture}#darwinConfigurations.test-darwin.config.environment.etc.\"ssh/ssh_config.d/00-nstdl-pq.conf\".text")"
[[ "${darwin_ssh_pq_conf}" == *'KexAlgorithms ^mlkem768x25519-sha256'* ]]
[[ "${darwin_podman_packages}" == *'"devenv-'* && "${darwin_podman_packages}" == *'"podman-'* && "${darwin_podman_packages}" == *'"podman-compose-'* && "${darwin_podman_packages}" == *'"sleepless-'* && "${darwin_sudo_extra_config}" == *'tester ALL=(root) NOPASSWD: /usr/bin/pmset -a disablesleep 0, /usr/bin/pmset -a disablesleep 1'* && "${darwin_casks}" == *'"codex"'* && "${darwin_casks}" == *'"claude-code@latest"'* && "${darwin_casks}" == *'"claude"'* && "${darwin_casks}" == *'"chatgpt"'* && "${darwin_casks}" == *'"discord"'* && "${darwin_home_packages}" != *'codex-'* && "${darwin_home_packages}" != *'claude-code-'* && "${darwin_brews}" == *'"batt"'* && "${darwin_activation_script}" == *'/etc/batt.json'* && "${darwin_activation_script}" == *'launchctl kickstart -k system/org.nixos.nstdl-batt'* && "${darwin_nushell_config}" == *'extern batt'* ]]
[[ "${darwin_qui_program}" == *'nstdl-qui-launcher'* && "${darwin_qui_keepalive}" == "true" ]]
[[ "${darwin_linux_builder_enabled}" == "true" && "${darwin_linux_builder_systems}" == '["aarch64-linux","x86_64-linux"]' && "${darwin_linux_builder_package}" == "create-builder" && "${darwin_distributed_builds}" == "true" && "${darwin_builder_substitutes}" == "true" ]]
[[ "${darwin_builder_zram}" == "true" ]]
darwin_sandbox_secrets="$(nix eval --impure --json --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
    cfg = (flake.inputs.nix-darwin.lib.darwinSystem {
      system = \"aarch64-darwin\";
      modules = [
        (import \"${repo_dir}/modules/darwin/features/linux-builder.nix\")
        {
          nstdl.linuxBuilder.sandboxSecrets.tstdl-npm-token = {
            sourceFile = \"/run/agenix/tstdl-npm-token\";
            path = \"/var/lib/nix-npm-credentials/tstdl-token\";
          };
          system.stateVersion = 6;
        }
      ];
    }).config;
  in {
    failedAssertions = builtins.filter (a: !a.assertion) cfg.assertions;
    guestScript = cfg.nix.linux-builder.package.nixosConfig.systemd.services.nstdl-sandbox-secrets.script;
    sandboxPaths = cfg.nix.linux-builder.package.nixosConfig.nix.settings.extra-sandbox-paths;
    hostScript = cfg.launchd.daemons.nstdl-builder-sandbox-secrets.script;
  }
")"
[[ "${darwin_sandbox_secrets}" == *'"failedAssertions":[]'* ]]
[[ "${darwin_sandbox_secrets}" == *'set -eu'* && "${darwin_sandbox_secrets}" == *'install -m 0444 -o root -g root'* && "${darwin_sandbox_secrets}" == *'mv -f'* ]]
[[ "${darwin_sandbox_secrets}" != *'0440'* && "${darwin_sandbox_secrets}" != *'nixbld'* ]]
[[ "${darwin_sandbox_secrets}" == *'/var/lib/nix-npm-credentials/tstdl-token?'* ]]
[[ "${darwin_sandbox_secrets}" == *'cmp -s'* && "${darwin_sandbox_secrets}" == *'install -m 0400'* ]]

invalid_sandbox_secret="$(nix eval --impure --json --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
    cfg = (flake.inputs.nix-darwin.lib.darwinSystem {
      system = \"aarch64-darwin\";
      modules = [
        (import \"${repo_dir}/modules/darwin/features/linux-builder.nix\")
        {
          nstdl.linuxBuilder.sandboxSecrets = {
            \"ca-certificates.crt\".sourceFile = \"/run/agenix/foo\";
            dup-a = { sourceFile = \"/run/agenix/a\"; path = \"/var/lib/dup\"; };
            dup-b = { sourceFile = \"/run/agenix/b\"; path = \"/var/lib/dup\"; };
          };
          system.stateVersion = 6;
        }
      ];
    }).config;
  in builtins.map (a: a.message) (builtins.filter (a: !a.assertion) cfg.assertions)
")"
[[ "${invalid_sandbox_secret}" == *"not 'ca-certificates.crt'"* && "${invalid_sandbox_secret}" == *"unique target path"* ]]

if nix eval --impure --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
  (flake.inputs.nix-darwin.lib.darwinSystem {
    system = \"aarch64-darwin\";
    modules = [
      (import \"${repo_dir}/modules/darwin/features/linux-builder.nix\")
      {
        nstdl.linuxBuilder.sandboxSecrets.tstdl-npm-token = {
          sourceFile = \"/run/agenix/tstdl-npm-token\";
          mode = \"0440\";
        };
        system.stateVersion = 6;
      }
    ];
  }).config.nstdl.linuxBuilder.sandboxSecrets.tstdl-npm-token
" >/dev/null 2>&1; then
  echo "removed sandboxSecrets.mode option must be rejected" >&2
  exit 1
fi
nix eval "${override[@]}" --raw "${fixture}#homeConfigurations.test-standalone.config.home.username"
nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-workstation.config.home-manager.users.alice.home.username"
nix eval "${override[@]}" --json "${fixture}#homeConfigurations.test-standalone.config.programs.lazygit.enable"
nix eval "${override[@]}" --raw "${fixture}#agenix-rekey.x86_64-linux.rekey.drvPath"
[[ "$(nix eval "${override[@]}" --json "${fixture}#apps.x86_64-linux" --apply builtins.attrNames)" == '["nstdl"]' ]]

# nstdl CLI: unit tests, then the built command against a copy of the fixture.
# `status` must name rekeyed files exactly as agenix-rekey does, whose
# expected path the failing host evaluation reports.
host_system="$(nix eval --impure --raw --expr builtins.currentSystem)"
nix build "${override[@]}" --no-link "${fixture}#packages.${host_system}.nstdl.tests.unit"
nstdl_bin="$(nix build "${override[@]}" --no-link --print-out-paths "${fixture}#packages.${host_system}.nstdl")/bin/nstdl"
rekeyed_name="$(nix eval "${override[@]}" --raw "${fixture}#nixosConfigurations.test-secrets.config.age.secrets.database-password.file" 2>&1 | grep -o '[0-9a-f]\{32\}-database-password\.age' | head -1 || true)"
[[ -n "${rekeyed_name}" ]]
nstdl_fixture="$(mktemp -d)"
cp -R "${repo_dir}/tests/fixture-flake/." "${nstdl_fixture}"
chmod -R u+w "${nstdl_fixture}"
touch "${nstdl_fixture}/secrets/rekeyed/test-secrets/${rekeyed_name}"
nstdl_status="$(cd "${nstdl_fixture}" && "${nstdl_bin}" secret status)"
rm -rf "${nstdl_fixture}"
grep -Eq '^database-password +ok +test-secrets$' <<<"${nstdl_status}"
grep -Eq '^console-password +missing: run sync +-$' <<<"${nstdl_status}"
grep -Eq '^console-password-hash +missing: run sync +-$' <<<"${nstdl_status}"
grep -Eq '^user-password +missing: run sync +-$' <<<"${nstdl_status}"

# The host's nstdl dispatcher and the PostgreSQL backup tool, whose tests run
# against a throwaway server on this machine; the VM test evaluates everywhere
# and runs on Linux.
nix build --impure --no-link --expr "
  let
    pkgs = (builtins.getFlake \"path:${repo_dir}\").inputs.nixpkgs.legacyPackages.${host_system};
    commands = pkgs.writeText \"commands.json\" \"{}\";
    localSecretsManifest = pkgs.writeText \"local-secrets.json\" \"{\\\"directory\\\":\\\"/tmp\\\",\\\"items\\\":{}}\";
  in
  [
    (pkgs.callPackage ${repo_dir}/packages/nstdl-host { inherit commands; }).tests.unit
    (pkgs.callPackage ${repo_dir}/packages/nstdl-local-secrets { manifest = localSecretsManifest; }).tests.unit
    (pkgs.callPackage ${repo_dir}/packages/nstdl-postgresql { }).tests.unit
    (pkgs.callPackage ${repo_dir}/packages/nstdl-stalwart { })
    (pkgs.callPackage ${repo_dir}/packages/nstdl-stalwart { }).tests.unit
  ]
"
nix eval --no-eval-cache --raw "path:${repo_dir}#checks.x86_64-linux.local-secrets.drvPath" >/dev/null
if [[ "${host_system}" == *-linux ]]; then
  nix build --no-eval-cache --no-link "path:${repo_dir}#checks.${host_system}.local-secrets"
fi

# Host-local secrets assertions: invalid sizing and undeclared owners fail at evaluation.
invalid_local_secret_output="$(mktemp)"
if nix eval --impure --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
  (flake.inputs.nixpkgs.lib.nixosSystem {
    system = \"x86_64-linux\";
    modules = [
      flake.nixosModules.secrets
      {
        nstdl.secrets.local.bad = {
          format = \"alphanumeric\";
          bytes = 32;
        };
        boot.loader.grub.devices = [ \"nodev\" ];
        fileSystems.\"/\" = { device = \"/dev/null\"; fsType = \"ext4\"; };
        system.stateVersion = \"25.11\";
      }
    ];
  }).config.system.build.toplevel.drvPath
" >"${invalid_local_secret_output}" 2>&1; then
  echo "alphanumeric local secret with bytes must be rejected" >&2
  exit 1
fi
grep -q 'alphanumeric is sized with length, not bytes' "${invalid_local_secret_output}"
rm -f "${invalid_local_secret_output}"

invalid_local_secret_output="$(mktemp)"
if nix eval --impure --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
  (flake.inputs.nixpkgs.lib.nixosSystem {
    system = \"x86_64-linux\";
    modules = [
      flake.nixosModules.secrets
      {
        nstdl.secrets.local.bad = {
          owner = \"nonexistent-user\";
        };
        boot.loader.grub.devices = [ \"nodev\" ];
        fileSystems.\"/\" = { device = \"/dev/null\"; fsType = \"ext4\"; };
        system.stateVersion = \"25.11\";
      }
    ];
  }).config.system.build.toplevel.drvPath
" >"${invalid_local_secret_output}" 2>&1; then
  echo "local secret with undeclared owner must be rejected" >&2
  exit 1
fi
grep -q "owner 'nonexistent-user' is not a declared NixOS user" "${invalid_local_secret_output}"
rm -f "${invalid_local_secret_output}"

check_invalid_local_secret() {
  local expected_error="$1"
  local module_body="$2"
  local out
  out="$(mktemp)"
  if nix eval --impure --expr "
    let
      flake = builtins.getFlake \"path:${repo_dir}\";
    in
    (flake.inputs.nixpkgs.lib.nixosSystem {
      system = \"x86_64-linux\";
      modules = [
        flake.nixosModules.secrets
        {
          ${module_body}
          boot.loader.grub.devices = [ \"nodev\" ];
          fileSystems.\"/\" = { device = \"/dev/null\"; fsType = \"ext4\"; };
          system.stateVersion = \"25.11\";
        }
      ];
    }).config.system.build.toplevel.drvPath
  " >"${out}" 2>&1; then
    echo "invalid nstdl.secrets.local must be rejected (${expected_error})" >&2
    rm -f "${out}"
    exit 1
  fi
  if ! grep -qF "${expected_error}" "${out}"; then
    echo "expected '${expected_error}' in nstdl.secrets.local failure" >&2
    cat "${out}" >&2
    rm -f "${out}"
    exit 1
  fi
  rm -f "${out}"
}

check_invalid_local_secret "non-world-accessible, non-executable octal mode" '
  nstdl.secrets.local.bad.mode = "0644";
'
check_invalid_local_secret "must grant group read access when users is non-empty" '
  users.users.svc = { isSystemUser = true; group = "svc"; };
  users.groups.svc = { };
  nstdl.secrets.local.bad = { users = [ "svc" ]; mode = "0400"; };
'
check_invalid_local_secret "restartServices has no effect while rotate = false" '
  nstdl.secrets.local.bad.restartServices = [ "foo.service" ];
'
check_invalid_local_secret "must be a valid systemd unit name" '
  nstdl.secrets.local.bad = { rotate = true; restartServices = [ "--bad.service" ]; };
'
check_invalid_local_secret "cannot target a Type=oneshot service without RemainAfterExit = true" '
  systemd.services.ephemeral = {
    serviceConfig = { Type = "oneshot"; ExecStart = "/bin/true"; };
  };
  nstdl.secrets.local.bad = { rotate = true; restartServices = [ "ephemeral.service" ]; };
'

local_secret_warnings="$(nix eval --impure --json --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
  (flake.inputs.nixpkgs.lib.nixosSystem {
    system = \"x86_64-linux\";
    modules = [
      flake.nixosModules.secrets
      {
        nstdl.secrets.local.typo = {
          rotate = true;
          restartServices = [ \"nonexistent-svc.service\" ];
        };
        boot.loader.grub.devices = [ \"nodev\" ];
        fileSystems.\"/\" = { device = \"/dev/null\"; fsType = \"ext4\"; };
        system.stateVersion = \"25.11\";
      }
    ];
  }).config.warnings
")"
[[ "${local_secret_warnings}" == *"nonexistent-svc.service"* ]]
nix eval --no-eval-cache --raw "path:${repo_dir}#checks.x86_64-linux.postgresql-backup.drvPath" >/dev/null
if [[ "${host_system}" == *-linux ]]; then
  nix build --no-eval-cache --no-link "path:${repo_dir}#checks.${host_system}.postgresql-backup"
fi

# ParadeDB feature: its VM test evaluates everywhere and runs on Linux.
nix eval --no-eval-cache --raw "path:${repo_dir}#checks.x86_64-linux.paradedb.drvPath" >/dev/null
if [[ "${host_system}" == *-linux ]]; then
  nix build --no-eval-cache --no-link "path:${repo_dir}#checks.${host_system}.paradedb"
fi

# Garage feature: its VM test evaluates everywhere and runs on Linux, and key
# IDs Garage would refuse to import are rejected at evaluation.
nix eval --no-eval-cache --raw "path:${repo_dir}#checks.x86_64-linux.garage.drvPath" >/dev/null
if [[ "${host_system}" == *-linux ]]; then
  nix build --no-eval-cache --no-link "path:${repo_dir}#checks.${host_system}.garage"
fi
invalid_garage_output="$(mktemp)"
if nix eval --impure --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
  (flake.inputs.nixpkgs.lib.nixosSystem {
    system = \"x86_64-linux\";
    modules = [
      flake.nixosModules.garage
      {
        services.nstdl.garage = {
          enable = true;
          rpcSecretFile = \"/run/rpc\";
          adminTokenFile = \"/run/admin\";
          keys.short.secretKeyFile = \"/run/short\";
        };
        boot.loader.grub.devices = [ \"nodev\" ];
        fileSystems.\"/\" = {
          device = \"/dev/null\";
          fsType = \"ext4\";
        };
        system.stateVersion = \"25.11\";
      }
    ];
  }).config.system.build.toplevel.drvPath
" >"${invalid_garage_output}" 2>&1; then
  echo "a Garage key ID shorter than 8 characters must be rejected" >&2
  exit 1
fi
grep -q 'key IDs need at least 8 characters' "${invalid_garage_output}"
rm -f "${invalid_garage_output}"

# A website bucket without the web endpoint would never be served.
invalid_garage_output="$(mktemp)"
if nix eval --impure --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
  (flake.inputs.nixpkgs.lib.nixosSystem {
    system = \"x86_64-linux\";
    modules = [
      flake.nixosModules.garage
      {
        services.nstdl.garage = {
          enable = true;
          rpcSecretFile = \"/run/rpc\";
          adminTokenFile = \"/run/admin\";
          buckets.site.website.enable = true;
        };
        boot.loader.grub.devices = [ \"nodev\" ];
        fileSystems.\"/\" = {
          device = \"/dev/null\";
          fsType = \"ext4\";
        };
        system.stateVersion = \"25.11\";
      }
    ];
  }).config.system.build.toplevel.drvPath
" >"${invalid_garage_output}" 2>&1; then
  echo "a Garage website bucket without web.enable must be rejected" >&2
  exit 1
fi
grep -q 'website.enable requires services.nstdl.garage.web.enable' "${invalid_garage_output}"
rm -f "${invalid_garage_output}"

# Garage without explicit rpcSecretFile/adminTokenFile defaults to host-local secrets.
garage_default_creds="$(nix eval --impure --json --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
    cfg = (flake.inputs.nixpkgs.lib.nixosSystem {
      system = \"x86_64-linux\";
      modules = [
        flake.nixosModules.garage
        {
          services.nstdl.garage.enable = true;
          boot.loader.grub.devices = [ \"nodev\" ];
          fileSystems.\"/\" = { device = \"/dev/null\"; fsType = \"ext4\"; };
          system.stateVersion = \"25.11\";
        }
      ];
    }).config;
  in {
    localNames = builtins.attrNames cfg.nstdl.secrets.local;
    creds = cfg.systemd.services.garage.serviceConfig.LoadCredential;
  }
")"
[[ "${garage_default_creds}" == *'"garage-admin-token"'* && "${garage_default_creds}" == *'"garage-rpc-secret"'* && "${garage_default_creds}" == *'rpc-secret:/var/lib/nstdl-secrets/garage-rpc-secret'* ]]

# Without web.enable no [s3_web] section is rendered: Garage would bind it.
garage_settings_keys="$(nix eval --impure --raw --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
  builtins.concatStringsSep \" \" (builtins.attrNames (flake.inputs.nixpkgs.lib.nixosSystem {
    system = \"x86_64-linux\";
    modules = [
      flake.nixosModules.garage
      {
        services.nstdl.garage = {
          enable = true;
          rpcSecretFile = \"/run/rpc\";
          adminTokenFile = \"/run/admin\";
          buckets.site = { };
        };
        boot.loader.grub.devices = [ \"nodev\" ];
        fileSystems.\"/\" = {
          device = \"/dev/null\";
          fsType = \"ext4\";
        };
        system.stateVersion = \"25.11\";
      }
    ];
  }).config.services.garage.settings)
")"
if [[ " ${garage_settings_keys} " == *" s3_web "* || " ${garage_settings_keys} " != *" s3_api "* ]]; then
  echo "Garage without web.enable must render s3_api but no s3_web, got: ${garage_settings_keys}" >&2
  exit 1
fi

# Garage alias assertions: reject IPv4 aliases, invalid names, and duplicate/colliding aliases.
check_invalid_garage_aliases() {
  local expected_error="$1"
  local buckets="$2"
  local out
  out="$(mktemp)"
  if nix eval --impure --expr "
    let
      flake = builtins.getFlake \"path:${repo_dir}\";
    in
    (flake.inputs.nixpkgs.lib.nixosSystem {
      system = \"x86_64-linux\";
      modules = [
        flake.nixosModules.garage
        {
          services.nstdl.garage = {
            enable = true;
            rpcSecretFile = \"/run/rpc\";
            adminTokenFile = \"/run/admin\";
            buckets = ${buckets};
          };
          boot.loader.grub.devices = [ \"nodev\" ];
          fileSystems.\"/\" = { device = \"/dev/null\"; fsType = \"ext4\"; };
          system.stateVersion = \"25.11\";
        }
      ];
    }).config.system.build.toplevel.drvPath
  " >"${out}" 2>&1; then
    echo "invalid Garage aliases must be rejected" >&2
    rm -f "${out}"
    exit 1
  fi
  if ! rg -q "${expected_error}" "${out}"; then
    echo "invalid Garage alias failure must match '${expected_error}', got:" >&2
    cat "${out}" >&2
    rm -f "${out}"
    exit 1
  fi
  rm -f "${out}"
}

check_invalid_garage_aliases "cannot be an IPv4 address" '{ site.aliases = [ "127.0.0.1" ]; }'
check_invalid_garage_aliases "cannot be an IPv4 address" '{ site.aliases = [ "Invalid_Alias" ]; }'
check_invalid_garage_aliases "globally unique across all declared buckets" '{ a.aliases = [ "shared.local" ]; b.aliases = [ "shared.local" ]; }'
check_invalid_garage_aliases "globally unique across all declared buckets" '{ a.aliases = [ "b" ]; b = { }; }'

# Stalwart feature: single-domain defaults, multi-domain behavior, bootstrap stability, and assertions.
if [[ "${host_system}" == *-linux ]]; then
  nix build --impure --no-link --expr "
    let
      flake = builtins.getFlake \"path:${repo_dir}\";
      mkBootstrap = httpPort: (flake.inputs.nixpkgs.lib.nixosSystem {
        system = \"${host_system}\";
        modules = [
          flake.nixosModules.stalwart
          {
            services.nstdl.stalwart = {
              enable = true;
              inherit httpPort;
              domains.\"example.com\" = { };
            };
            boot.loader.grub.devices = [ \"nodev\" ];
            fileSystems.\"/\" = { device = \"/dev/null\"; fsType = \"ext4\"; };
            system.stateVersion = \"25.11\";
          }
        ];
      }).config.systemd.units.\"podman-stalwart.service\".unit;
    in [ (mkBootstrap 8080) (mkBootstrap 8085) ]
  "
fi
stalwart_single_check="$(nix eval --impure --json --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
    eval = flake.inputs.nixpkgs.lib.nixosSystem {
      system = \"x86_64-linux\";
      modules = [
        flake.nixosModules.stalwart
        {
          services.nstdl.stalwart = {
            enable = true;
            httpPort = 8085;
            openFirewall = false;
            domains.\"example.com\" = { };
            users = {
              \"oidc@example.com\" = {
                description = \"OIDC user\";
              };
              \"webui@example.com\" = {
                description = \"Self-service password user\";
                managePassword = false;
              };
            };
          };
          boot.loader.grub.devices = [ \"nodev\" ];
          fileSystems.\"/\" = { device = \"/dev/null\"; fsType = \"ext4\"; };
          system.stateVersion = \"25.11\";
        }
      ];
    };
    cfg = eval.config;
    svc = cfg.systemd.services.stalwart-provision;
    spec = builtins.fromJSON (builtins.readFile (builtins.head svc.restartTriggers));
  in {
    toplevel = builtins.isString cfg.system.build.toplevel.drvPath;
    warnings = cfg.warnings;
    primaryDomain = cfg.services.nstdl.stalwart.primaryDomain;
    hostname = cfg.services.nstdl.stalwart.hostname;
    acmeEnable = cfg.services.nstdl.stalwart.acme.enable;
    discoveryHostnames = cfg.services.nstdl.stalwart.discoveryHostnames;
    firewallPorts = cfg.networking.firewall.allowedTCPPorts;
    dynamicUser = svc.serviceConfig.DynamicUser;
    runtimeDir = svc.serviceConfig.RuntimeDirectory;
    creds = svc.serviceConfig.LoadCredential;
    execStart = svc.serviceConfig.ExecStart;
    timeoutStartSec = svc.serviceConfig.TimeoutStartSec;
    wantedBy = svc.wantedBy;
    protectSystem = svc.serviceConfig.ProtectSystem;
    addrFamilies = svc.serviceConfig.RestrictAddressFamilies;
    roleEnv = cfg.virtualisation.oci-containers.containers.stalwart.environment.STALWART_UPDATE_ROLE_PERMISSIONS;
    specUsers = spec.users;
  }
")"
python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["toplevel"] is True, d
assert d["warnings"] == [], d["warnings"]
assert d["primaryDomain"] == "example.com", d
assert d["hostname"] == "mail.example.com", d
assert d["acmeEnable"] is False, d
assert d["discoveryHostnames"] == [
    "mta-sts.example.com",
    "autoconfig.example.com",
    "autodiscover.example.com",
    "ua-auto-config.example.com",
], d
assert d["firewallPorts"] == [], d
assert d["dynamicUser"] is True, d
assert d["runtimeDir"] == "stalwart-provision", d
assert d["creds"] == ["provision-password:/var/lib/stalwart-provision/password"], d
assert "provision --spec " in d["execStart"] and "http://127.0.0.1:8085" in d["execStart"], d
assert d["timeoutStartSec"] == "5min", d
assert set(["multi-user.target", "podman-stalwart.service"]).issubset(set(d["wantedBy"])), d
assert d["protectSystem"] == "strict", d
assert set(["AF_UNIX", "AF_INET", "AF_INET6"]).issubset(set(d["addrFamilies"])), d
assert d["roleEnv"] == "true", d
assert d["specUsers"]["oidc@example.com"]["managePassword"] is True, d["specUsers"]
assert d["specUsers"]["webui@example.com"]["managePassword"] is False, d["specUsers"]
' "${stalwart_single_check}"

stalwart_multi_check="$(nix eval --impure --json --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
    mkEval = extraUsers: flake.inputs.nixpkgs.lib.nixosSystem {
      system = \"x86_64-linux\";
      modules = [
        flake.nixosModules.stalwart
        ({ lib, ... }: {
          options.age.secrets = lib.mkOption {
            type = lib.types.attrsOf (lib.types.submodule {
              options = {
                path = lib.mkOption { type = lib.types.str; };
                file = lib.mkOption { type = lib.types.path; };
              };
            });
            default = { };
          };
        })
        {
          age.secrets = {
            dns-env = {
              path = \"/run/agenix/dns-env\";
              file = ${repo_dir}/flake.nix;
            };
            alice-pw = {
              path = \"/run/agenix/alice-pw\";
              file = ${repo_dir}/README.md;
            };
          };
          services.nstdl.stalwart = {
            enable = true;
            primaryDomain = \"example.com\";
            dns = {
              provider = \"Hetzner\";
              environmentFile = \"/run/agenix/dns-env\";
              secretEnvVars.secret = \"HETZNER_API_TOKEN\";
            };
            domains = {
              \"example.com\" = { };
              \"manual.example\" = {
                automaticDns = false;
                automaticDkim = false;
              };
            };
            groups.\"team@example.com\".description = \"Team\";
            users = {
              \"alice@example.com\" = {
                admin = true;
                passwordFile = \"/run/agenix/alice-pw\";
                groups = [ \"team@example.com\" ];
                aliases = [ \"postmaster@example.com\" ];
              };
            } // extraUsers;
            search.languages = [ \"de-DE\" \"en-US\" ];
            settings = {
              DnsResolver = null;
              Search.defaultLanguage = \"de-DE\";
            };
            extraPlan = [
              { \"@type\" = \"update\"; object = \"Queue\"; value.maxAttempts = 10; }
            ];
          };
          boot.loader.grub.devices = [ \"nodev\" ];
          fileSystems.\"/\" = { device = \"/dev/null\"; fsType = \"ext4\"; };
          system.stateVersion = \"25.11\";
        }
      ];
    };
    base = mkEval { };
    withExtraUser = mkEval {
      \"bob@manual.example\".description = \"Bob\";
    };
    baseSpecFile = builtins.head base.config.systemd.services.stalwart-provision.restartTriggers;
    baseSpec = builtins.fromJSON (builtins.readFile baseSpecFile);
  in {
    toplevel = builtins.isString base.config.system.build.toplevel.drvPath;
    warnings = base.config.warnings;
    podmanTriggers = builtins.length base.config.systemd.services.podman-stalwart.restartTriggers;
    provTriggers = builtins.length base.config.systemd.services.stalwart-provision.restartTriggers;
    execStartPre = base.config.systemd.services.podman-stalwart.serviceConfig.ExecStartPre;
    bootstrapSame = base.config.systemd.services.podman-stalwart.serviceConfig.ExecStartPre == withExtraUser.config.systemd.services.podman-stalwart.serviceConfig.ExecStartPre;
    specChanged = baseSpecFile != builtins.head withExtraUser.config.systemd.services.stalwart-provision.restartTriggers;
    spec = baseSpec;
  }
")"
python3 -c '
import json, sys
d = json.loads(sys.argv[1])
assert d["toplevel"] is True, d
assert d["warnings"] == [], d["warnings"]
assert d["podmanTriggers"] == 1, d
assert d["provTriggers"] == 3, d
assert any("stalwart-bootstrap" in e for e in d["execStartPre"]), d["execStartPre"]
assert d["bootstrapSame"] is True, "adding a user must not change bootstrapScript"
assert d["specChanged"] is True, "adding a user must change stalwart-spec.json"
plan = d["spec"]["plan"]
objs = [op.get("object") for op in plan]
assert "DnsResolver" not in objs, objs
search_op = next(op for op in plan if op.get("object") == "Search")
assert search_op["value"] == {"supportedLanguages": {"de-DE": True, "en-US": True}, "defaultLanguage": "de-DE"}, search_op
dns_op = next(op for op in plan if op.get("object") == "DnsServer")
assert dns_op["value"]["dns-primary"] == {
    "@type": "Hetzner",
    "description": "Hetzner",
    "secret": {"@type": "EnvironmentVariable", "variableName": "HETZNER_API_TOKEN"},
}, dns_op
acme_op = next(op for op in plan if op.get("object") == "AcmeProvider")
assert acme_op["value"]["acme-letsencrypt"]["challengeType"] == "Dns01", acme_op
assert acme_op["value"]["acme-letsencrypt"]["contact"] == {"postmaster@example.com": True}, acme_op
assert plan[-1] == {"@type": "update", "object": "Queue", "value": {"maxAttempts": 10}}, plan[-1]
dom_op = next(op for op in plan if op.get("object") == "Domain")
doms = {v["name"]: v for v in dom_op["value"].values()}
assert doms["example.com"]["dnsManagement"]["@type"] == "Automatic"
assert doms["example.com"]["certificateManagement"]["@type"] == "Automatic"
assert "caa" not in doms["example.com"]["dnsManagement"]["publishRecords"]
assert doms["manual.example"]["dnsManagement"]["@type"] == "Manual"
assert doms["manual.example"]["certificateManagement"]["@type"] == "Manual"
assert doms["manual.example"]["dkimManagement"] == {"@type": "Manual"}, doms["manual.example"]["dkimManagement"]
' "${stalwart_multi_check}"

# Flake-parts `features = [ "stalwart" ]` wires the Stalwart feature module.
stalwart_feature_check="$(nix eval --impure --json --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
    evaluated = flake.inputs.flake-parts.lib.mkFlake { inputs = flake.inputs; } {
      imports = [ flake.flakeModules.default ];
      nstdl.hosts.mail-host = {
        platform = \"nixos\";
        system = \"x86_64-linux\";
        role = \"server\";
        features = [ \"stalwart\" ];
        systemStateVersion = \"26.11\";
        extraModules = [
          {
            services.nstdl.stalwart = {
              enable = true;
              domains.\"example.com\" = { };
            };
            boot.loader.grub.devices = [ \"nodev\" ];
            fileSystems.\"/\" = { device = \"/dev/null\"; fsType = \"ext4\"; };
          }
        ];
      };
    };
  in {
    enabled = evaluated.nixosConfigurations.mail-host.config.services.nstdl.stalwart.enable;
    toplevel = builtins.isString evaluated.nixosConfigurations.mail-host.config.system.build.toplevel.drvPath;
  }
")"
[[ "${stalwart_feature_check}" == '{"enabled":true,"toplevel":true}' ]]

check_invalid_stalwart() {
  local expected_error="$1"
  local module_body="$2"
  local out
  out="$(mktemp)"
  if nix eval --impure --expr "
    let
      flake = builtins.getFlake \"path:${repo_dir}\";
    in
    (flake.inputs.nixpkgs.lib.nixosSystem {
      system = \"x86_64-linux\";
      modules = [
        flake.nixosModules.stalwart
        {
          services.nstdl.stalwart.enable = true;
          ${module_body}
          boot.loader.grub.devices = [ \"nodev\" ];
          fileSystems.\"/\" = { device = \"/dev/null\"; fsType = \"ext4\"; };
          system.stateVersion = \"25.11\";
        }
      ];
    }).config.system.build.toplevel.drvPath
  " >"${out}" 2>&1; then
    echo "invalid services.nstdl.stalwart config must be rejected (${expected_error})" >&2
    rm -f "${out}"
    exit 1
  fi
  if ! grep -qF "${expected_error}" "${out}"; then
    echo "expected '${expected_error}' in services.nstdl.stalwart failure, got:" >&2
    cat "${out}" >&2
    rm -f "${out}"
    exit 1
  fi
  rm -f "${out}"
}

check_invalid_stalwart 'requires virtualisation.oci-containers.backend = "podman"' '
  virtualisation.oci-containers.backend = "docker";
  services.nstdl.stalwart.domains."example.com" = { };
'
check_invalid_stalwart 'between 1 and 65535' '
  services.nstdl.stalwart.httpPort = 0;
  services.nstdl.stalwart.domains."example.com" = { };
'
check_invalid_stalwart 'must not collide with mail ports' '
  services.nstdl.stalwart.httpPort = 465;
  services.nstdl.stalwart.domains."example.com" = { };
'
check_invalid_stalwart 'must be a normalized absolute path' '
  services.nstdl.stalwart.stateDir = "/";
  services.nstdl.stalwart.domains."example.com" = { };
'
check_invalid_stalwart 'must be a normalized absolute path' '
  services.nstdl.stalwart.stateDir = "/var/lib/stalwart/";
  services.nstdl.stalwart.domains."example.com" = { };
'
check_invalid_stalwart 'must be a normalized absolute path' '
  services.nstdl.stalwart.stateDir = "/var/lib/../stalwart";
  services.nstdl.stalwart.domains."example.com" = { };
'
check_invalid_stalwart 'must be a normalized absolute path' '
  services.nstdl.stalwart.stateDir = "/var/lib/stalwart-provision";
  services.nstdl.stalwart.domains."example.com" = { };
'
check_invalid_stalwart 'must be canonical lowercase' '
  services.nstdl.stalwart.domains."example.com" = { };
  services.nstdl.stalwart.users."Provision@example.com" = { };
'
check_invalid_stalwart 'reserves '\''provision@example.com'\''' '
  services.nstdl.stalwart.domains."example.com" = { };
  services.nstdl.stalwart.users."provision@example.com" = { };
'
check_invalid_stalwart 'is not of type' "
  services.nstdl.stalwart.domains.\"example.com\" = { };
  services.nstdl.stalwart.users.\"alice@example.com\".passwordFile = \"\${${repo_dir}/flake.nix}\";
"
check_invalid_stalwart 'is not of type' "
  services.nstdl.stalwart.domains.\"example.com\" = { };
  services.nstdl.stalwart.environmentFiles = [ \"\${${repo_dir}/flake.nix}\" ];
"
check_invalid_stalwart 'duplicate email/alias' '
  services.nstdl.stalwart.domains."example.com" = { };
  services.nstdl.stalwart.users."alice@example.com".aliases = [ "shared@example.com" ];
  services.nstdl.stalwart.users."bob@example.com".aliases = [ "shared@example.com" ];
'
check_invalid_stalwart 'primaryDomain must be set' '
  services.nstdl.stalwart.domains."a.example" = { };
  services.nstdl.stalwart.domains."b.example" = { };
'
check_invalid_stalwart 'cannot be false on primaryDomain' '
  services.nstdl.stalwart.domains."example.com".enable = false;
'
check_invalid_stalwart 'cannot target managed object' '
  services.nstdl.stalwart.domains."example.com" = { };
  services.nstdl.stalwart.settings.Account = { };
'
check_invalid_stalwart 'cannot override defaultHostname or defaultDomainId' '
  services.nstdl.stalwart.domains."example.com" = { };
  services.nstdl.stalwart.settings.SystemSettings.defaultHostname = "other.example.com";
'
check_invalid_stalwart 'cannot set managed key(s): credentials' '
  services.nstdl.stalwart.domains."example.com" = { };
  services.nstdl.stalwart.users."alice@example.com".extraConfig.credentials = { };
'
check_invalid_stalwart 'cannot set managed key(s): roles' '
  services.nstdl.stalwart.domains."example.com" = { };
  services.nstdl.stalwart.users."alice@example.com".extraConfig.roles = { "@type" = "Admin"; };
'
check_invalid_stalwart 'cannot set managed key(s): aliases' '
  services.nstdl.stalwart.domains."example.com" = { };
  services.nstdl.stalwart.groups."team@example.com".extraConfig.aliases = { };
'
check_invalid_stalwart 'cannot set managed key(s): name' '
  services.nstdl.stalwart.domains."example.com".extraConfig.name = "other.example";
'
check_invalid_stalwart 'automaticDns requires services.nstdl.stalwart.dns.provider' '
  services.nstdl.stalwart.domains."example.com".automaticDns = true;
'
check_invalid_stalwart 'require services.nstdl.stalwart.dns.provider' '
  services.nstdl.stalwart.domains."example.com" = { };
  services.nstdl.stalwart.dns.secretEnvVars.secret = "HETZNER_API_TOKEN";
'
check_invalid_stalwart 'valid POSIX environment variable names' '
  services.nstdl.stalwart.domains."example.com" = { };
  services.nstdl.stalwart.dns = {
    provider = "Hetzner";
    secretEnvVars.secret = "not-a-valid-env=var";
  };
'
check_invalid_stalwart 'dns.extraConfig cannot set managed key(s): secret' '
  services.nstdl.stalwart.domains."example.com" = { };
  services.nstdl.stalwart.dns = {
    provider = "Hetzner";
    secretEnvVars.secret = "HETZNER_API_TOKEN";
    extraConfig.secret = "oops";
  };
'
check_invalid_stalwart 'acme.extraConfig cannot set managed key(s): contact' '
  services.nstdl.stalwart.domains."example.com" = { };
  services.nstdl.stalwart.acme = {
    enable = true;
    challenge = "tls-alpn-01";
    extraConfig.contact = { };
  };
'
check_invalid_stalwart 'automaticTls requires services.nstdl.stalwart.acme.enable' '
  services.nstdl.stalwart.domains."example.com".automaticTls = true;
'
check_invalid_stalwart 'requires automaticDns = true on that domain' '
  services.nstdl.stalwart.dns.provider = "Hetzner";
  services.nstdl.stalwart.domains."example.com" = {
    automaticDns = false;
    automaticTls = true;
  };
'
check_invalid_stalwart 'publishCaa requires automaticDns = true' '
  services.nstdl.stalwart.domains."example.com".publishCaa = true;
'
check_invalid_stalwart 'managePassword = false cannot be combined with passwordFile' '
  services.nstdl.stalwart.domains."example.com" = { };
  services.nstdl.stalwart.users."alice@example.com" = {
    managePassword = false;
    passwordFile = "/run/agenix/alice-pw";
  };
'
check_invalid_stalwart 'search.languages cannot be combined with' '
  services.nstdl.stalwart.domains."example.com" = { };
  services.nstdl.stalwart.search.languages = [ "en-US" ];
  services.nstdl.stalwart.settings.Search.supportedLanguages."de-DE" = true;
'

# Exported devenv modules and mkPgSearch helper evaluate cleanly.
devenv_exports="$(nix eval --impure --json --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in {
    hasMkPgSearch = builtins.isFunction flake.lib.mkPgSearch;
    devenvModules = builtins.attrNames flake.devenvModules;
  }
")"
[[ "${devenv_exports}" == '{"devenvModules":["garage","paradedb"],"hasMkPgSearch":true}' ]]

nix eval --impure --raw --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
  (flake.inputs.nixpkgs.lib.nixosSystem {
    system = \"x86_64-linux\";
    modules = [
      (import "${repo_dir}/modules/nixos/profiles/core.nix")
      (import "${repo_dir}/modules/nixos/profiles/server.nix")
      (import "${repo_dir}/modules/nixos/profiles/developer.nix")
      {
        nstdl.hostName = \"raw-server\";
        system.stateVersion = \"25.11\";
      }
    ];
  }).config.networking.hostName
"

nix eval --impure --raw --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
    pkgs = import flake.inputs.nixpkgs {
      system = \"x86_64-linux\";
      config.allowUnfree = true;
    };
  in
  (flake.inputs.home-manager.lib.homeManagerConfiguration {
    inherit pkgs;
    modules = [
      flake.inputs.nix-index-database.homeModules.nix-index
      (import "${repo_dir}/modules/home-manager/profiles/developer.nix")
      {
        home.username = \"raw-user\";
        home.homeDirectory = \"/home/raw-user\";
        home.stateVersion = \"25.11\";
      }
    ];
  }).config.home.username
"

nix eval --impure --raw --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
  (flake.inputs.nix-darwin.lib.darwinSystem {
    system = \"aarch64-darwin\";
    modules = [
      (import "${repo_dir}/modules/darwin/profiles/core.nix")
      (import "${repo_dir}/modules/darwin/profiles/workstation.nix")
      (import "${repo_dir}/modules/darwin/profiles/developer.nix")
      {
        nstdl.hostName = \"raw-darwin\";
        nstdl.user.name = \"raw-user\";
        system.stateVersion = 6;
      }
    ];
  }).config.system.primaryUser
"

host_modules_check="$(nix eval --impure --json --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
    evaluated = flake.inputs.flake-parts.lib.mkFlake { inputs = flake.inputs; } {
      imports = [ flake.flakeModules.default ];
      nstdl = {
        hostModules = {
          common = [
            { nix.extraOptions = \"!include /run/agenix/nix-access-tokens\"; }
          ];
          nixos = [
            { boot.kernelParams = [ \"nstdl.test=1\" ]; }
          ];
          darwin = [
            { system.startup.chime = false; }
          ];
        };
        hosts = {
          linux-host = {
            platform = \"nixos\";
            system = \"x86_64-linux\";
            role = \"server\";
            systemStateVersion = \"26.11\";
          };
          mac-host = {
            platform = \"darwin\";
            system = \"aarch64-darwin\";
            role = \"workstation\";
            systemStateVersion = 6;
            accounts.primary = \"tester\";
          };
        };
      };
    };
  in
  {
    linuxCommon = evaluated.nixosConfigurations.linux-host.config.nix.extraOptions;
    linuxOnly = builtins.elem \"nstdl.test=1\" evaluated.nixosConfigurations.linux-host.config.boot.kernelParams;
    darwinCommon = evaluated.darwinConfigurations.mac-host.config.nix.extraOptions;
    darwinOnly = evaluated.darwinConfigurations.mac-host.config.system.startup.chime;
  }
")"
[[ "${host_modules_check}" == '{"darwinCommon":"!include /run/agenix/nix-access-tokens","darwinOnly":false,"linuxCommon":"!include /run/agenix/nix-access-tokens","linuxOnly":true}' ]]

nix eval --override-input nstdl "path:${repo_dir}" --no-write-lock-file --no-eval-cache --raw "path:${repo_dir}/example#nixosConfigurations.demo-server.config.system.build.toplevel.drvPath"

stable_override=(
  --override-input nstdl "path:${repo_dir}"
  --override-input nstdl/nixpkgs github:NixOS/nixpkgs/nixos-26.11
  --override-input nstdl/home-manager github:nix-community/home-manager/release-26.11
  --no-write-lock-file
  --no-eval-cache
)
nix eval "${stable_override[@]}" --raw "${fixture}#nixosConfigurations.test-server.config.system.build.toplevel.drvPath"
nix eval "${stable_override[@]}" --raw "${fixture}#nixosConfigurations.test-workstation.config.system.build.toplevel.drvPath"
nix eval "${stable_override[@]}" --raw "${fixture}#homeConfigurations.test-standalone.config.home.activationPackage.drvPath"
stable_fzf_enabled="$(nix eval "${stable_override[@]}" --json "${fixture}#homeConfigurations.test-standalone.config.programs.fzf.enable")"
stable_nushell_enabled="$(nix eval "${stable_override[@]}" --json "${fixture}#homeConfigurations.test-standalone.config.programs.nushell.enable")"
stable_fzf_nushell_integration="$(nix eval "${stable_override[@]}" --json "${fixture}#homeConfigurations.test-standalone.config.programs.fzf.enableNushellIntegration")"
[[ "${stable_fzf_enabled}" == "true" && "${stable_nushell_enabled}" == "true" && "${stable_fzf_nushell_integration}" == "true" ]]

if nix eval --impure --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
  (flake.inputs.nixpkgs.lib.nixosSystem {
    system = \"x86_64-linux\";
    modules = [
      (import "${repo_dir}/modules/nixos/profiles/accounts.nix")
      {
        nstdl.accounts = {
          role = \"server\";
          users.admin = {
            administrator = true;
            sshKeys = [ \"ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleKeyForTestOnly admin@test\" ];
            hashedPasswordFile = \"\${${repo_dir}/flake.nix}\";
          };
        };
        system.stateVersion = \"25.11\";
      }
    ];
  }).config.users.users.admin.hashedPasswordFile
"; then
  echo "store-context hashedPasswordFile must be rejected" >&2
  exit 1
fi

if nix eval --impure --expr "
  let
    flake = builtins.getFlake \"path:${repo_dir}\";
  in
  (flake.inputs.nixpkgs.lib.nixosSystem {
    system = \"x86_64-linux\";
    modules = [
      (import "${repo_dir}/modules/nixos/features/postgresql.nix")
      {
        services.nstdl.postgresql = {
          enable = true;
          roles.app.encrypted_password = \"test-only-not-a-secret\";
        };
        boot.loader.grub = {
          enable = true;
          devices = [ \"nodev\" ];
        };
        fileSystems.\"/\" = {
          device = \"/dev/null\";
          fsType = \"ext4\";
        };
        system.stateVersion = \"25.11\";
      }
    ];
  }).config.system.build.toplevel.drvPath
"; then
  echo "password-bearing PostgreSQL role options must be rejected" >&2
  exit 1
fi
