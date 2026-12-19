{
  pkgs,
  ...
}:
let
  cluster = import ./lib/slurm-on-cephfs-cluster.nix {
    inherit pkgs;
    inherit (pkgs) lib;
  };
in
pkgs.testers.runNixOSTest {
  name = "slurm-on-cephfs-job-roundtrip";

  inherit (cluster) nodes;

  testScript = ''
    ${cluster.bootstrapScript}

    with subtest("storage_c submits an sbatch job that writes to cephfs"):
        out = storage_c.succeed(
            "sbatch --no-requeue --ntasks=1 --time=5 "
            "--output=/mnt/ceph/job-output-%j.txt "
            "--wrap='echo cephfs-roundtrip-ok'"
        ).strip()
        assert "Submitted batch job" in out, f"sbatch failed: {out!r}"
        job_id = out.split()[-1]

    with subtest("output file appears on cephfs with expected content"):
        v = storage_c.wait_until_succeeds(
            f"test -s /mnt/ceph/job-output-{job_id}.txt "
            f"&& cat /mnt/ceph/job-output-{job_id}.txt",
            timeout=180,
        ).strip()
        assert v == "cephfs-roundtrip-ok", (
            f"unexpected job output: {v!r}"
        )
        print("INVARIANT HELD: sbatch job ran on a compute node + "
              "wrote output to cephfs visible on slurmctld node")
  '';
}
