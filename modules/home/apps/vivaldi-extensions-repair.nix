# Repair Vivaldi Web Store extensions when Default/Extensions is missing but
# Preferences (+ optionally extensions_crx_cache) remain — typical after an old
# restic restore that excluded the Extensions tree.
{
  pkgs,
  ...
}:

{
  home.packages = [ pkgs.vivaldi-extensions-repair ];
}
