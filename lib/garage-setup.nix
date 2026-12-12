# Shared Garage 2 schema, assertions, and v2 Admin API reconciliation script
# used by both `nixosModules.garage` and `devenvModules.garage`.
lib:

let
  permissions = [
    "read"
    "write"
    "owner"
  ];

  # Garage 2.x accepts imported key IDs of at least 8 characters from this set
  # (`Key::import`); S3 bucket names are 3–63 lowercase characters.
  validKeyId = id: builtins.match "[A-Za-z0-9._-]{8,}" id != null;
  validBucket = name: builtins.match "[a-z0-9][a-z0-9.-]{1,61}[a-z0-9]" name != null;
  # Garage rejects IP addresses as bucket aliases (and Host headers matching an
  # IP are never routed to website buckets).
  validAlias = alias: validBucket alias && builtins.match "[0-9.]+" alias == null;

  bucketSubmodule = lib.types.submodule {
    options = {
      aliases = lib.mkOption {
        type = lib.types.listOf lib.types.nonEmptyStr;
        default = [ ];
        description = ''
          Additional global aliases to attach to this bucket (e.g. a `Host`
          header value for the web endpoint such as `localhost`). Applied
          additively: declared aliases are added if missing; undeclared aliases
          are left untouched.
        '';
      };

      website = {
        enable = lib.mkOption {
          type = lib.types.bool;
          default = false;
          description = ''
            Whether the web endpoint serves this bucket; requires
            `web.enable`. Applied exactly: left off, website access is
            disabled on every run, also when it was enabled over S3.
          '';
        };

        indexDocument = lib.mkOption {
          type = lib.types.nonEmptyStr;
          default = "index.html";
          description = "Object served for `/` and any path ending in `/`, relative to it. A missing one is a 404.";
        };

        errorDocument = lib.mkOption {
          type = lib.types.nullOr lib.types.nonEmptyStr;
          default = null;
          description = "Object served, with the error's status, on a 4xx for GET; null keeps Garage's plain error response.";
        };
      };

      # Garage refuses writes past a quota, counting only what a write adds:
      # overwriting an object with one no larger always succeeds.
      quotas = {
        maxSize = lib.mkOption {
          type = lib.types.nullOr lib.types.ints.positive;
          default = null;
          description = "Total size of the bucket's objects in bytes; null is unlimited.";
        };

        maxObjects = lib.mkOption {
          type = lib.types.nullOr lib.types.ints.positive;
          default = null;
          description = "Number of objects in the bucket; null is unlimited.";
        };
      };
    };
  };

  mkAssertions =
    cfg:
    let
      allAliases = lib.concatLists (map (bucket: bucket.aliases) (lib.attrValues cfg.buckets));
      allGlobalNames = lib.concatLists (
        lib.mapAttrsToList (name: bucket: [ name ] ++ bucket.aliases) cfg.buckets
      );
    in
    [
      {
        assertion = lib.all validKeyId (lib.attrNames cfg.keys);
        message = "services.nstdl.garage.keys: key IDs need at least 8 characters from [A-Za-z0-9._-].";
      }
      {
        assertion = lib.all validBucket (lib.attrNames cfg.buckets);
        message = "services.nstdl.garage.buckets: names need 3–63 characters from [a-z0-9.-], starting and ending alphanumerically.";
      }
      {
        assertion = lib.all validAlias allAliases;
        message = "services.nstdl.garage.buckets.<name>.aliases: aliases need 3–63 characters from [a-z0-9.-], starting and ending alphanumerically, and cannot be an IPv4 address.";
      }
      {
        assertion = builtins.length allGlobalNames == builtins.length (lib.unique allGlobalNames);
        message = "services.nstdl.garage.buckets: bucket names and aliases must be globally unique across all declared buckets.";
      }
      {
        assertion =
          cfg.web.enable || lib.all (bucket: !bucket.website.enable) (lib.attrValues cfg.buckets);
        message = "services.nstdl.garage.buckets.<name>.website.enable requires services.nstdl.garage.web.enable.";
      }
      {
        assertion = lib.all (
          key: lib.all (bucket: cfg.buckets ? ${bucket}) (lib.attrNames key.allow)
        ) (lib.attrValues cfg.keys);
        message = "services.nstdl.garage.keys.<id>.allow may only name buckets declared in services.nstdl.garage.buckets.";
      }
    ];

  # Garage rejects documents alongside `enabled = false`. Otherwise every field
  # is sent, overwriting what an owner key may have set over S3
  # `PutBucketWebsite`: a null errorDocument clears one, and an omitted
  # routingRules would keep the existing rules.
  websiteAccess =
    website:
    if website.enable then
      {
        enabled = true;
        inherit (website) indexDocument errorDocument;
        routingRules = [ ];
      }
    else
      { enabled = false; };

  # Generates a bash script that reconciles declared buckets, global aliases,
  # website settings, quotas, keys, and bucket-key grants over Garage's v2
  # Admin API. Secrets are read strictly from files (never argv/env).
  mkReconcileScript =
    {
      adminApi,
      adminTokenPathExpr,
      buckets,
      keys,
      keySecretPathExpr,
      runtimeDirExpr ? null,
      waitForHealth ? true,
    }:
    let
      aliasScript = alias: ''
        if ! jq -e --arg alias ${lib.escapeShellArg alias} '(.globalAliases // []) | index($alias) != null' "$response" >/dev/null; then
          jq -n --arg id "$bucket_id" --arg alias ${lib.escapeShellArg alias} \
            '{bucketId: $id, globalAlias: $alias}' | post /v2/AddBucketAlias
        fi
      '';

      # Both branches leave the bucket's info in $response (CreateBucket and
      # AddBucketAlias return the same shape as GetBucketInfo). Like key
      # permissions, website access and quotas are written on every run rather
      # than diffed; a null quota clears it.
      bucketScript =
        name:
        ''
          if ! get "/v2/GetBucketInfo?globalAlias=${name}"; then
            jq -n --arg alias ${lib.escapeShellArg name} '{globalAlias: $alias}' | post /v2/CreateBucket
          fi
          bucket_id=$(jq -r .id "$response")
        ''
        + lib.concatMapStrings aliasScript buckets.${name}.aliases
        + ''
          printf '%s' ${
            lib.escapeShellArg (
              builtins.toJSON {
                websiteAccess = websiteAccess buckets.${name}.website;
                inherit (buckets.${name}) quotas;
              }
            )
          } | post "/v2/UpdateBucket?id=$bucket_id"
        '';

      keyScript =
        id: key:
        let
          secret = keySecretPathExpr id key;
          grant =
            bucket:
            let
              granted = key.allow.${bucket} or [ ];
              flags = value: lib.genAttrs permissions (permission: lib.elem permission granted == value);
            in
            ''
              get "/v2/GetBucketInfo?globalAlias=${bucket}"
              bucket_id=$(jq -r .id "$response")
              change_permissions AllowBucketKey "$bucket_id" ${lib.escapeShellArg id} ${lib.escapeShellArg (builtins.toJSON (flags true))}
              change_permissions DenyBucketKey "$bucket_id" ${lib.escapeShellArg id} ${lib.escapeShellArg (builtins.toJSON (flags false))}
            '';
        in
        ''
          if get "/v2/GetKeyInfo?id=${id}&showSecretKey=true"; then
            if [ "$(jq -r --rawfile secret ${secret} '.secretAccessKey == ($secret | rtrimstr("\n"))' "$response")" != true ]; then
              echo "Garage key '${id}' exists with a different secret. Garage never forgets a key ID (a deleted key stays" \
                "as a tombstone and blocks re-import), so a new secret needs a new key ID." >&2
              exit 1
            fi
          else
            jq -n --arg id ${lib.escapeShellArg id} --rawfile secret ${secret} \
              '{accessKeyId: $id, name: $id, secretAccessKey: ($secret | rtrimstr("\n"))}' | post /v2/ImportKey
          fi
        ''
        + lib.concatMapStrings grant (lib.attrNames buckets);

      workDirSetup =
        if runtimeDirExpr != null then
          ''
            curlrc=${runtimeDirExpr}/curlrc
            response=${runtimeDirExpr}/response
            trap 'rm -f "$curlrc" "$response"' EXIT
          ''
        else
          ''
            work_dir=$(mktemp -d)
            curlrc="$work_dir/curlrc"
            response="$work_dir/response"
            trap 'rm -rf "$work_dir"' EXIT
          '';
    in
    ''
      set -euo pipefail
      ${workDirSetup}
      (umask 077; printf 'header = "Authorization: Bearer %s"\n' "$(tr -d '\n' < ${adminTokenPathExpr})" > "$curlrc")

      # Leaves the body in $response; fails on anything but 2xx or 404.
      get() {
        local status
        status=$(curl -sS -K "$curlrc" -o "$response" -w '%{http_code}' "${adminApi}$1")
        case "$status" in
          2??) return 0 ;;
          404) return 1 ;;
          *) echo "GET $1: HTTP $status: $(cat "$response")" >&2; exit 1 ;;
        esac
      }
      post() {
        local status
        status=$(curl -sS -K "$curlrc" -o "$response" -w '%{http_code}' \
          -H 'Content-Type: application/json' --data-binary @- "${adminApi}$1")
        case "$status" in
          2??) ;;
          *) echo "POST $1: HTTP $status: $(cat "$response")" >&2; exit 1 ;;
        esac
      }

      # ENDPOINT BUCKET_ID KEY_ID FLAGS: sets (Allow) or clears (Deny) the flags that are true.
      change_permissions() {
        jq -n --arg bucket "$2" --arg key "$3" --argjson flags "$4" \
          '{bucketId: $bucket, accessKeyId: $key, permissions: $flags}' | post "/v2/$1"
      }
    ''
    + lib.optionalString waitForHealth ''
      until curl -sf -o /dev/null "${adminApi}/health"; do sleep 1; done
    ''
    + lib.concatMapStrings bucketScript (lib.attrNames buckets)
    + lib.concatStrings (lib.mapAttrsToList keyScript keys);
in
{
  inherit
    permissions
    validKeyId
    validBucket
    validAlias
    bucketSubmodule
    mkAssertions
    mkReconcileScript
    ;
}
