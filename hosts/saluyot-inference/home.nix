{ pkgs, ... }:
{
  # Bootstrap tools only. Do not take over the user's existing dotfiles or inference jobs.
  home.stateVersion = "26.11";
  home.packages = with pkgs; [
    btop
    git
    jq
    ripgrep
    tmux
  ];
}
