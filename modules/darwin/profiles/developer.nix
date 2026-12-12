{ pkgs, ... }:
{
  environment.systemPackages = with pkgs; [
    devenv
    git
    jq
    nh
    nix-tree
    ripgrep
  ];
}
