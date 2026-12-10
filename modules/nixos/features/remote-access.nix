{ lib, ... }:
{
  services.openssh = {
    enable = true;
    openFirewall = true;
    # Drop legacy RSA while keeping Ed25519 alongside hybrid ML-DSA-44+Ed25519
    # for pre-10.6 clients.
    hostKeys = lib.mkDefault [
      {
        type = "mldsa44-ed25519";
        path = "/etc/ssh/ssh_host_mldsa44_ed25519_key";
      }
      {
        type = "ed25519";
        path = "/etc/ssh/ssh_host_ed25519_key";
      }
    ];
    settings = {
      PasswordAuthentication = lib.mkDefault false;
      KbdInteractiveAuthentication = lib.mkDefault false;
      PermitRootLogin = lib.mkDefault "prohibit-password";
    };
  };
}
