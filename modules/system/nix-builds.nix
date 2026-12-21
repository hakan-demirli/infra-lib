{
  config,
  lib,
  pkgs,
  host ? null,
  ...
}:
let
  cfg = config.system.nixBuilds;
  hardware = import ../lib/hardware.nix;
  spec = if host == null then null else host.nix_builds or null;
  directory = "/run/nix-builds";

  # The client names its build in the first line. After that line the
  # connection carries the protocol of the Nix daemon.
  startBuild = pkgs.writeShellApplication {
    name = "nix-build-start";
    runtimeInputs = [ config.nix.package ];
    text = ''
      IFS= read -r name
      if [[ ! $name =~ ^[A-Za-z0-9._-]{1,128}$ ]]; then
        echo "nix-build-start: the client sent no usable name for its build" >&2
        exit 64
      fi
      printf '%s' "$name" > ${directory}/units/"$1"
      exec nix-daemon --stdio
    '';
  };

  reportBuild = pkgs.writeShellApplication {
    name = "nix-build-report";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gawk
    ];
    text = ''
      [[ -e ${directory}/units/$1 ]] || exit 0
      name=$(< ${directory}/units/"$1")
      rm -f ${directory}/units/"$1"
      cgroup=/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup)
      umask 027
      # A client that is gone does not read its result.
      find ${directory}/results -type f -mmin +10 -delete
      printf '{"result":"%s","memory_peak":%s,"cpu_usec":%s}\n' \
        "$SERVICE_RESULT" "$(< "$cgroup/memory.peak")" "$(awk '/^usage_usec /{print $2}' "$cgroup/cpu.stat")" \
        > ${directory}/results/."$name"
      mv ${directory}/results/."$name" ${directory}/results/"$name"
    '';
  };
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
    buildSocket = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "${directory}/socket";
      description = ''
        Socket that gives each connection a Nix daemon in a unit of its own,
        so the kernel counts and limits one build apart from the others.
        The client sends a name and a line end first. When the build is
        over, the file of that name in buildResults says how the unit
        ended, the most memory it held and the CPU time it took.
      '';
    };
    buildResults = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "${directory}/results";
      description = "Directory of the results of the builds on buildSocket.";
    };
    buildSocketGroup = lib.mkOption {
      type = lib.types.str;
      default = "root";
      description = "Group that can use buildSocket. Its members control the Nix store.";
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

    systemd = {
      slices.builds-nix = {
        description = "Nix builds";
        sliceConfig = {
          MemoryMax = "${toString cfg.memoryMib}M";
          MemorySwapMax = 0;
        };
      };

      services = {
        nix-daemon.serviceConfig = {
          Slice = "builds-nix.slice";
          LimitNPROC = cfg.tasksPerBuild;
          OOMPolicy = "continue";
        };

        "nix-build@" = {
          description = "Nix build %i";
          unitConfig.CollectMode = "inactive-or-failed";
          inherit (config.systemd.services.nix-daemon) path;
          environment = removeAttrs config.systemd.services.nix-daemon.environment [ "PATH" ];
          serviceConfig = {
            Slice = "builds-nix.slice";
            ExecStart = "${lib.getExe startBuild} %i";
            ExecStopPost = "${lib.getExe reportBuild} %i";
            StandardInput = "socket";
            StandardOutput = "socket";
            StandardError = "journal";
            MemoryMax = "${toString cfg.memoryMib}M";
            MemorySwapMax = 0;
            TasksMax = cfg.tasksPerBuild;
            OOMPolicy = "kill";
          };
        };
      };

      sockets.nix-build = {
        description = "Nix daemon for one build";
        wantedBy = [ "sockets.target" ];
        socketConfig = {
          ListenStream = cfg.buildSocket;
          Accept = true;
          SocketGroup = cfg.buildSocketGroup;
          SocketMode = "0660";
          MaxConnections = 1024;
        };
      };

      tmpfiles.rules = [
        "d ${directory} 0755 root root -"
        "d ${directory}/units 0700 root root -"
        "d ${cfg.buildResults} 2750 root ${cfg.buildSocketGroup} -"
      ];
    };
  };
}
