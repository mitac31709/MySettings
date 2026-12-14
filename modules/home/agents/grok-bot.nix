# Grok Bot desktop agent (installed on-demand; background autostart disabled
# to avoid permanent Electron CPU/memory draw at idle).
{ pkgs, ... }:

{
  home.packages = [ pkgs.grok-bot ];
}
