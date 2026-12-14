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
in
pkgs.testers.runNixOSTest {
  name = "slurm-controller-returns-after-crash";

  nodes = {
    controller = testlib.mkSlurmMaster {
      hostName = "controller";
      inherit clusterNodes;
    };
    compute1 = testlib.mkSlurmCompute {
      hostName = "compute1";
      masterHostname = "controller";
      inherit clusterNodes;
      adopt = false;
    };
  };

  testScript =
    { nodes, ... }:
    ''
      start_all()
      controller.wait_for_unit("slurmctld.service")
      compute1.wait_for_unit("slurmd.service")
      controller.wait_until_succeeds("sinfo -h -N -n compute1 -o '%T' | grep -qx idle", timeout=120)

      with subtest("a clean stop saves the controller state"):
          controller.succeed("systemctl restart slurmctld.service")
          controller.succeed("test -e ${nodes.controller.services.slurm.stateSaveLocation}/assoc_usage")

      with subtest("slurmctld returns after its process dies"):
          crashed = controller.succeed("systemctl show -P MainPID slurmctld.service").strip()
          controller.succeed(f"kill -s KILL {crashed}")
          controller.wait_until_succeeds(
              f"systemctl show -P MainPID slurmctld.service | grep -vx -e 0 -e {crashed}", timeout=60
          )
          controller.wait_for_unit("slurmctld.service")
          controller.wait_until_succeeds("sinfo -h -N -n compute1 -o '%T' | grep -qx idle", timeout=120)
    '';
}
