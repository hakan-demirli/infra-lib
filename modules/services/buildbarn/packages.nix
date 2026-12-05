{
  lib,
  stdenvNoCC,
  fetchurl,
  buildGoModule,
  runCommand,
  pkgsStatic,
}:
let
  inherit (stdenvNoCC.hostPlatform) system;

  arch =
    {
      x86_64-linux = "amd64";
      aarch64-linux = "arm64";
    }
    .${system} or (throw "buildbarn: no release binaries for ${system}");

  release =
    {
      repo,
      tag,
      binaries,
    }:
    stdenvNoCC.mkDerivation {
      pname = repo;
      version = tag;
      dontUnpack = true;
      installPhase = lib.concatStrings (
        lib.mapAttrsToList (name: hashes: ''
          install -Dm755 ${
            fetchurl {
              url = "https://github.com/buildbarn/${repo}/releases/download/${tag}/${name}.linux_${arch}";
              hash = hashes.${arch};
            }
          } $out/bin/${name}
        '') binaries
      );
      meta = {
        description = "Buildbarn ${repo}";
        homepage = "https://github.com/buildbarn/${repo}";
        license = lib.licenses.asl20;
        sourceProvenance = [ lib.sourceTypes.binaryNativeCode ];
        platforms = [
          "x86_64-linux"
          "aarch64-linux"
        ];
      };
    };
in
{
  storage = release {
    repo = "bb-storage";
    tag = "20261204T144057Z-12a331c";
    binaries.bb_storage = {
      amd64 = "sha256-kL4TPR2Xi5ZGOZ4xgYobQK3kkFOEvHuA87Qmgeh3FJY=";
      arm64 = "sha256-PSBbkZh64YEKBnJyf9E4w68lW0Fi4cjoKC6ExCxp/YI=";
    };
  };

  remoteExecution = release {
    repo = "bb-remote-execution";
    tag = "20261202T030239Z-48fc8b7";
    binaries = {
      bb_runner = {
        amd64 = "sha256-t4cnF61a5ZONL/z9R2X5IcWFT6w4wb4B3x5/NAEulyE=";
        arm64 = "sha256-tZO+vA82r8gwFjtqPAHXrSGTOfGru/QQd6TouDAsGS8=";
      };
      bb_scheduler = {
        amd64 = "sha256-Uccth8M9i052zVSxAifODoXkJOwoNgUgeUcjDg8pcDo=";
        arm64 = "sha256-+TXecjtvu67iFRjPnq4+OhJjLRm7tnZiVk+8uxQ1mb4=";
      };
      bb_worker = {
        amd64 = "sha256-KWXN23W7tScNvSRLbiFkptLTjsUhMiMi1sIQZWb3qNc=";
        arm64 = "sha256-gwumXYTs7AzMqQOZmYddkAmbtTvsp9nI1yVg/wzx9KA=";
      };
    };
  };

  runnerUserland = runCommand "buildbarn-runner-userland" { } ''
    mkdir -p $out/bin
    cp ${lib.getExe pkgsStatic.bash} $out/bin/bash
    ln -s bash $out/bin/sh
    cp -P ${pkgsStatic.coreutils}/bin/* $out/bin/
    cp ${lib.getExe (pkgsStatic.gnutar.override { aclSupport = false; })} $out/bin/tar
    cp ${lib.getExe pkgsStatic.gzip} $out/bin/gzip
  '';

  affinityRouter = buildGoModule {
    pname = "bb-affinity-router";
    version = "0.1.0";
    src = ./router;
    vendorHash = "sha256-dhOYiuoLit9LrwQQ+YLJoP27UtEim/T4Lys9e7wRpzw=";
    env.CGO_ENABLED = 0;
    ldflags = [
      "-s"
      "-w"
    ];
    meta = {
      description = "Buildbarn action router that keeps stateful actions on one worker host";
      license = lib.licenses.cc-by-40;
      mainProgram = "bb_affinity_router";
      platforms = lib.platforms.linux;
    };
  };
}
