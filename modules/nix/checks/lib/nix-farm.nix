{ pkgs, inputs }:
let
  inherit (pkgs) lib;
  ports = import ../../../lib/nix-farm-ports.nix;

  workers = [
    "worker1"
    "worker2"
    "worker3"
  ];

  ca = pkgs.runCommand "nix-farm-test-ca" { nativeBuildInputs = [ pkgs.openssl ]; } ''
    mkdir $out
    openssl req -x509 -newkey ec -pkeyopt ec_paramgen_curve:P-256 -nodes -days 3650 \
      -subj "/CN=nix-farm-test" \
      -addext "basicConstraints=critical,CA:TRUE" -addext "keyUsage=critical,keyCertSign,cRLSign" \
      -keyout $out/ca.key -out $out/ca.crt
  '';

  # FOR THIS TEST ONLY
  signKey = "nix-farm-test-1:EgJ/VrTmZ/T1UMNv3+ZW28EIrlLe+e5kYobZGVrWuTxiOiQ9bwgI1nZMOdGr/UqWtL5jQvy1rNVHvP2uD000lg==";
  publicKey = "nix-farm-test-1:YjokPW8ICNZ2TDnRq/1KlrS+Y0L8tazVR7z9rg9NNJY=";
  storageEnvironment = pkgs.writeText "nix-farm-test-storage-environment" ''
    GARAGE_RPC_SECRET=37918eba2f0ab70792204f7ad0ba140dee252149256ceb937d429e07969255b9
    GARAGE_ADMIN_TOKEN=nix-farm-test-admin-token
  '';
  apiToken = pkgs.writeText "nix-farm-test-api-token" "nix-farm-test-token-that-has-36-characters";

  # A build writes the boot identifier of the machine that ran it.
  job = pkgs.writeText "job.nix" ''
    {
      tag,
      seconds ? "0",
      count ? "1",
      megabytes ? "0",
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
    in
    builtins.genList one (builtins.fromJSON count)
  '';

  # The flake of the repository that the CI service builds.
  ciFlake = pkgs.writeText "flake.nix" ''
    {
      outputs = _: {
        checks.${pkgs.stdenv.hostPlatform.system}.farm = derivation {
          name = "ci-on-the-farm";
          system = "${pkgs.stdenv.hostPlatform.system}";
          builder = "/bin/sh";
          args = [
            "-c"
            "read id < /proc/sys/kernel/random/boot_id; echo $id > $out"
          ];
        };
      };
    }
  '';

  common =
    { config, ... }:
    {
      imports = [ ../../../services/nix-farm ];

      services.cluster-nix-farm = {
        schedulerHost = "control";
        builderHosts = workers;
        storageHosts = workers;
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
        agents.hosts = workers;
      };

      nix.settings = {
        experimental-features = [
          "nix-command"
          "flakes"
        ];
        substituters = lib.mkForce [ config.services.cluster-nix-farm.cacheUrl ];
      };

      virtualisation = {
        memorySize = 1536;
        cores = 2;
        # Garage refuses to start with less than 1 GiB free, and a builder
        # takes no builds with less than 1 GiB free in the store.
        diskSize = 4096;
        writableStoreUseTmpfs = false;
      };
      boot.kernel.sysctl."vm.panic_on_oom" = 0;
      system.stateVersion = "26.05";
    };

  worker =
    { config, ... }:
    {
      imports = [ common ];

      system.nixBuilds = {
        enable = true;
        jobs = 2;
        cores = 1;
        memoryMib = 1024;
        buildMemoryMib = 256;
        evaluationMemoryMib = 768;
      };

      services.cluster-nix-farm = {
        builder = {
          enable = true;
          address = config.networking.primaryIPAddress;
          minFreeGiB = 1;
        };
        storage.enable = true;
      };
    };
in
pkgs.testers.runNixOSTest {
  name = "nix-farm";
  globalTimeout = 1800;

  node.specialArgs = {
    host = null;
    cluster = null;
    inherit inputs;
  };

  nodes = {
    control =
      { config, ... }:
      {
        imports = [ common ];

        services = {
          cluster-nix-farm = {
            scheduler.enable = true;
            cache.signKeyFile = pkgs.writeText "nix-farm-test-sign-key" signKey;
          };

          # The forge and its CI service. The agents on the workers evaluate.
          forgejo = {
            enable = true;
            settings = {
              server = {
                HTTP_PORT = 3742;
                ROOT_URL = "http://localhost:3742/";
              };
              security.INSTALL_LOCK = true;
              webhook.ALLOWED_HOST_LIST = "loopback";
            };
            database.type = "sqlite3";
          };

          nixbot = {
            enable = true;
            domain = "localhost";
            gitea = {
              enable = true;
              instanceUrl = "http://localhost:3742";
              tokenFile = "/var/lib/secrets/forge-token";
              topic = "nixbot";
            };
          };
        };

        environment.systemPackages = [
          pkgs.git
          pkgs.jq
        ];

        virtualisation.memorySize = lib.mkForce 3072;

        systemd.services.setup-forge = {
          wantedBy = [ "multi-user.target" ];
          after = [ "forgejo.service" ];
          requires = [ "forgejo.service" ];
          before = [ "nixbot.service" ];
          requiredBy = [ "nixbot.service" ];
          path = [
            config.services.forgejo.package
            pkgs.bash
            pkgs.git
            pkgs.curl
            pkgs.jq
            pkgs.coreutils
            pkgs.util-linux
          ];
          serviceConfig = {
            Type = "oneshot";
            RemainAfterExit = true;
            Environment = "HOME=/root";
          };
          script = ''
            api=http://localhost:3742/api/v1
            timeout 60 bash -c "until curl -fs $api/version; do sleep 1; done"

            cd /var/lib/forgejo
            runuser -u forgejo -- \
              env FORGEJO_WORK_DIR=/var/lib/forgejo FORGEJO_CUSTOM=/var/lib/forgejo/custom \
              forgejo admin user create --config /var/lib/forgejo/custom/conf/app.ini \
              --username forge-admin --password testpassword123 --email admin@example.com \
              --admin --must-change-password=false

            token=$(curl -fs -X POST -u forge-admin:testpassword123 -H "Content-Type: application/json" \
              -d '{"name":"nixbot","scopes":["write:repository","write:user","write:organization"]}' \
              $api/users/forge-admin/tokens | jq -r .sha1)
            mkdir -p /var/lib/secrets
            echo "$token" > /var/lib/secrets/forge-token
            chmod 644 /var/lib/secrets/forge-token

            curl -fs -X POST -H "Authorization: token $token" -H "Content-Type: application/json" \
              -d '{"name":"ci","private":false,"default_branch":"master"}' $api/user/repos
            curl -fs -X PUT -H "Authorization: token $token" -H "Content-Type: application/json" \
              -d '{"topics":["nixbot"]}' $api/repos/forge-admin/ci/topics

            rm -rf /tmp/ci
            mkdir /tmp/ci
            cd /tmp/ci
            git init -b master
            git config user.name test
            git config user.email test@example.com
            cp ${ciFlake} flake.nix
            git add flake.nix
            git commit -m initial
            git remote add origin http://forge-admin:testpassword123@localhost:3742/forge-admin/ci.git
            git push -u origin master
          '';
        };
      };
  }
  // lib.genAttrs workers (_: worker);

  testScript =
    { nodes, ... }:
    ''
      import json
      import re
      import time

      store = "${nodes.control.services.cluster-nix-farm.storeUrl}"
      workers = {
          "${nodes.worker1.networking.primaryIPAddress}": worker1,
          "${nodes.worker2.networking.primaryIPAddress}": worker2,
          "${nodes.worker3.networking.primaryIPAddress}": worker3,
      }
      metrics = "curl -sf 127.0.0.1:${toString ports.diagnostics.daemon}/metrics"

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

      # Like start_build, with the process of the client in a file.
      def start_client(tag, seconds):
          control.succeed(
              f"({build_command(tag, seconds)} > /tmp/{tag}.out 2> /tmp/{tag}.err & echo $! > /tmp/{tag}.pid) > /dev/null 2>&1"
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

      def assigned_worker(tag):
          line = control.wait_until_succeeds(
              f"journalctl -u nix-grpc-daemon -o cat | grep 'event=assigned' | grep -- 'farm-{tag}-0' | tail -n 1",
              timeout=120,
          )
          address = re.search(r"addr=([0-9.]+):", line)
          assert address is not None, line
          return workers[address.group(1)]

      def wait_until_building(node):
          node.wait_until_succeeds("ps -eo user= | grep -q '^nixbld'", timeout=120)

      def wait_for_builders(count):
          control.wait_until_succeeds(
              f"{metrics} | grep -E '^nix_grpc_sched\\{{.*kind=\"workers\".*\\}} {count}$'", timeout=180
          )
          control.wait_until_succeeds(
              "test $(curl -sf 127.0.0.1:${toString ports.diagnostics.balancer}/clusters"
              f" | grep -c '^${pkgs.stdenv.hostPlatform.system}::.*::health_flags::healthy$') -eq {count}",
              timeout=180,
          )

      start_all()

      for node in [control, worker1, worker2, worker3]:
          node.wait_for_unit("garage.service")
          node.wait_for_unit("nix-farm-certificates.service")
      control.wait_for_unit("nix-farm-storage-setup.service", timeout=600)
      control.wait_for_unit("niks3.service")
      control.wait_for_open_port(${toString ports.cacheIndex})
      for node in [control, worker1, worker2, worker3]:
          node.wait_for_unit("nix-grpc-daemon.service")
          node.wait_for_unit("envoy.service")
          node.wait_for_open_port(${toString ports.balancer})
      wait_for_builders(3)

      control_id = boot_id(control)
      worker_ids = {boot_id(node) for node in workers.values()}

      with subtest("every object is on three storage hosts, and the other members only route"):
          layout = json.loads(control.succeed(
              "curl -sf -H 'Authorization: Bearer nix-farm-test-admin-token'"
              " 127.0.0.1:${toString ports.storage.admin}/v2/GetClusterLayout"
          ))
          capacities = sorted(str(role["capacity"]) for role in layout["roles"])
          assert capacities == ["1073741824"] * 3 + ["None"], layout
          assert "replication_factor = 3" in control.succeed("cat /etc/garage.toml")

      with subtest("the scheduler host has no builder role, and a builder has the limits of the host"):
          assert "--role scheduler " in control.succeed("systemctl cat nix-grpc-daemon.service | grep ExecStart")
          command = worker1.succeed("systemctl cat nix-grpc-daemon.service | grep ExecStart")
          assert "--role builder " in command and "--max-jobs 2 " in command, command
          assert worker1.succeed("systemctl show -p Slice --value nix-grpc-daemon.service").strip() == "builds.slice"

      with subtest("no outgoing connection takes a port on which the farm listens"):
          reserved = worker1.succeed("sysctl -n net.ipv4.ip_local_reserved_ports").strip()
          assert reserved == "${toString ports.balancer}-${toString ports.daemon}", reserved

      with subtest("a builder leaves the paths of an upstream cache out of the farm cache"):
          assert "--skip-signed-by cache.nixos.org-1" in command, command

      with subtest("a build from the scheduler host runs on a builder and comes back from the cache"):
          ran_on = build("first")
          assert len(ran_on) == 1 and ran_on <= worker_ids, f"{ran_on} is not a builder of {worker_ids}"

      with subtest("the build ran in a unit of its own, and its builder knows what it took"):
          usage = "journalctl -u nix-grpc-daemon -o cat | grep -c 'event=build_usage.*result=success' || true"
          assert sum(int(worker.succeed(usage)) for worker in [worker1, worker2, worker3]) >= 1

      with subtest("a build that takes more memory than its unit starts again in a larger one, and its builder keeps what the name needs"):
          ran_on = build("heavy", megabytes=300)
          [builder] = [node for node in workers.values() if boot_id(node) in ran_on]
          usage = "journalctl -u nix-grpc-daemon -o cat | grep 'event=build_usage.*farm-heavy-0'"
          builder.succeed(f"{usage} | grep 'result=oom-kill memory_limit={256 * 1024**2} '")
          builder.succeed(f"{usage} | grep 'result=success memory_limit={512 * 1024**2} '")
          builder.wait_until_succeeds(
              f"grep -E '\"${pkgs.stdenv.hostPlatform.system}:farm-heavy\":[{{][^}}]*\"need\":{512 * 1024**2},'"
              " /var/cache/nix-grpc-daemon/build-memory.json",
              timeout=90,
          )

      with subtest("a build that ran for a minute runs to its end when its client leaves, and the next client joins it"):
          start_client("kept", 120)
          builder = assigned_worker("kept")
          wait_until_building(builder)
          control.sleep(70)
          control.succeed("kill $(cat /tmp/kept.pid)")
          control.sleep(5)
          builder.succeed("ps -eo user= | grep -q '^nixbld'")
          joined = time.monotonic()
          assert build("kept", seconds=120) == {boot_id(builder)}
          assert time.monotonic() - joined < 100, time.monotonic() - joined
          assignments = control.succeed(
              "journalctl -u nix-grpc-daemon -o cat | grep 'event=assigned' | grep -c -- 'farm-kept-0'"
          )
          assert assignments.strip() == "1", assignments

      with subtest("independent builds run on more than one builder"):
          ran_on = build("spread", seconds=10, count=6)
          assert control_id not in ran_on and len(ran_on) >= 2, ran_on

      with subtest("a build that a second client asks for runs once"):
          start_build("shared", 20)
          assigned_worker("shared")
          assert build("shared", seconds=20) == finish_build("shared")
          assignments = control.succeed(
              "journalctl -u nix-grpc-daemon -o cat | grep 'event=assigned' | grep -c -- 'farm-shared-0'"
          )
          assert assignments.strip() == "1", assignments

      with subtest("the CI service evaluates on an agent and builds on the farm"):
          control.wait_for_unit("nixbot.service")
          sha = control.succeed("git -C /tmp/ci rev-parse master").strip()

          def ci_succeeded(_ignore):
              out = control.succeed(
                  f"curl -fs -u forge-admin:testpassword123 http://localhost:3742/api/v1/repos/forge-admin/ci/statuses/{sha}"
              )
              done = {status["context"]: status["status"] for status in reversed(json.loads(out))}
              print(done)
              return done.get("nixbot/nix-eval") == "success" and done.get("nixbot/nix-build") == "success"

          retry(ci_succeeded, timeout_seconds=600)
          control.fail("journalctl -u nixbot.service -o cat | grep -q 'starting evaluation'")
          evaluations = sum(
              int(node.succeed("journalctl -u nixbot-agent.service -o cat | grep -c 'starting evaluation' || true"))
              for node in workers.values()
          )
          assert evaluations == 1, evaluations
          output = control.succeed(
              "nix eval --raw /tmp/ci#checks.${pkgs.stdenv.hostPlatform.system}.farm.outPath"
          ).strip()
          control.succeed(f"test ! -e {output}")
          control.succeed(f"nix path-info --store ${nodes.control.services.cluster-nix-farm.cacheUrl} {output}")

      with subtest("a build continues on another builder when its builder is lost"):
          start_build("lost", 45)
          victim = assigned_worker("lost")
          victim_id = boot_id(victim)
          wait_until_building(victim)
          victim.crash()
          ran_on = finish_build("lost")
          assert victim_id not in ran_on and ran_on <= worker_ids, ran_on
          victim.start()
          victim.wait_for_unit("nix-grpc-daemon.service")
          wait_for_builders(3)
          worker_ids = {boot_id(node) for node in workers.values()}

      with subtest("a build continues when its builder is lost before the build starts"):
          start_build("early", 45)
          victim = assigned_worker("early")
          victim_id = boot_id(victim)
          victim.crash()
          ran_on = finish_build("early")
          assert victim_id not in ran_on and ran_on <= worker_ids, ran_on
          victim.start()
          victim.wait_for_unit("nix-grpc-daemon.service")
          wait_for_builders(3)
          worker_ids = {boot_id(node) for node in workers.values()}

      with subtest("a build continues when the host of its builder kills the unit of the build"):
          start_build("evicted", 30)
          victim = assigned_worker("evicted")
          wait_until_building(victim)
          victim.succeed("systemctl kill --kill-whom=all --signal=KILL 'nix-build-*@*.service'")
          assert finish_build("evicted") <= worker_ids
          control.succeed("grep -q 'asking the scheduler again' /tmp/evicted.err")
          wait_for_builders(3)

      with subtest("a builder leaves the farm while its storage node cannot serve"):
          worker1.succeed("systemctl stop garage.service")
          wait_for_builders(2)
          assert boot_id(worker1) not in build("unserved", count=4)
          worker1.succeed("systemctl start garage.service")
          wait_for_builders(3)

      with subtest("a build survives a restart of the scheduler"):
          start_build("restart", 30)
          assigned_worker("restart")
          control.succeed("systemctl restart nix-grpc-daemon.service")
          assert finish_build("restart") <= worker_ids
          wait_for_builders(3)

      with subtest("the cache takes and gives objects while one storage host is down"):
          worker3.crash()
          ran_on = build("degraded")
          assert len(ran_on) == 1 and ran_on <= worker_ids, ran_on
          worker3.start()
          worker3.wait_for_unit("nix-grpc-daemon.service")
          wait_for_builders(3)
    '';
}
