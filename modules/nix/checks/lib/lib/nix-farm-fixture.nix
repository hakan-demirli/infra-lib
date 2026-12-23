{ pkgs }:
let
  inherit (pkgs) lib;

  ca = pkgs.runCommand "nix-farm-test-ca" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
      -subj "/CN=nix-farm-test" \
      -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
      -keyout $out/ca.key -out $out/ca.crt
  '';

  # FOR TESTS ONLY
  signKey = "nix-farm-test-1:EgJ/VrTmZ/T1UMNv3+ZW28EIrlLe+e5kYobZGVrWuTxiOiQ9bwgI1nZMOdGr/UqWtL5jQvy1rNVHvP2uD000lg==";
  publicKey = "nix-farm-test-1:YjokPW8ICNZ2TDnRq/1KlrS+Y0L8tazVR7z9rg9NNJY=";
  storageEnvironment = pkgs.writeText "nix-farm-test-storage-environment" ''
    GARAGE_RPC_SECRET=37918eba2f0ab70792204f7ad0ba140dee252149256ceb937d429e07969255b9
    GARAGE_ADMIN_TOKEN=nix-farm-test-admin-token
  '';
  apiToken = pkgs.writeText "nix-farm-test-api-token" "nix-farm-test-token-that-has-36-characters";
in
{
  inherit signKey;

  # A build writes the boot identifier of the machine that ran it.
  job = pkgs.writeText "job.nix" ''
    {
      tag,
      seconds ? "0",
      count ? "1",
      megabytes ? "0",
      chain ? "0",
    }:
    let
      wait = if seconds == "0" then "" else "read -t ''${seconds} wait < /dev/zero; ";
      # Memory that the kernel cannot give back while the build runs.
      hold =
        if megabytes == "0" then
          ""
        else
          "x=xxxxxxxxxxxxxxxx; while [ ''${"$"}{#x} -lt 1048576 ]; do x=$x$x; done; "
          + "i=0; while [ $i -lt ''${megabytes} ]; do printf %s \"$x\" >> /dev/shm/held; i=$((i + 1)); done; ";
      one =
        index:
        derivation {
          name = "farm-''${tag}-''${toString index}";
          system = builtins.currentSystem;
          builder = "/bin/sh";
          args = [
            "-c"
            "''${hold}''${wait}read id < /proc/sys/kernel/random/boot_id; echo $id > $out"
          ];
        };
      # A build that needs the output of another build.
      after =
        input:
        derivation {
          name = "farm-''${tag}-after";
          system = builtins.currentSystem;
          builder = "/bin/sh";
          args = [
            "-c"
            "read first < ''${input}; read id < /proc/sys/kernel/random/boot_id; echo $first $id > $out"
          ];
        };
    in
    if chain == "1" then [ (after (one 0)) ] else builtins.genList one (builtins.fromJSON count)
  '';

  # A member of a farm with the scheduler on one host and the builds and the
  # storage on the others.
  member =
    { schedulerHost, builderHosts }:
    { config, ... }:
    {
      imports = [
        ../../../../system/persistent-dirs.nix
        ../../../../services/nix-farm
      ];

      services.cluster-nix-farm = {
        inherit schedulerHost builderHosts;
        storageHosts = builderHosts;
        openFirewall = true;
        ca = {
          certFile = "${ca}/ca.crt";
          keyFile = "${ca}/ca.key";
        };
        storage = {
          environmentFile = storageEnvironment;
          sizeGiB = 1;
        };
        cache = {
          apiTokenFile = apiToken;
          inherit publicKey;
        };
      };

      nix.settings = {
        experimental-features = [
          "nix-command"
          "flakes"
        ];
        substituters = lib.mkForce [ config.services.cluster-nix-farm.cacheUrl ];
      };

      virtualisation = {
        # Garage refuses to start with less than 1 GiB free, and a builder
        # takes no builds with less than 1 GiB free in the store.
        diskSize = 4096;
        writableStoreUseTmpfs = false;
      };
      boot.kernel.sysctl."vm.panic_on_oom" = 0;
      system.stateVersion = "26.05";
    };
}
