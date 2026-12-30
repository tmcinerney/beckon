{ pkgs, ... }:
{
  # Use the system Xcode SDK to build the app. Lua runs the Rex script fixtures.
  packages = [ pkgs.lua5_3 ];
  env.BECKON_TEST_LUA = "${pkgs.lua5_3}/bin/lua";

  git-hooks.hooks = {
    nixfmt.enable = true;
    swift-package = {
      enable = true;
      name = "Check Swift package targets";
      files = "^swift/.*[.]swift$";
      entry = "./swift/run-swift package describe";
      pass_filenames = false;
    };
  };
}
