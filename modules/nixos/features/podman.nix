{ lib, ... }:
{
  virtualisation = {
    containers = {
      enable = true;
      policy = {
        default = [ { type = "reject"; } ];
        transports = {
          docker = {
            "docker.io" = [ { type = "insecureAcceptAnything"; } ];
            "quay.io" = [ { type = "insecureAcceptAnything"; } ];
          };
          docker-daemon."" = [ { type = "insecureAcceptAnything"; } ];
        };
      };
    };

    podman = {
      enable = true;
      defaultNetwork.settings.dns_enabled = true;
      autoPrune.enable = lib.mkDefault true;
    };
  };
}
