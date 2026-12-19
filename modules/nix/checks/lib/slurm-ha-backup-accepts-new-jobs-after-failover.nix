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
  name = "slurm-ha-backup-accepts-new-jobs-after-failover";

  inherit (ha) nodes;

  testScript = ''
    ${ha.bootstrapScript}

    with subtest("failover to backup"):
        ctld_a.succeed("systemctl stop slurmctld.service")
        wait_for_backup_takeover()

    with subtest("backup accepts a new sbatch submission"):
        out = ctld_b.succeed(
            "sbatch --wrap='echo hello-from-failed-over-cluster' "
            "-J post-failover-job"
        ).strip()
        assert "Submitted batch job" in out, (
            f"backup ctld rejected new submission post-failover: {out!r}"
        )
        print("INVARIANT HELD: backup ctld is fully operational and "
              "accepts new sbatch submissions after takeover")
  '';
}
