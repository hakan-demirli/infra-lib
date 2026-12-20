{ pkgs, self }:
let
  inherit (pkgs.stdenv.hostPlatform) system;
  busybox = pkgs.pkgsStatic.busybox;
  memoryMib = 256;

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
  hog = build "hog" "dd if=/dev/zero of=/dev/null bs=${toString (2 * memoryMib)}M count=1 && echo done > $out";
  after = build "after" "echo after > $out";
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

    nix.settings.substituters = pkgs.lib.mkForce [ ];
    boot.kernel.sysctl."vm.panic_on_oom" = 0;

    virtualisation = {
      memorySize = 2048;
      additionalPaths = [ busybox ];
    };

    system.stateVersion = "26.05";
  };

  testScript = ''
    machine.wait_for_unit("multi-user.target")

    client = "NIX_REMOTE=daemon nix-build --no-out-link"

    def build(expression):
        return machine.succeed(f"{client} {expression} 2>&1").splitlines()[-1]

    cgroup = "/sys/fs/cgroup/builds.slice/nix-daemon.service"
    invocation = "systemctl show -p InvocationID --value nix-daemon.service"

    with subtest("a build runs in the builds slice and gets its share of the CPUs"):
        membership, cores = machine.succeed(f"cat {build('${placement}')}").split()
        assert membership.startswith("0::/builds.slice/nix-daemon.service"), membership
        assert cores == "2", cores
        machine.succeed("grep -qx 'max-jobs = 2' /etc/nix/nix.conf")

    with subtest("the builds have a low CPU weight, no CPU limit and a memory limit"):
        assert machine.succeed("cat /sys/fs/cgroup/builds.slice/cpu.weight").strip() == "20"
        assert machine.succeed("cat /sys/fs/cgroup/builds.slice/cpu.max").split()[0] == "max"
        limit = str(${toString memoryMib} * 1024**2)
        assert machine.succeed(f"cat {cgroup}/memory.max").strip() == limit
        assert machine.succeed(f"cat {cgroup}/memory.swap.max").strip() == limit

    with subtest("a build over the memory limit fails, and the daemon stays up"):
        run = machine.succeed(invocation)
        machine.fail(f"{client} ${hog} 2>&1")
        machine.succeed(f"grep -q '^oom_kill [1-9]' {cgroup}/memory.events")
        assert machine.succeed(invocation) == run, "the nix daemon restarted"
        assert machine.succeed(f"cat {build('${after}')}").strip() == "after"
  '';
}
