{
  pkgs,
  ...
}:
let
  ha = import ./lib/slurm-ha-cluster.nix {
    inherit pkgs;
    inherit (pkgs) lib;
  };
in
pkgs.testers.runNixOSTest {
  name = "slurm-ha-failover-on-primary-death";

  inherit (ha) nodes;

  testScript = ''
    ${ha.bootstrapScript}

    with subtest("kill the primary slurmctld"):
        ctld_a.succeed("systemctl stop slurmctld.service")

    with subtest("backup takes over"):
        wait_for_backup_takeover()
        print("INVARIANT HELD: backup slurmctld took over within "
              "SlurmctldTimeout after primary died")
  '';
}
