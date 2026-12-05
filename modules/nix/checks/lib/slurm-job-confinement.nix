{ pkgs, ... }:
let
  testlib = import ./lib.nix { inherit pkgs; };

  clusterNodes = [
    {
      hostName = "controller";
      sockets = 1;
      coresPerSocket = 2;
      threadsPerCore = 1;
      ramMb = 2048;
    }
    {
      hostName = "compute1";
      sockets = 1;
      coresPerSocket = 2;
      threadsPerCore = 1;
      ramMb = 1536;
    }
  ];

  limits = pkgs.writeShellScript "job-limits" ''
    cgroup=/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup)
    job=''${cgroup%%/step_*}
    echo "cpus=$(cat "$job/cpuset.cpus.effective") memory=$(cat "$job/memory.max") swap=$(cat "$job/memory.swap.max")"
  '';

  hold = pkgs.writeShellScript "job-hold-memory" ''
    head -c "$1" /dev/zero | tail > /dev/null
  '';
in
pkgs.testers.runNixOSTest {
  name = "slurm-job-confinement";

  nodes = {
    controller = testlib.mkSlurmMaster {
      hostName = "controller";
      inherit clusterNodes;
    };
    compute1 = {
      imports = [
        (testlib.mkSlurmCompute {
          hostName = "compute1";
          masterHostname = "controller";
          inherit clusterNodes;
          adopt = false;
        })
      ];
      zramSwap.enable = true;
      # The test instrumentation panics on every OOM; the hosts keep the kernel default.
      boot.kernel.sysctl."vm.panic_on_oom" = 0;
    };
  };

  testScript = ''
    start_all()
    controller.wait_for_unit("slurmctld.service")
    compute1.wait_for_unit("slurmd.service")
    controller.wait_until_succeeds("sinfo -h -N -n compute1 -o '%T' | grep -qx idle", timeout=120)
    compute1.succeed("swapon --noheadings --show=NAME | grep -q zram")

    def run(command, output="/dev/null"):
        job = controller.succeed(
            f"sbatch --parsable -c1 --mem=128M --output={output} --wrap '{command}'"
        ).strip()
        controller.wait_until_succeeds(
            f"scontrol -o show job {job} | grep -qE 'JobState=(COMPLETED|FAILED|OUT_OF_MEMORY)'",
            timeout=120,
        )
        return controller.succeed(f"scontrol -o show job {job}").split("JobState=")[1].split()[0]

    with subtest("a job gets its cores and its memory, and no swap"):
        assert run("${limits}", output="/tmp/limits.out") == "COMPLETED"
        fields = dict(field.split("=", 1) for field in compute1.succeed("cat /tmp/limits.out").split())
        assert fields["cpus"] in ("0", "1"), fields
        assert fields["memory"] == str(128 * 1024 * 1024), fields
        assert fields["swap"] == "0", fields

    with subtest("a job within its memory completes"):
        assert run("${hold} 32M") == "COMPLETED"

    with subtest("a job over its memory is killed instead of swapping"):
        assert run("${hold} 512M") == "OUT_OF_MEMORY"
  '';
}
