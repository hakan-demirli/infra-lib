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
      coresPerSocket = 4;
      threadsPerCore = 1;
      ramMb = 4096;
    }
  ];
in
pkgs.testers.runNixOSTest {
  name = "slurm-smaller-node-stays-out";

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

  testScript = ''
    start_all()
    controller.wait_for_unit("slurmctld.service")
    compute1.wait_for_unit("slurmd.service")

    with subtest("a node with less hardware than its inventory entry takes no jobs"):
        controller.wait_until_succeeds("sinfo -h -N -n compute1 -o '%T' | grep -qx inval", timeout=120)
        reason = controller.succeed("sinfo -h -N -n compute1 -o '%E'")
        assert "Low socket*core*thread count" in reason, reason
        assert "Low RealMemory" in reason, reason
  '';
}
