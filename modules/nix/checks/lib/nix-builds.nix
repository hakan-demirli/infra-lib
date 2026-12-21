{ pkgs, self }:
let
  inherit (pkgs.stdenv.hostPlatform) system;
  busybox = pkgs.pkgsStatic.busybox;
  memoryMib = 1024;
  smallUnit = "/run/nix-builds/sockets/256";
  largeUnit = "/run/nix-builds/sockets/${toString (memoryMib / 2)}";

  build =
    name: script:
    pkgs.writeText "${name}.nix" ''
      derivation {
        name = "${name}";
        system = "${system}";
        builder = builtins.storePath "${busybox}" + "/bin/sh";
        PATH = builtins.storePath "${busybox}" + "/bin";
        args = [ "-c" ${builtins.toJSON script} ];
      }
    '';

  placement = build "placement" "cat /proc/self/cgroup > $out; echo $NIX_BUILD_CORES >> $out";
  hog = build "hog" "dd if=/dev/zero of=/dev/null bs=${
    toString (memoryMib + memoryMib / 4)
  }M count=1 && echo done > $out";
  neighbour = build "neighbour" "held=$(head -c ${toString (memoryMib / 8)}m /dev/zero | tr '\\0' x); sleep 15; echo neighbour > $out";
  # After the first call the builder starts no process: it has no task left for one.
  forks = build "forks" "fork() { fork | fork & }; fork; i=0; while [ $i -lt 3000000 ]; do i=$((i + 1)); done; ulimit -u > $out";
  after = build "after" "echo after > $out";
  ownUnit = build "own-unit" "cat /proc/self/cgroup > $out";
  # Memory that the kernel cannot give back while the build runs.
  held = name: build name "head -c 300m /dev/zero > /dev/shm/held; sleep 10; echo held > $out";
  medium = held "medium";

  # A client of the build socket: it names its build, then it talks to the Nix daemon.
  relay = pkgs.writeText "relay.py" ''
    import socket
    import sys
    import threading

    name, path, unit_socket = sys.argv[1], sys.argv[2], sys.argv[3]

    def pump(source, sink):
        while data := source.recv(65536):
            sink.sendall(data)
        sink.shutdown(socket.SHUT_WR)

    server = socket.socket(socket.AF_UNIX)
    server.bind(path)
    server.listen()
    while True:
        client, _ = server.accept()
        unit = socket.socket(socket.AF_UNIX)
        unit.connect(unit_socket)
        unit.sendall((name + "\n").encode())
        threading.Thread(target=pump, args=(client, unit), daemon=True).start()
        threading.Thread(target=pump, args=(unit, client), daemon=True).start()
  '';
in
pkgs.testers.runNixOSTest {
  name = "nix-builds";

  nodes.machine = {
    imports = [ (self + "/modules/system/nix-builds.nix") ];

    _module.args.host = {
      hardware = {
        cpu_sockets = 1;
        cpu_cores_per_socket = 4;
        cpu_threads_per_core = 1;
        cpu_efficiency_cores_per_socket = 0;
      };
      nix_builds = {
        jobs = 2;
        memory_mib = memoryMib;
      };
    };

    system.nixBuilds.tasksPerBuild = 128;
    nix.settings.substituters = pkgs.lib.mkForce [ ];
    boot.kernel.sysctl."vm.panic_on_oom" = 0;
    swapDevices = [
      {
        device = "/swapfile";
        size = 256;
      }
    ];

    environment.systemPackages = [ pkgs.python3 ];

    virtualisation = {
      memorySize = 2048;
      additionalPaths = [ busybox ];
    };

    system.stateVersion = "26.05";
  };

  testScript = ''
    import json

    machine.wait_for_unit("multi-user.target")

    client = "NIX_REMOTE=daemon nix-build --no-out-link"

    def build(expression):
        return machine.succeed(f"{client} {expression} 2>&1").splitlines()[-1]

    slice = "/sys/fs/cgroup/builds.slice/builds-nix.slice"
    cgroup = f"{slice}/nix-daemon.service"
    invocation = "systemctl show -p InvocationID --value nix-daemon.service"

    with subtest("a build runs in the builds slice and gets its share of the CPUs"):
        membership, cores = machine.succeed(f"cat {build('${placement}')}").split()
        assert membership.startswith("0::/builds.slice/builds-nix.slice/nix-daemon.service"), membership
        assert cores == "2", cores
        machine.succeed("grep -qx 'max-jobs = 2' /etc/nix/nix.conf")

    with subtest("the builds have a low CPU weight, no CPU limit and a memory limit"):
        assert machine.succeed("cat /sys/fs/cgroup/builds.slice/cpu.weight").strip() == "20"
        assert machine.succeed("cat /sys/fs/cgroup/builds.slice/cpu.max").split()[0] == "max"
        limit = str(${toString memoryMib} * 1024**2)
        assert machine.succeed(f"cat {slice}/memory.max").strip() == limit
        assert machine.succeed(f"cat {slice}/memory.swap.max").strip() == "0"

    with subtest("a build over the memory limit fails, and the daemon stays up"):
        run = machine.succeed(invocation)
        machine.fail(f"{client} ${hog} 2>&1")
        machine.succeed(f"grep -q '^oom_kill [1-9]' {cgroup}/memory.events")
        assert machine.succeed(invocation) == run, "the nix daemon restarted"
        assert machine.succeed(f"cat {build('${after}')}").strip() == "after"

    with subtest("a build next to a build over the memory limit continues"):
        machine.succeed(f"{client} ${neighbour} > /tmp/neighbour.log 2>&1 & echo $! > /tmp/neighbour.pid")
        machine.wait_until_succeeds("ps -eo user=,comm= | grep -q '^nixbld.* sleep$'")
        machine.fail(f"{client} ${hog} 2>&1")
        machine.wait_until_fails("kill -0 $(cat /tmp/neighbour.pid)")
        output = machine.succeed("tail -n 1 /tmp/neighbour.log").strip()
        assert machine.succeed(f"cat {output}").strip() == "neighbour", machine.succeed("cat /tmp/neighbour.log")

    with subtest("a build that forks without end stops at its limit, and the next build works"):
        assert machine.succeed(f"cat {build('${forks}')}").strip() == "128"
        assert machine.succeed(f"cat {build('${after}')}").strip() == "after"

    def start_on_socket(name, expression, socket):
        machine.succeed(f"python3 ${relay} {name} /tmp/{name}.sock {socket} > /dev/null 2>&1 & echo $! > /tmp/{name}.pid")
        machine.wait_until_succeeds(f"test -S /tmp/{name}.sock")
        machine.succeed(
            f"(if NIX_REMOTE=unix:///tmp/{name}.sock nix-build --no-out-link {expression} > /tmp/{name}.log 2>&1;"
            f" then echo 0; else echo 1; fi > /tmp/{name}.status) > /dev/null 2>&1 &"
        )

    def finish_on_socket(name):
        machine.wait_until_succeeds(f"test -s /tmp/{name}.status", timeout=120)
        machine.succeed(f"kill $(cat /tmp/{name}.pid)")
        machine.wait_until_succeeds(f"test -e /run/nix-builds/results/{name}")
        return (
            int(machine.succeed(f"cat /tmp/{name}.status")),
            machine.succeed(f"cat /tmp/{name}.log"),
            json.loads(machine.succeed(f"cat /run/nix-builds/results/{name}")),
        )

    def on_socket(name, expression, socket):
        start_on_socket(name, expression, socket)
        return finish_on_socket(name)

    with subtest("a build on a build socket runs in a unit of its own, and the unit says what the build took"):
        status, output, usage = on_socket("own-unit", "${ownUnit}", "${smallUnit}")
        assert status == 0, output
        membership = machine.succeed(f"cat {output.splitlines()[-1]}").strip()
        assert membership.startswith("0::/builds.slice/builds-nix.slice/nix-build-256@"), membership
        assert usage["result"] == "success" and usage["memory_peak"] > 0 and usage["cpu_usec"] > 0, usage

    with subtest("a build over the memory limit of its unit ends with the unit, and the unit says why"):
        run = machine.succeed(invocation)
        status, output, usage = on_socket("over-the-limit", "${medium}", "${smallUnit}")
        assert status != 0 and usage["result"] == "oom-kill" and usage["memory_limit_hits"] > 0, (output, usage)
        assert machine.succeed(invocation) == run, "the nix daemon restarted"
        assert machine.succeed("systemctl list-units --all --no-legend 'nix-build-*@*' | wc -l").strip() == "0"

    with subtest("the same build has room in the larger unit"):
        status, output, usage = on_socket("in-the-limit", "${medium}", "${largeUnit}")
        assert status == 0 and usage["result"] == "success" and usage["memory_limit_hits"] == 0, (output, usage)
        assert usage["memory_peak"] > 256 * 1024**2, usage

    with subtest("a build that the kernel ends for the memory of another build was not at its own limit"):
        builds = {
            "first": "${held "first"}",
            "second": "${held "second"}",
            "third": "${held "third"}",
            "fourth": "${held "fourth"}",
        }
        for name, expression in builds.items():
            start_on_socket(name, expression, "${largeUnit}")
        ended = [finish_on_socket(name)[2] for name in builds]
        evicted = [usage for usage in ended if usage["result"] == "oom-kill"]
        assert len(evicted) >= 1 and all(usage["memory_limit_hits"] == 0 for usage in ended), ended
  '';
}
