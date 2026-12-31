{
  pkgs,
  self,
  inputs,
  ...
}:
{
  inventory-validation = import ./inventory-validation.nix { inherit pkgs self; };
  intent-account-scope = import ./intent-account-scope.nix { inherit pkgs self; };
  intent-slurm-daemons = import ./intent-slurm-daemons.nix { inherit pkgs self; };
  accounts = import ./accounts.nix { inherit pkgs self; };
  deployment-role-secrets = import ./deployment-role-secrets.nix { inherit pkgs self; };
  disko-wiring = import ./disko-wiring.nix { inherit pkgs self; };
  disko-installer-contract = import ./disko-installer-contract.nix { inherit pkgs self; };
  disko-installer-console = import ./disko-installer-console.nix { inherit pkgs self inputs; };
  disk-encryption = import ./disk-encryption.nix { inherit pkgs self inputs; };
  disk-encryption-layouts = import ./disk-encryption-layouts.nix { inherit pkgs self inputs; };
  impermanence-rollback = import ./impermanence-rollback.nix { inherit pkgs self inputs; };
  boot-policy = import ./boot-policy.nix { inherit pkgs self inputs; };
  boot-assessment = import ./boot-assessment.nix { inherit pkgs self; };
  boot-path-contract = import ./boot-path-contract.nix { inherit pkgs self inputs; };
  fleet-upgrade = import ./fleet-upgrade.nix { inherit pkgs self; };
  fleet-upgrade-push = import ./fleet-upgrade-push.nix { inherit pkgs self; };
  slurm-switch-keeps-jobs = import ./slurm-switch-keeps-jobs.nix { inherit pkgs; };
  slurm-rebooted-node-returns = import ./slurm-rebooted-node-returns.nix { inherit pkgs; };
  slurm-accounting = import ./slurm-accounting.nix { inherit pkgs; };
  slurm-controller-returns-after-crash = import ./slurm-controller-returns-after-crash.nix {
    inherit pkgs;
  };
  slurm-job-confinement = import ./slurm-job-confinement.nix { inherit pkgs; };
  slurm-smaller-node-stays-out = import ./slurm-smaller-node-stays-out.nix { inherit pkgs; };
  origin-loader = import ./origin-loader.nix { inherit pkgs; };
  relocated-closure = import ./relocated-closure.nix { inherit pkgs; };
  fleet-deploy-controller = import ./fleet-deploy-controller.nix { inherit pkgs self; };
  impermanence-contract = import ./impermanence-contract.nix {
    inherit pkgs self inputs;
  };
  local-storage-contract = import ./local-storage-contract.nix {
    inherit pkgs self inputs;
  };
  local-storage-vm = import ./local-storage-vm.nix {
    inherit pkgs self inputs;
  };
  home-storage-contract = import ./home-storage-contract.nix {
    inherit pkgs self inputs;
  };
  home-storage-vm = import ./home-storage-vm.nix {
    inherit pkgs self;
  };
  module-contracts = import ./module-contracts.nix {
    inherit pkgs self inputs;
  };
  explicit-module-resolution = import ./explicit-module-resolution.nix { inherit pkgs self; };
  cluster-fs-modules-smoke = import ./cluster-fs-modules-smoke.nix { inherit pkgs self; };
  mkhost-determinism = import ./mkhost-determinism.nix { inherit pkgs self; };
  ssh-key-rotation = import ./ssh-key-rotation.nix { inherit pkgs self; };
  ssh-host-key-persistence = import ./ssh-host-key-persistence.nix {
    inherit pkgs self inputs;
  };
  user-offboarding = import ./user-offboarding.nix { inherit pkgs self; };
  libvirtd-shutdown = import ./libvirtd-shutdown.nix { inherit pkgs self; };
  libvirtd-machined-socket = import ./libvirtd-machined-socket.nix { inherit pkgs self; };
  btrfs-reclaim = import ./btrfs-reclaim.nix { inherit pkgs self; };
  bees = import ./bees.nix { inherit pkgs self; };
  virt-host-smoke = import ./virt-host-smoke.nix { inherit pkgs self; };
  headscale-ha-shared-state-via-postgres = import ./headscale-ha-shared-state-via-postgres.nix {
    inherit pkgs;
  };
  headscale-policy = import ./headscale-policy.nix { inherit pkgs self; };
  headscale-codegen = import ./headscale-codegen.nix { inherit pkgs self; };
  slurm-on-cephfs-job-roundtrip = import ./slurm-on-cephfs-job-roundtrip.nix { inherit pkgs; };
  slurm-on-cephfs-output-readable-from-other-compute =
    import ./slurm-on-cephfs-output-readable-from-other-compute.nix
      { inherit pkgs; };
  slurm-on-cephfs-concurrent-jobs-dont-interfere =
    import ./slurm-on-cephfs-concurrent-jobs-dont-interfere.nix
      { inherit pkgs; };
  slurm-ha-shared-queue-state = import ./slurm-ha-shared-queue-state.nix { inherit pkgs; };
  slurm-ha-failover-on-primary-death = import ./slurm-ha-failover-on-primary-death.nix {
    inherit pkgs;
  };
  slurm-ha-queue-survives-failover = import ./slurm-ha-queue-survives-failover.nix { inherit pkgs; };
  slurm-ha-backup-accepts-new-jobs-after-failover =
    import ./slurm-ha-backup-accepts-new-jobs-after-failover.nix
      { inherit pkgs; };
  slurm-ha-primary-returns-to-service = import ./slurm-ha-primary-returns-to-service.nix {
    inherit pkgs;
  };
  slurm-ha-running-jobs-continue-after-failover =
    import ./slurm-ha-running-jobs-continue-after-failover.nix
      { inherit pkgs; };
  kexec-bundle-smoke = import ./kexec-bundle-smoke.nix { inherit pkgs self; };
  private-cluster = import ./private-cluster.nix { inherit pkgs self; };
  shared-cluster = import ./shared-cluster.nix { inherit pkgs self; };
  cluster-isolation = import ./cluster-isolation.nix { inherit pkgs self; };
  subnet-routes = import ./subnet-routes.nix { inherit pkgs self; };
  subnet-route-access = import ./subnet-route-access.nix { inherit pkgs self; };
  exit-node-access = import ./exit-node-access.nix { inherit pkgs self inputs; };
  peer-relay-access = import ./peer-relay-access.nix { inherit pkgs self inputs; };
  oci-security-list = import ./oci-security-list.nix { inherit pkgs self; };
  bootstrap-tag = import ./bootstrap-tag.nix { inherit pkgs; };
  headscale-deleted-node = import ./headscale-deleted-node.nix { inherit pkgs; };
  headscale-retired-node = import ./headscale-retired-node.nix { inherit pkgs; };
  taildrive = import ./taildrive.nix { inherit pkgs; };
  harmonia = import ./harmonia.nix { inherit pkgs; };
  buildbarn = import ./buildbarn.nix { inherit pkgs; };
  nix-builds = import ./nix-builds.nix { inherit pkgs self; };
  nix-farm = import ./nix-farm.nix { inherit pkgs inputs; };
  nix-farm-daemon-aarch64 = import ./nix-farm-daemon-aarch64.nix { inherit pkgs inputs; };
  nix-farm-rooms = import ./nix-farm-rooms.nix { inherit pkgs inputs; };
  nixbot-agents = import ./nixbot-agents.nix { inherit pkgs inputs; };
  forgejo = import ./forgejo.nix { inherit pkgs inputs; };
  forgejo-merge-queue = import ./forgejo-merge-queue.nix { inherit pkgs inputs; };
  cephfs = import ./cephfs.nix {
    inherit pkgs;
    inherit self;
  };
  dev-fpga = import ./dev-fpga.nix { inherit pkgs self inputs; };
  unix-access-tiers = import ./unix-access-tiers.nix { inherit pkgs self inputs; };
  observability = import ./observability.nix { inherit pkgs self inputs; };
  analytics = import ./analytics.nix { inherit pkgs self inputs; };
  logs = import ./logs.nix { inherit pkgs self inputs; };
  alerts = import ./alerts.nix { inherit pkgs self inputs; };
  alertmanager-notifications = import ./alertmanager-notifications.nix {
    inherit pkgs self inputs;
  };
  hardware-health = import ./hardware-health.nix { inherit pkgs self inputs; };
  user-unit-metrics = import ./user-unit-metrics.nix { inherit pkgs; };
  home-revision-metrics = import ./home-revision-metrics.nix { inherit pkgs; };
  slurm-metrics = import ./slurm-metrics.nix { inherit pkgs self inputs; };
  cephfs-replicated-read-cross-client = import ./cephfs-replicated-read-cross-client.nix {
    inherit pkgs;
  };
  cephfs-fsync-durability-across-graceful-shutdown =
    import ./cephfs-fsync-durability-across-graceful-shutdown.nix
      { inherit pkgs; };
  cephfs-fsync-durability-across-hard-crash = import ./cephfs-fsync-durability-across-hard-crash.nix {
    inherit pkgs;
  };
  cephfs-writes-available-with-one-storage-down =
    import ./cephfs-writes-available-with-one-storage-down.nix
      { inherit pkgs; };
  cephfs-blocks-writes-when-min-size-violated =
    import ./cephfs-blocks-writes-when-min-size-violated.nix
      { inherit pkgs; };
  cephfs-mon-rejoin-after-graceful-shutdown = import ./cephfs-mon-rejoin-after-graceful-shutdown.nix {
    inherit pkgs;
  };
  cephfs-mon-rejoin-after-hard-crash = import ./cephfs-mon-rejoin-after-hard-crash.nix {
    inherit pkgs;
  };
  cephfs-osd-rejoin-after-graceful-shutdown = import ./cephfs-osd-rejoin-after-graceful-shutdown.nix {
    inherit pkgs;
  };
  cephfs-osd-rejoin-after-hard-crash = import ./cephfs-osd-rejoin-after-hard-crash.nix {
    inherit pkgs;
  };
}
