{ pkgs, ... }:
{
  environment.systemPackages = with pkgs; [
    devenv
    git
    jq
    nix-tree
    ripgrep
  ];
}
