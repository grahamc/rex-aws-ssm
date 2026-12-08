{
  lib,
  stdenvNoCC,
  makeWrapper,
  awscli2,
  ssm-session-manager-plugin,
  openssh,
  coreutils,
  gawk,
  gnugrep,
  gnused,
}:

stdenvNoCC.mkDerivation {
  pname = "rexssm";
  version = "0.1.0";

  src = lib.fileset.toSource {
    root = ./.;
    fileset = lib.fileset.unions [
      ./bin
      ./lua
    ];
  };

  nativeBuildInputs = [ makeWrapper ];

  installPhase = ''
    runHook preInstall

    install -Dm755 bin/rexssm $out/bin/rexssm
    # Prefer the system ssh: it reads the same ~/.ssh/config options that Rex's
    # ssh reads, such as UseKeychain on macOS.
    wrapProgram $out/bin/rexssm \
      --prefix PATH : ${
        lib.makeBinPath [
          awscli2
          ssm-session-manager-plugin
        ]
      } \
      --suffix PATH : ${
        lib.makeBinPath [
          openssh
          coreutils
          gawk
          gnugrep
          gnused
        ]
      }

    install -Dm644 lua/rexssm.lua $out/share/rex/lua/rexssm.lua
    substituteInPlace $out/share/rex/lua/rexssm.lua \
      --replace-fail '"@rexssm@"' "\"$out/bin/rexssm\""

    runHook postInstall
  '';

  meta = {
    description = "Connect Rex to machines in AWS through AWS Systems Manager";
    mainProgram = "rexssm";
    platforms = lib.platforms.unix;
  };
}
