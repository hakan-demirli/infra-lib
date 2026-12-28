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

  # The Nix daemon of a build gets what the Nix daemon of the host gets.
  daemonEnvironment = lib.concatStringsSep "\n" (
    lib.mapAttrsToList (name: value: "export ${name}=${lib.escapeShellArg (toString value)}") (
      lib.filterAttrs (_: value: value != null) config.systemd.services.nix-daemon.environment
    )
  );

  # The kernel ends a build over its memory only when it can free no more.
  # A build that fills its memory with its own data leaves no memory for the
  # pages of its programs: the kernel frees them and reads them again without
  # end, the build does no work, and the kernel does not end it. After this
  # time in that condition, the room ends the build as one over its memory.
  stallSeconds = 30;

  # Ends the build of a control group that stays at its own limit with almost
  # no pages of files left that the kernel can free. Its status is 0 only then.
  stallWatch = pkgs.writeCBin "nix-build-stall" ''
    #include <errno.h>
    #include <fcntl.h>
    #include <poll.h>
    #include <stdio.h>
    #include <stdlib.h>
    #include <string.h>
    #include <time.h>
    #include <unistd.h>

    static int opened(const char *cgroup, const char *file, int flags)
    {
        char path[4096];
        snprintf(path, sizeof path, "%s/%s", cgroup, file);
        return open(path, flags | O_CLOEXEC);
    }

    /* The text of a file of the control group. */
    static const char *text(const char *cgroup, const char *file)
    {
        static char said[8192];
        int fd = opened(cgroup, file, O_RDONLY);
        ssize_t size = fd < 0 ? -1 : read(fd, said, sizeof said - 1);
        if (fd >= 0)
            close(fd);
        said[size < 0 ? 0 : size] = 0;
        return said;
    }

    /* The number after a name at the start of a line. 0: no such line. */
    static long long field(const char *said, const char *name)
    {
        size_t length = strlen(name);
        for (const char *line = said; line && *line; line = strchr(line, '\n'), line = line ? line + 1 : line)
            if (strncmp(line, name, length) == 0 && line[length] == ' ')
                return atoll(line + length + 1);
        return 0;
    }

    static long long now(void)
    {
        struct timespec at;
        clock_gettime(CLOCK_MONOTONIC, &at);
        return at.tv_sec;
    }

    int main(int argc, char **argv)
    {
        if (argc != 3) {
            fprintf(stderr, "usage: %s CONTROL-GROUP SECONDS\n", argv[0]);
            return 64;
        }
        const char *cgroup = argv[1];
        long long seconds = atoll(argv[2]);

        /* The kernel gives an event each time that the control group is at its own limit. */
        int events = opened(cgroup, "memory.events.local", O_RDONLY);
        if (events < 0) {
            perror("nix-build-stall: memory.events.local");
            return 1;
        }
        char seen[512];
        if (read(events, seen, sizeof seen) < 0)
            return 1;

        long long since = 0;
        for (;;) {
            struct pollfd watched = {.fd = events, .events = POLLPRI};
            int ready = poll(&watched, 1, 2000);
            if (ready < 0 && errno == EINTR)
                continue;
            if (ready < 0)
                return 1;
            if (ready == 0) {
                since = 0;
                continue;
            }
            /* The next event comes after a read. An error: the control group is gone. */
            if (lseek(events, 0, SEEK_SET) < 0 || read(events, seen, sizeof seen) <= 0)
                return 1;

            long long most = atoll(text(cgroup, "memory.max"));
            long long held = atoll(text(cgroup, "memory.current"));
            const char *stat = text(cgroup, "memory.stat");
            long long files = field(stat, "inactive_file") + field(stat, "active_file");
            /* At its limit, with almost no file pages left that the kernel can free. */
            if (most > 0 && held >= most / 16 * 15 && files < most / 32) {
                if (since == 0)
                    since = now();
                if (now() - since >= seconds) {
                    int kill = opened(cgroup, "cgroup.kill", O_WRONLY);
                    if (kill < 0 || write(kill, "1", 1) < 0) {
                        perror("nix-build-stall: cgroup.kill");
                        return 1;
                    }
                    fprintf(stderr,
                            "nix-build-stall: %s was at its limit of %lld bytes for %lld seconds with %lld bytes of files left to free, the build ends\n",
                            cgroup, most, seconds, files);
                    return 0;
                }
            } else {
                since = 0;
            }
            sleep(1);
        }
    }
  '';

  # One build in a room. The client names its build and the memory of the
  # build in the first line. After that line the connection carries the
  # protocol of the Nix daemon.
  roomBuild = pkgs.writeShellApplication {
    name = "nix-build-room-build";
    runtimeInputs = [
      pkgs.coreutils
      pkgs.findutils
      pkgs.gawk
    ];
    text = ''
      room=$1
      if ! IFS=' ' read -r -t 30 name memory; then
        echo "nix-build-room: the client sent no line" >&2
        exit 64
      fi
      if [[ ! $name =~ ^[A-Za-z0-9._-]{1,128}$ || ! $memory =~ ^[0-9]{1,15}$ ]]; then
        echo "nix-build-room: the client sent no usable name and memory for its build" >&2
        exit 64
      fi

      # The kernel counts the build apart from the others of the room, and
      # ends all of it when it takes more than its memory.
      cgroup=$room/build-$name
      mkdir "$cgroup"
      echo "$memory" > "$cgroup/memory.max"
      echo 0 > "$cgroup/memory.swap.max"
      echo 1 > "$cgroup/memory.oom.group"

      ${stallWatch}/bin/nix-build-stall "$cgroup" ${toString stallSeconds} < /dev/null > /dev/null &
      watch=$!

      status=0
      (
        echo "$BASHPID" > "$cgroup/cgroup.procs" || exit 70
        echo 0 > /proc/self/oom_score_adj || exit 70
        ${daemonEnvironment}
        ulimit -n 1048576
        # Each build has its own user and the kernel counts for each user.
        ulimit -u ${toString cfg.tasksPerBuild}
        # The resource manager of the room does not see this process: it ends with the room.
        exec ${pkgs.util-linux}/bin/setpriv --pdeathsig KILL ${config.nix.package}/bin/nix-daemon --stdio
      ) || status=$?
      # The client reads the end of its connection now, and its result after that.
      exec <&- >&-

      kill "$watch" 2> /dev/null || true
      stalled=no
      if wait "$watch"; then
        stalled=yes
      fi

      # The kernel counts for the build only the times that its own limit left no memory.
      peak=$(< "$cgroup/memory.peak")
      hits=$(awk '/^oom /{print $2}' "$cgroup/memory.events.local")
      kills=$(awk '/^oom_kill /{print $2}' "$cgroup/memory.events")
      cpu=$(awk '/^usage_usec /{print $2}' "$cgroup/cpu.stat")
      if [[ $stalled == yes ]]; then
        # A build that the watch ended is a build over its memory.
        result=oom-kill
        hits=$(awk '/^max /{print $2}' "$cgroup/memory.events.local")
      elif ((kills > 0)); then
        result=oom-kill
      elif ((status == 0)); then
        result=success
      else
        result=failure
      fi
      umask 027
      # A client that is gone does not read its result.
      find ${cfg.buildResults} -type f -mmin +10 -delete
      printf '{"result":"%s","memory_peak":%s,"memory_limit_hits":%s,"cpu_usec":%s}\n' \
        "$result" "$peak" "$hits" "$cpu" > ${cfg.buildResults}/."$name"
      mv ${cfg.buildResults}/."$name" ${cfg.buildResults}/"$name"

      # A process that the build left behind keeps the kernel from the removal.
      echo 1 > "$cgroup/cgroup.kill"
      for _ in $(seq 50); do
        if rmdir "$cgroup" 2> /dev/null; then
          break
        fi
        sleep 0.1
      done
    '';
  };

  # The end of a room: its builds, their control groups and its directory.
  # The room runs it when it ends, and the resource manager when it ended the room.
  roomEnd = pkgs.writeShellApplication {
    name = "nix-build-room-end";
    runtimeInputs = [ pkgs.coreutils ];
    text = ''
      if [[ $# -ne 1 || ! $1 =~ ^[0-9]{1,18}$ ]]; then
        echo "usage: nix-build-room-end ID" >&2
        exit 64
      fi
      directory=${cfg.rooms}/$1
      if [[ -r $directory/cgroup ]]; then
        cgroup=$(< "$directory/cgroup")
        for build in "$cgroup"/build-*; do
          if [[ ! -d $build ]]; then
            continue
          fi
          echo 1 > "$build/cgroup.kill" 2> /dev/null || true
          for _ in $(seq 50); do
            if rmdir "$build" 2> /dev/null; then
              break
            fi
            sleep 0.1
          done
        done
      fi
      rm -rf "$directory"
    '';
  };

  # A room: a share of the host that a resource manager gave for builds. Each
  # connection to its socket is one build.
  room = pkgs.writeShellApplication {
    name = "nix-build-room";
    runtimeInputs = [
      pkgs.coreutils
      config.systemd.package
    ];
    text = ''
      if [[ $# -ne 4 || ! $1 =~ ^[0-9]{1,18}$ || ! $2 =~ ^[0-9]{1,15}$ || ! $3 =~ ^[0-9]{1,4}$ || $4 != /sys/fs/cgroup/* || ! -d $4 ]]; then
        echo "usage: nix-build-room ID MEMORY-BYTES CPUS CONTROL-GROUP" >&2
        exit 64
      fi
      id=$1 memory=$2 cpus=$3 cgroup=$4

      # When the room has no memory left, the kernel ends a build and not the room.
      echo -1000 > /proc/self/oom_score_adj

      # The control group of the room gives its children the memory controller.
      if [[ " $(< "$cgroup/cgroup.subtree_control") " != *" memory "* ]]; then
        echo +memory > "$cgroup/cgroup.subtree_control"
      fi

      directory=${cfg.rooms}/$id
      listener=
      leave() {
        if [[ -n $listener ]]; then
          kill "$listener" 2> /dev/null || true
          wait "$listener" 2> /dev/null || true
        fi
        ${lib.getExe roomEnd} "$id" || true
      }
      trap leave EXIT
      trap 'exit 0' TERM INT

      # The builder of the host takes the room when it has a socket, so the
      # size comes first, and the socket gets its name when the group can use it.
      rm -rf "$directory"
      install -d -m 2750 -g ${cfg.buildSocketGroup} "$directory"
      echo "$cgroup" > "$directory/cgroup"
      echo "$memory $cpus" > "$directory/size"
      systemd-socket-activate --accept --inetd --listen="$directory/listening" ${lib.getExe roomBuild} "$cgroup" &
      listener=$!
      for _ in $(seq 100); do
        if [[ -S $directory/listening ]]; then
          break
        fi
        sleep 0.1
      done
      chmod 0660 "$directory/listening"
      mv "$directory/listening" "$directory/socket"
      wait "$listener"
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
        description = "Builds that one client of the Nix daemon of the host runs at the same time.";
      }
      // lib.optionalAttrs (spec != null) { default = spec.jobs; }
    );
    cores = lib.mkOption (
      {
        type = lib.types.ints.positive;
        description = "CPUs that one build of the Nix daemon of the host uses. The default shares the logical CPUs between the jobs.";
      }
      // lib.optionalAttrs (host != null && host ? hardware) {
        default = lib.max 1 (hardware.logicalCpus host.hardware / cfg.jobs);
      }
    );
    memoryMib = lib.mkOption (
      {
        type = lib.types.ints.positive;
        description = ''
          Memory that the Nix daemon of the host and its builds cannot exceed
          together. The kernel kills a build over the limit; the daemon and
          the other builds continue. The builds get no swap: a build that
          fills swap pushes the other builds out of memory first, and the
          kernel then kills them too. A build of the farm is not in this
          limit: it runs in a room.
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
    rooms = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "${directory}/rooms";
      description = ''
        Directory of the rooms of the host. A room is a share of the host
        that a resource manager gave for builds. The resource manager
        starts nix-build-room with the id of the room, the memory of its
        builds in bytes, its CPUs, and the control group of the room: one
        that limits the memory of the room, has no process of its own, and
        has the program in a child. The room keeps a directory of its id
        here with its socket, and each connection to the socket gets a Nix
        daemon in a control group of its own below the one of the room. The
        client sends the name of its build, the memory of the build in
        bytes and a line end first. The kernel ends a build alone when it
        takes more. When the build is over, the file of its name in
        buildResults says how it ended, the most memory it held, how many
        times its own limit left it no memory, and the CPU time it took.
        nix-build-room-end with the id ends what a room left behind.
      '';
    };
    roomMemoryMostMib = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "Memory that the builds of one room of the host can have at most. Null: the host has no resource manager that gives rooms.";
    };
    roomCpusMost = lib.mkOption {
      type = lib.types.nullOr lib.types.ints.positive;
      default = null;
      description = "CPUs that one room of the host can have at most.";
    };
    roomCpusStep = lib.mkOption {
      type = lib.types.ints.positive;
      default = 1;
      description = "CPUs that the resource manager gives a room together, such as the threads of one core.";
    };
    roomManager = lib.mkOption {
      type = lib.types.nullOr (
        lib.types.submodule {
          options = {
            open = lib.mkOption {
              type = lib.types.path;
              description = "Program that gets the memory of the builds of a room in MiB, the CPUs of the room and the name of a node. It asks for a room on the node and prints the id of the room.";
            };
            close = lib.mkOption {
              type = lib.types.path;
              description = "Program that gets the id of a room and gives the room back, also a room that no node has yet.";
            };
            list = lib.mkOption {
              type = lib.types.path;
              description = "Program that prints the ids of the rooms that a node has or that wait for a node, one on each line.";
            };
            forget = lib.mkOption {
              type = lib.types.path;
              description = "Program that gives back the rooms that wait for a node.";
            };
          };
        }
      );
      default = null;
      description = ''
        How this host asks the resource manager of its cluster for rooms on
        the hosts of the cluster and gives them back. Null: the host asks
        for no rooms.
      '';
    };
    buildResults = lib.mkOption {
      type = lib.types.str;
      readOnly = true;
      default = "${directory}/results";
      description = "Directory of the results of the builds in the rooms.";
    };
    buildSocketGroup = lib.mkOption {
      type = lib.types.str;
      default = "root";
      description = "Group that can use the sockets of the rooms. Its members control the Nix store.";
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
    assertions = [
      {
        assertion = (cfg.roomMemoryMostMib == null) == (cfg.roomCpusMost == null);
        message = "system.nixBuilds.roomMemoryMostMib and system.nixBuilds.roomCpusMost need each other.";
      }
      {
        assertion = cfg.roomCpusMost == null || lib.mod cfg.roomCpusMost cfg.roomCpusStep == 0;
        message = "system.nixBuilds.roomCpusMost is not a multiple of system.nixBuilds.roomCpusStep.";
      }
    ];

    system.buildsSlice.enable = true;

    environment.systemPackages = [
      room
      roomEnd
    ];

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

      services.nix-daemon.serviceConfig = {
        Slice = "builds-nix.slice";
        LimitNPROC = cfg.tasksPerBuild;
        OOMPolicy = "continue";
      };

      tmpfiles.rules = [
        "d ${directory} 0755 root root -"
        "d ${cfg.rooms} 0750 root ${cfg.buildSocketGroup} -"
        "d ${cfg.buildResults} 2750 root ${cfg.buildSocketGroup} -"
      ];
    };
  };
}
