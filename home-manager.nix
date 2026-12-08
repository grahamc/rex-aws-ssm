self:
{
  config,
  lib,
  pkgs,
  ...
}:

let
  cfg = config.programs.rexssm;
in
{
  options.programs.rexssm = {
    enable = lib.mkEnableOption "rexssm, AWS SSM connections for Rex";

    package = lib.mkOption {
      type = lib.types.package;
      default = self.packages.${pkgs.stdenv.hostPlatform.system}.default;
      defaultText = lib.literalExpression "rexssm.packages.\${system}.default";
      description = "The rexssm package to use.";
    };

    sshInclude = lib.mkOption {
      type = lib.types.bool;
      default = config.programs.ssh.enable;
      defaultText = lib.literalExpression "config.programs.ssh.enable";
      description = ''
        Include the ssh config that rexssm writes in the ssh config that
        Home Manager writes.
      '';
    };
  };

  config = lib.mkIf cfg.enable {
    home.packages = [ cfg.package ];

    # Lets init.lua load the plugin with require("rexssm").
    xdg.configFile."rex/rexssm.lua".source = "${cfg.package}/share/rex/lua/rexssm.lua";

    programs.ssh.includes = lib.mkIf cfg.sshInclude [
      "${config.xdg.stateHome}/rexssm/ssh_config"
    ];
  };
}
