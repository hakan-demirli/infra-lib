{ pkgs, self }:
let
  inherit (pkgs.stdenv.hostPlatform) system;
  busybox = pkgs.pkgsStatic.busybox;
  memoryMib = 1024;
  rooms = "/run/nix-builds/rooms";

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
  ownGroup = build "own-group" "cat /proc/self/cgroup > $out";
  # Memory that the kernel cannot give back while the build runs.
  held = name: build name "head -c 300m /dev/zero > /dev/shm/held; sleep 10; echo held > $out";
  medium = held "medium";

  # A build that takes memory of its own until the kernel has to free the
  # pages of a small file again and again, and then reads on. With little
  # memory it does almost no work, and the kernel does not end it.
  stalls = pkgs.writeText "stalls.nix" ''
    derivation {
      name = "stalls";
      system = "${system}";
      builder = builtins.storePath "${pkgs.python3}" + "/bin/python3";
      args = [ "-c" ${builtins.toJSON ''
        import mmap
        import os
        import random
        import time

        size = 8 << 20
        with open("data", "wb") as data:
            data.write(os.urandom(size))
        data = open("data", "rb")
        pages = mmap.mmap(data.fileno(), 0, prot=mmap.PROT_READ)


        def reads():
            started = time.monotonic()
            total = 0
            for _ in range(20000):
                total += pages[random.randrange(0, size, 4096)]
            return time.monotonic() - started


        usual = min(reads() for _ in range(5))
        held = []
        while len(held) < 350 and reads() < 20 * usual:
            block = bytearray(4 << 20)
            for at in range(0, len(block), 4096):
                block[at] = 1
            held.append(block)
        for _ in range(600):
            reads()
        with open(os.environ["out"], "w") as out:
            out.write("done\n")
      ''} ];
    }
  '';

  # What a resource manager does for a room: the control group of the room has
  # no process of its own, and the program of the room runs in a child of it.
  startRoom = pkgs.writeShellScript "start-room" ''
    room=/sys/fs/cgroup$(${pkgs.gnused}/bin/sed -n 's/^0:://p' /proc/self/cgroup)
    ${pkgs.coreutils}/bin/mkdir "$room/program"
    echo $$ > "$room/program/cgroup.procs"
    exec /run/current-system/sw/bin/nix-build-room "$1" "$2" "$3" "$room"
  '';

  # A client of a room: it names its build and the memory of the build, then
  # it talks to the Nix daemon.
  relay = pkgs.writeText "relay.py" ''
    import socket
    import sys
    import threading

    name, path, room_socket, memory = sys.argv[1], sys.argv[2], sys.argv[3], sys.argv[4]

    def pump(source, sink):
        while data := source.recv(65536):
            sink.sendall(data)
        sink.shutdown(socket.SHUT_WR)

    server = socket.socket(socket.AF_UNIX)
    server.bind(path)
    server.listen()
    while True:
        client, _ = server.accept()
        room = socket.socket(socket.AF_UNIX)
        room.connect(room_socket)
        room.sendall(f"{name} {memory}\n".encode())
        threading.Thread(target=pump, args=(client, room), daemon=True).start()
        threading.Thread(target=pump, args=(room, client), daemon=True).start()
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
      memorySize = 3072;
      additionalPaths = [ busybox ];
    };

    system.stateVersion = "26.05";
  };

  testScript = ''
    import json
    import time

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

    mib = 1024**2

    def open_room(room, memory, limit=None):
        limits = "" if limit is None else f" -p MemoryMax={limit} -p MemorySwapMax=0"
        machine.succeed(
            f"systemd-run --unit=room-{room} --collect -p Delegate=yes{limits} ${startRoom} {room} {memory} 2"
        )
        machine.wait_until_succeeds(f"test -S ${rooms}/{room}/socket")

    def start_in_room(name, expression, room, memory):
        machine.succeed(
            f"python3 ${relay} {name} /tmp/{name}.sock ${rooms}/{room}/socket {memory}"
            f" > /dev/null 2>&1 & echo $! > /tmp/{name}.pid"
        )
        machine.wait_until_succeeds(f"test -S /tmp/{name}.sock")
        machine.succeed(
            f"(if NIX_REMOTE=unix:///tmp/{name}.sock nix-build --no-out-link {expression} > /tmp/{name}.log 2>&1;"
            f" then echo 0; else echo 1; fi > /tmp/{name}.status) > /dev/null 2>&1 &"
        )

    def finish_in_room(name):
        machine.wait_until_succeeds(f"test -s /tmp/{name}.status", timeout=120)
        machine.succeed(f"kill $(cat /tmp/{name}.pid)")
        machine.wait_until_succeeds(f"test -e /run/nix-builds/results/{name}", timeout=60)
        return (
            int(machine.succeed(f"cat /tmp/{name}.status")),
            machine.succeed(f"cat /tmp/{name}.log"),
            json.loads(machine.succeed(f"cat /run/nix-builds/results/{name}")),
        )

    def in_room(name, expression, room, memory):
        start_in_room(name, expression, room, memory)
        return finish_in_room(name)

    with subtest("a room has a socket, and its directory says how much its builds can have"):
        open_room(1, 1024 * mib)
        assert machine.succeed("cat ${rooms}/1/size").split() == [str(1024 * mib), "2"]
        assert machine.succeed("stat -c '%a %U %G' ${rooms}/1/socket").split() == ["660", "root", "root"]

    with subtest("a build in a room runs in a control group of its own, and the room says what the build took"):
        status, output, usage = in_room("own-group", "${ownGroup}", 1, 256 * mib)
        assert status == 0, output
        membership = machine.succeed(f"cat {output.splitlines()[-1]}").strip()
        assert membership == "0::/system.slice/room-1.service/build-own-group", membership
        assert usage["result"] == "success" and usage["memory_peak"] > 0 and usage["cpu_usec"] > 0, usage
        machine.wait_until_fails("test -e /sys/fs/cgroup/system.slice/room-1.service/build-own-group")

    with subtest("a build over its memory ends alone, and the room says why"):
        run = machine.succeed(invocation)
        status, output, usage = in_room("over-the-limit", "${medium}", 1, 256 * mib)
        assert status != 0 and usage["result"] == "oom-kill" and usage["memory_limit_hits"] > 0, (output, usage)
        assert machine.succeed(invocation) == run, "the nix daemon restarted"
        machine.succeed("systemctl is-active room-1.service")

    with subtest("the same build has room with more memory"):
        status, output, usage = in_room("in-the-limit", "${medium}", 1, 512 * mib)
        assert status == 0 and usage["result"] == "success" and usage["memory_limit_hits"] == 0, (output, usage)
        assert usage["memory_peak"] > 256 * mib, usage

    with subtest("a build that the kernel ends for the memory of its room was not at its own limit"):
        open_room(2, 768 * mib, limit="768M")
        builds = {
            "first": "${held "first"}",
            "second": "${held "second"}",
            "third": "${held "third"}",
            "fourth": "${held "fourth"}",
        }
        for name, expression in builds.items():
            start_in_room(name, expression, 2, 512 * mib)
        ended = [finish_in_room(name)[2] for name in builds]
        evicted = [usage for usage in ended if usage["result"] == "oom-kill"]
        assert len(evicted) >= 1 and all(usage["memory_limit_hits"] == 0 for usage in ended), ended
        machine.succeed("systemctl is-active room-2.service")

    with subtest("a room that ends takes its builds and its directory with it"):
        start_in_room("left", "${held "left"}", 1, 512 * mib)
        machine.wait_until_succeeds("test -e /sys/fs/cgroup/system.slice/room-1.service/build-left/cgroup.procs")
        machine.succeed("systemctl stop room-1.service room-2.service")
        machine.wait_until_fails("test -e ${rooms}/1 || test -e ${rooms}/2")
        machine.wait_until_fails("test -e /sys/fs/cgroup/system.slice/room-1.service")
        machine.wait_until_succeeds("test -s /tmp/left.status")
        assert machine.succeed("cat /tmp/left.status").strip() == "1"

    with subtest("a build that fills its memory and does no more work ends early, as a build over its memory"):
        open_room(3, 2048 * mib)
        started = time.monotonic()
        status, output, usage = in_room("stalls", "${stalls}", 3, 1024 * mib)
        print(f"the build that stalls ended after {time.monotonic() - started:.0f} seconds: {usage}")
        assert status != 0 and usage["result"] == "oom-kill" and usage["memory_limit_hits"] > 0, (output, usage)
        machine.succeed(
            f"journalctl -u room-3.service -o cat | grep -q 'build-stalls was at its limit of {1024 * mib} bytes for 30 seconds'"
        )
        machine.succeed("systemctl is-active room-3.service")

    with subtest("the same build with enough memory runs to its end"):
        started = time.monotonic()
        status, output, usage = in_room("has-memory", "${stalls}", 3, 2048 * mib)
        print(f"the build with enough memory ended after {time.monotonic() - started:.0f} seconds: {usage}")
        assert status == 0 and usage["result"] == "success", (output, usage)
        machine.fail("journalctl -u room-3.service -o cat | grep -q 'build-has-memory was at its limit'")
  '';
}
