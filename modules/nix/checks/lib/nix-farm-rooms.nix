{ pkgs, inputs }:
let
  inherit (pkgs) lib;
  inherit (pkgs.stdenv.hostPlatform) system;
  ports = import ../../../lib/nix-farm-ports.nix;
  testlib = import ./lib.nix { inherit pkgs; };
  fixture = import ./lib/nix-farm-fixture.nix { inherit pkgs; };
  inherit (fixture) job;

  workers = [
    "worker1"
    "worker2"
  ];

  # A worker keeps 256 MiB for the system and 512 MiB for its own Nix daemon.
  # Slurm has the other 1280 MiB for jobs, and a room of the farm is such a job.
  clusterNodes = [
    {
      hostName = "control";
      sockets = 1;
      coresPerSocket = 2;
      threadsPerCore = 1;
      ramMb = 3072;
    }
  ]
  ++ map (hostName: {
    inherit hostName;
    sockets = 1;
    coresPerSocket = 2;
    threadsPerCore = 1;
    ramMb = 2048;
    nixBuilds = {
      jobs = 2;
      memory_mib = 512;
      evaluation_memory_mib = null;
    };
  }) workers;
  # (1280 - 64) * 64 / 65
  roomMemoryMostMib = 1197;

  farm = fixture.member {
    schedulerHost = "control";
    builderHosts = workers;
  };

  # A cache next to the farm cache, as the cache of a deploy host is. It has
  # no paths, and the test stops it.
  otherCachePort = 5101;
  otherCache = pkgs.writeTextDir "nix-cache-info" ''
    StoreDir: /nix/store
    WantMassQuery: 1
    Priority: 50
  '';

  # The farm takes its hosts from its options, and its CI modules need the
  # host before the configuration exists. So only the Slurm module gets the
  # inventory of the node.
  inventory = testlib.mkSlurmInventory {
    masterHostname = "control";
    inherit clusterNodes;
  };
  slurm =
    name:
    {
      config,
      lib,
      pkgs,
      ...
    }:
    import ../../../services/slurm.nix {
      inherit config lib pkgs;
      host = inventory.hosts.${name};
      cluster = inventory;
    };
  slurmNode = name: {
    imports = [
      (slurm name)
      testlib.testMungeKey
    ];

    networking.firewall.enable = lib.mkForce false;
    services = {
      slurm-cluster = {
        enable = true;
        adoptSshSessions = false;
      };
      timesyncd.enable = lib.mkForce false;
    };
    virtualisation.cores = 2;
  };
in
pkgs.testers.runNixOSTest {
  name = "nix-farm-rooms";
  globalTimeout = 1800;

  node.specialArgs = {
    host = null;
    cluster = null;
    inherit inputs;
  };

  nodes = {
    control = {
      imports = [
        (slurmNode "control")
        farm
      ];

      services.cluster-nix-farm = {
        scheduler.enable = true;
        cache.signKeyFile = pkgs.writeText "nix-farm-test-sign-key" fixture.signKey;
        unknownBuild = {
          memoryMib = 256;
          cpus = 1;
        };
        sharedRoomMemoryMib = 1024;
      };

      environment.systemPackages = [ pkgs.jq ];

      systemd.services.other-cache = {
        wantedBy = [ "multi-user.target" ];
        serviceConfig.ExecStart = "${lib.getExe pkgs.python3} -m http.server --directory ${otherCache} ${toString otherCachePort}";
      };

      virtualisation.memorySize = 3072;
    };
  }
  // lib.genAttrs workers (
    name:
    { config, ... }:
    {
      imports = [
        (slurmNode name)
        farm
      ];

      # As the inventory of the node says.
      system.nixBuilds = {
        enable = true;
        jobs = 2;
        cores = 1;
        memoryMib = 512;
      };

      services.cluster-nix-farm = {
        builder = {
          enable = true;
          address = config.networking.primaryIPAddress;
          minFreeGiB = 1;
        };
        storage.enable = true;
      };

      # The builders also use the other cache. Nix goes on without a cache
      # that fails, as on the hosts of the fleet.
      nix.settings = {
        substituters = lib.mkOverride 40 [
          config.services.cluster-nix-farm.cacheUrl
          "http://control:${toString otherCachePort}?priority=50"
        ];
        fallback = true;
      };

      virtualisation.memorySize = 2560;
    }
  );

  testScript =
    { nodes, ... }:
    ''
      store = "${nodes.control.services.cluster-nix-farm.storeUrl}"
      workers = [worker1, worker2]
      metrics = "curl -sf 127.0.0.1:${toString ports.diagnostics.daemon}/metrics"
      scheduler = "journalctl -u nix-grpc-daemon -o cat"
      rooms = "squeue --all --noheader --partition=nix-builds --name=nix-room"
      history = "/var/lib/nix-grpc-daemon/build-history.json"
      mib = 1024**2

      def boot_id(node):
          return node.succeed("cat /proc/sys/kernel/random/boot_id").strip()

      def build_command(tag, seconds=0, count=1, megabytes=0):
          return (
              f"nix build --store '{store}' --eval-store auto --no-link --print-out-paths"
              f" --file ${job} --argstr tag {tag} --argstr seconds {seconds} --argstr count {count}"
              f" --argstr megabytes {megabytes}"
          )

      def builders_of(outputs):
          control.succeed(f"nix-store --realise {' '.join(outputs)} > /dev/null")
          return {control.succeed(f"cat {output}").strip() for output in outputs}

      def build(tag, seconds=0, count=1, megabytes=0):
          command = build_command(tag, seconds, count, megabytes)
          return builders_of(control.succeed(f"{command} 2> /tmp/{tag}.err || {{ cat /tmp/{tag}.err >&2; false; }}").split())

      def start_build(tag, seconds):
          control.succeed(
              f"({build_command(tag, seconds)} > /tmp/{tag}.out 2> /tmp/{tag}.err; echo $? > /tmp/{tag}.status) > /dev/null 2>&1 &"
          )

      def finish_build(tag):
          try:
              control.wait_until_succeeds(f"test -e /tmp/{tag}.status", timeout=300)
          except Exception:
              print(control.succeed(f"cat /tmp/{tag}.err"))
              raise
          status = control.succeed(f"cat /tmp/{tag}.status").strip()
          assert status == "0", control.succeed(f"cat /tmp/{tag}.err")
          return builders_of(control.succeed(f"cat /tmp/{tag}.out").split())

      def events(name):
          return int(control.succeed(f"{scheduler} | grep -c 'event={name} ' || true"))

      def usage_of(tag):
          lines: list[str] = []
          for worker in workers:
              lines += worker.succeed(
                  f"journalctl -u nix-grpc-daemon -o cat | grep 'event=build_usage.*farm-{tag}-' || true"
              ).splitlines()
          return lines

      def wait_for_no_rooms():
          control.wait_until_succeeds(f"test -z \"$({rooms} --format=%i)\"", timeout=180)
          for worker in workers:
              control.wait_until_succeeds(
                  f"scontrol show node {worker.name} | grep -q 'AllocMem=0 '", timeout=60
              )
              worker.wait_until_succeeds("test -z \"$(ls /run/nix-builds/rooms)\"", timeout=60)

      start_all()

      for node in [control, worker1, worker2]:
          node.wait_for_unit("garage.service")
          node.wait_for_unit("nix-farm-certificates.service")
      control.wait_for_unit("nix-farm-storage-setup.service", timeout=600)
      control.wait_for_unit("niks3.service")
      control.wait_for_open_port(${toString ports.cacheIndex})
      for node in [control, worker1, worker2]:
          node.wait_for_unit("nix-grpc-daemon.service")
          node.wait_for_unit("envoy.service")
          node.wait_for_open_port(${toString ports.balancer})
      control.wait_until_succeeds(
          f"{metrics} | grep -E '^nix_grpc_sched\\{{.*kind=\"workers\".*\\}} 2$'", timeout=180
      )
      control.wait_until_succeeds(
          "test $(curl -sf 127.0.0.1:${toString ports.diagnostics.balancer}/clusters"
          " | grep -c '^${system}::.*::health_flags::healthy$') -eq 2",
          timeout=180,
      )
      control.wait_for_unit("slurmctld.service")
      for worker in workers:
          worker.wait_for_unit("slurmd.service")
          control.wait_until_succeeds(f"scontrol show node {worker.name} | grep -q 'State=IDLE'", timeout=180)

      worker_ids = {boot_id(worker) for worker in workers}

      with subtest("Slurm has the memory that a worker does not keep, and a builder says what one room can have"):
          assert "RealMemory=1280 " in control.succeed("scontrol show node worker1")
          assert "nix-builds" not in control.succeed("sudo -u nobody sinfo --noheader --format=%P")
          command = worker1.succeed("systemctl cat nix-grpc-daemon.service | grep ExecStart")
          assert "--build-rooms /run/nix-builds/rooms " in command and "--max-jobs 63 " in command, command
          assert "--room-memory-most ${toString roomMemoryMostMib}M --room-cpus-most 2" in command, command
          control.succeed(
              f"{scheduler} | grep 'event=worker_hello.*node=worker1 room_memory_most_mib=${toString roomMemoryMostMib} room_cpus_most=2'"
          )

      with subtest("a build runs in a room that the scheduler asks Slurm for, with the memory of a build that it does not know"):
          start_build("first", 20)
          # 256 MiB for the build, 64 MiB and a 64th part for the room.
          control.wait_until_succeeds(f"{rooms} --states=RUNNING --format='%m %C' | grep -qx '324M 1'", timeout=180)
          [room] = control.succeed(f"{rooms} --format=%i").split()
          node = control.succeed(f"{rooms} --format=%N").strip()
          assert "AllocMem=324 " in control.succeed(f"scontrol show node {node}")
          ran_on = finish_build("first")
          assert len(ran_on) == 1 and ran_on <= worker_ids, ran_on
          [usage] = usage_of("first")
          assert f"result=success room={room} memory_limit={256 * mib} " in usage, usage
          control.succeed(f"{scheduler} | grep 'event=assigned.*farm-first-0.*room={room} memory_mib=256 cores=1'")

      with subtest("a room without a build goes back to Slurm"):
          wait_for_no_rooms()
          control.succeed(f"{scheduler} | grep 'event=room_closed room={room}'")

      with subtest("a build that takes more memory than it has starts again with twice as much, and the scheduler keeps what its name needs"):
          again = events("build_memory_again")
          ran_on = build("heavy", megabytes=300)
          assert len(ran_on) == 1 and ran_on <= worker_ids, ran_on
          took = usage_of("heavy")
          assert [line for line in took if "result=oom-kill" in line and f"memory_limit={256 * mib} " in line], took
          assert [line for line in took if "result=success" in line and f"memory_limit={512 * mib} " in line], took
          assert events("build_memory_again") == again + 1
          control.succeed(
              f"{scheduler} | grep 'event=build_memory_again.*name=${system}:farm-heavy memory_mib=256 cores=1 next_memory_mib=512 '"
          )
          control.succeed("grep -q 'asking the scheduler again' /tmp/heavy.err")
          control.wait_until_succeeds(
              f"jq -e '.\"${system}:farm-heavy\".need == {512 * mib}' {history}", timeout=90
          )

      with subtest("the next build of the name starts with the memory that the last one needed"):
          again = events("build_memory_again")
          ran_on = build("heavy", seconds=1, megabytes=300)
          assert len(ran_on) == 1 and ran_on <= worker_ids, ran_on
          assert events("build_memory_again") == again
          ended_well = [line for line in usage_of("heavy") if "result=success" in line]
          assert len(ended_well) == 2 and all(f"memory_limit={512 * mib} " in line for line in ended_well), ended_well

      with subtest("builds that are small share a room"):
          wait_for_no_rooms()
          asked = events("room_asked")
          ran_on = build("many", seconds=15, count=4)
          assert ran_on <= worker_ids, ran_on
          asked = events("room_asked") - asked
          assert 1 <= asked <= 2, asked
          # A room for one such build has 256 MiB.
          control.succeed(
              f"{scheduler} | grep 'event=room_asked ' | tail -n {asked} | grep -E 'memory_mib=(512|768|1024) '"
          )
          assert len(usage_of("many")) == 4

      with subtest("a build with an input does not stop when a cache that the builders know stops to answer"):
          # A builder that knows a cache asks it for paths and no more if it is there.
          for worker in workers:
              worker.succeed("nix store info --store 'http://control:${toString otherCachePort}'")
          control.succeed("systemctl stop other-cache.service")
          worker1.fail("curl -sf -m 5 http://control:${toString otherCachePort}/nix-cache-info")
          command = f"{build_command('chain')} --argstr chain 1"
          [output] = control.succeed(f"{command} 2> /tmp/chain.err || {{ cat /tmp/chain.err >&2; false; }}").split()
          control.succeed(f"nix-store --realise {output} > /dev/null")
          ran_on = control.succeed(f"cat {output}").split()
          assert len(ran_on) == 2 and set(ran_on) <= worker_ids, ran_on
          control.fail("grep -q 'asking the scheduler again' /tmp/chain.err")

      with subtest("the history of the scheduler outlives its restart"):
          control.succeed("systemctl restart nix-grpc-daemon.service")
          control.wait_until_succeeds(
              f"{metrics} | grep -E '^nix_grpc_sched\\{{.*kind=\"workers\".*\\}} 2$'", timeout=180
          )
          again = events("build_memory_again")
          ran_on = build("heavy", seconds=2, megabytes=300)
          assert len(ran_on) == 1 and ran_on <= worker_ids, ran_on
          assert events("build_memory_again") == again

      with subtest("all rooms go back to Slurm when the builds are over"):
          wait_for_no_rooms()
    '';
}
