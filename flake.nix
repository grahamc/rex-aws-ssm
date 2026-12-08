{
  description = "rexssm: connect Rex to machines in AWS through AWS Systems Manager";

  inputs.nixpkgs.url = "https://flakehub.com/f/NixOS/nixpkgs/0.1";

  outputs =
    { self, nixpkgs }:
    let
      systems = [
        "aarch64-darwin"
        "x86_64-darwin"
        "aarch64-linux"
        "x86_64-linux"
      ];
      forAllSystems = f: nixpkgs.lib.genAttrs systems (system: f nixpkgs.legacyPackages.${system});
    in
    {
      packages = forAllSystems (pkgs: rec {
        rexssm = pkgs.callPackage ./package.nix { };
        default = rexssm;
      });

      homeManagerModules = rec {
        rexssm = import ./home-manager.nix self;
        default = rexssm;
      };

      checks = forAllSystems (pkgs: {
        package = self.packages.${pkgs.stdenv.hostPlatform.system}.default;

        lint =
          pkgs.runCommand "rexssm-lint"
            {
              nativeBuildInputs = [
                pkgs.shellcheck
                pkgs.lua5_1
              ];
            }
            ''
              cd ${./.}
              shellcheck bin/rexssm
              mkdir -p "$TMPDIR/unit"
              TEST_TMP="$TMPDIR/unit" lua tests/unit.lua
              touch $out
            '';
      });

      devShells = forAllSystems (pkgs: {
        default = pkgs.mkShell {
          packages = [
            pkgs.awscli2
            pkgs.ssm-session-manager-plugin
            pkgs.shellcheck
            pkgs.lua5_1
            pkgs.stylua
          ];
        };
      });

      formatter = forAllSystems (pkgs: pkgs.nixfmt-rfc-style);
    };
}
