{
  config,
  lib,
  host ? null,
  ...
}:
let
  cfg = config.system.nixBuilds;
  hardware = import ../lib/hardware.nix;
  spec = if host == null then null else host.nix_builds or null;
in
{
  options.system.nixBuilds = {
    enable = lib.mkOption {
      type = lib.types.bool;
      default = spec != null;
      description = "Run the Nix daemon and its builds in builds.slice with a memory limit.";
    };
    jobs = lib.mkOption (
      {
        type = lib.types.ints.positive;
        description = "Builds that one client runs at the same time.";
      }
      // lib.optionalAttrs (spec != null) { default = spec.jobs; }
    );
    cores = lib.mkOption (
      {
        type = lib.types.ints.positive;
        description = "CPUs that one build uses. The default shares the logical CPUs between the jobs.";
      }
      // lib.optionalAttrs (host != null && host ? hardware) {
        default = lib.max 1 (hardware.logicalCpus host.hardware / cfg.jobs);
      }
    );
    maxCores = lib.mkOption {
      type = lib.types.ints.positive;
      default = lib.max cfg.cores (
        if host != null && host ? hardware then
          lib.min (hardware.logicalCpus host.hardware) (cfg.memoryMib / 1024)
        else
          cfg.cores
      );
      defaultText = lib.literalMD "one CPU for each GiB of `memoryMib`, at most the logical CPUs of the host and at least `cores`";
      description = ''
        CPUs that a build of the farm uses while no other build of the farm
        runs on the host. A compiler process can take a GiB, so more CPUs
        than GiB of memory make the kernel kill the build.
      '';
    };
    memoryMib = lib.mkOption (
      {
        type = lib.types.ints.positive;
        description = ''
          Memory that all builds cannot exceed together. The kernel kills
          a build over the limit; the daemon and the other builds continue.
          The builds get no swap: a build that fills swap pushes the other
          builds out of memory first, and the kernel then kills them too.
        '';
      }
      // lib.optionalAttrs (spec != null) { default = spec.memory_mib; }
    );
    tasksPerBuild = lib.mkOption {
      type = lib.types.ints.positive;
      default = 16384;
      description = ''
        Processes and threads that one build can have. Each build has its
        own user and the kernel counts for each user, so a build that
        forks without end stops at this number and the other builds
        continue.
      '';
    };
    evaluationMemoryMib = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = if spec == null then null else spec.evaluation_memory_mib or null;
      description = ''
        Memory that the CI agent of the host cannot exceed when it
        evaluates. Null: the host runs no agent.
      '';
    };
  };

  imports = [ ./builds-slice.nix ];

  config = lib.mkIf cfg.enable {
    system.buildsSlice.enable = true;

    nix = {
      # A build with the idle policy gets no CPU on a busy host and CI then
      # kills it as silent; the weight of builds.slice always leaves it a share.
      daemonCPUSchedPolicy = "other";
      settings = {
        max-jobs = cfg.jobs;
        inherit (cfg) cores;
      };
    };

    systemd.services.nix-daemon.serviceConfig = {
      Slice = "builds.slice";
      MemoryMax = "${toString cfg.memoryMib}M";
      MemorySwapMax = 0;
      LimitNPROC = cfg.tasksPerBuild;
      OOMPolicy = "continue";
    };
  };
}
