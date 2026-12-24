{
  inputs,
  self,
  libRoot,
  lib,
  inventory,
}:
with lib;
let
  moduleCandidates =
    ref:
    let
      parsed = builtins.match "^(infra|self):([a-z0-9][a-z0-9_.-]*(/[a-z0-9][a-z0-9_.-]*)*)$" ref;
      source = elemAt parsed 0;
      relative = elemAt parsed 1;
      root = if source == "infra" then libRoot else self;
    in
    if parsed == null then
      throw "mkHost: module reference '${ref}' must use an explicit infra: or self: owner and a safe relative path"
    else
      [
        (root + "/modules/${relative}.nix")
        (root + "/modules/${relative}/default.nix")
      ];

  findModule =
    describe: ref:
    let
      candidates = moduleCandidates ref;
      hit = findFirst pathExists null candidates;
    in
    if hit != null then
      hit
    else
      throw ''
        mkHost: ${describe ref}
        Searched:
        ${concatStringsSep "\n" (map (p: "  - ${toString p}") candidates)}
      '';

  resolveModule = findModule (ref: "cannot resolve explicit module reference '${ref}'.");

  baseLinuxModules = [
    inputs.sops-nix.nixosModules.sops
    inputs.disko.nixosModules.disko
    inputs.impermanence.nixosModules.impermanence
    (libRoot + "/modules/common/host-identity.nix")
    (libRoot + "/modules/common/cluster-users.nix")
    (libRoot + "/modules/common/deployment-role-secrets.nix")
    (libRoot + "/modules/common/host-disko.nix")
    (libRoot + "/modules/common/btrfs.nix")
    (libRoot + "/modules/common/cpu-microcode.nix")
    (libRoot + "/modules/common/node-exporter.nix")
    (libRoot + "/modules/common/auto-upgrade.nix")
    (libRoot + "/modules/common/smartctl-exporter.nix")
    (libRoot + "/modules/common/ipmi-exporter.nix")
    (libRoot + "/modules/common/cluster-services.nix")
    (libRoot + "/modules/common/vector-shipper.nix")
    (libRoot + "/modules/common/sshd.nix")
    (libRoot + "/modules/common/overlays.nix")
    (libRoot + "/modules/common/oci-security-list.nix")
    (libRoot + "/modules/system/boot")
    (libRoot + "/modules/system/boot-path.nix")
    (libRoot + "/modules/system/impermanence.nix")
    (libRoot + "/modules/system/ephemeral-root.nix")
    (libRoot + "/modules/system/disk-encryption.nix")
    (libRoot + "/modules/system/local-storage.nix")
    (libRoot + "/modules/system/home-storage")
  ];

  srvosIfServer = host: optional (host.location.kind == "rack") inputs.srvos.nixosModules.server;

  baseDarwinModules = optional (inputs ? nix-darwin) (
    libRoot + "/modules/common/host-identity-darwin.nix"
  );

  deploymentRoleModulesFor =
    host:
    let
      resolveForDeploymentRole =
        deploymentRoleId:
        findModule (
          ref:
          "host '${host.id}' deployment role '${deploymentRoleId}' references module '${ref}' which does not exist."
        );
    in
    unique (
      concatMap (
        deploymentRoleId:
        map (resolveForDeploymentRole deploymentRoleId)
          inventory.deploymentRoles.${deploymentRoleId}.modules
      ) (sort lessThan host.deployment_roles)
    );

  hostOverride =
    host:
    let
      p = self + "/modules/hosts/${host.id}.nix";
    in
    optional (pathExists p) p;

  mainboardModule =
    host:
    if host.hardware.mainboard == null then
      [ ]
    else
      let
        mb = host.hardware.mainboard;
        consumerPath = self + "/modules/hardware/${mb}.nix";
        libPath = libRoot + "/modules/hardware/${mb}.nix";
      in
      if pathExists consumerPath then
        [ consumerPath ]
      else if pathExists libPath then
        [ libPath ]
      else
        throw ''
          mkHost: host '${host.id}' declares hardware.mainboard='${mb}' but no matching module exists.
          Searched (in order):
            - ${toString consumerPath}
            - ${toString libPath}
        '';

  nixosHardwareModule =
    host:
    let
      quirk = host.labels.nixos_hardware or null;
    in
    if quirk == null then
      [ ]
    else if !(inputs ? nixos-hardware) then
      throw "mkHost: host '${host.id}' declares labels.nixos_hardware='${quirk}' but inputs.nixos-hardware is not wired into the flake."
    else
      let
        p = inputs.nixos-hardware + "/${quirk}";
      in
      if pathExists p then
        [ p ]
      else
        throw "mkHost: host '${host.id}' declares labels.nixos_hardware='${quirk}' but nixos-hardware has no such path (${toString p}).";

  accounts = import ./accounts.nix { inherit lib; };

  specialArgsFor = host: {
    inherit inputs self host;
    cluster = inventory;
    hostName = host.id;
    owner = accounts.ownerOf inventory host;
  };

  sharedHostFacts = [
    "id"
    "deployment_roles"
    "topology_roles"
    "hardware"
    "location"
    "ownership"
    "lifecycle"
    "asset"
    "labels"
    "cluster"
  ];

  linuxHostFacts = sharedHostFacts ++ [
    "nics"
    "bmc"
    "disko"
    "ceph"
    "local_storage"
    "boot"
    "impermanence"
    "bgp"
    "slurm_features"
    "slurm_gres"
    "slurm_weight"
  ];

  linuxHostModules =
    host:
    mainboardModule host
    ++ nixosHardwareModule host
    ++ deploymentRoleModulesFor host
    ++ hostOverride host;

  buildNixos =
    host:
    inputs.nixpkgs.lib.nixosSystem {
      system = host.hardware.arch;
      specialArgs = specialArgsFor host;
      modules =
        baseLinuxModules
        ++ srvosIfServer host
        ++ linuxHostModules host
        ++ [
          {
            cluster.host = getAttrs linuxHostFacts host;
            system.configurationRevision = self.rev or self.dirtyRev or self.narHash or null;
          }
        ];
    };

  buildDarwin =
    host:
    if !(inputs ? nix-darwin) then
      throw "host '${host.id}' has arch '${host.hardware.arch}' but inputs.nix-darwin is missing"
    else
      inputs.nix-darwin.lib.darwinSystem {
        system = host.hardware.arch;
        specialArgs = specialArgsFor host;
        modules =
          baseDarwinModules
          ++ mainboardModule host
          ++ deploymentRoleModulesFor host
          ++ hostOverride host
          ++ [ { cluster.host = getAttrs sharedHostFacts host; } ];
      };

  isNixosHost = h: h.hardware.os == "linux";
  isDarwinHost = h: h.hardware.os == "darwin";

  mkHost =
    host:
    if isNixosHost host then
      buildNixos host
    else if isDarwinHost host then
      buildDarwin host
    else
      throw "host '${host.id}' has unsupported os '${host.hardware.os}' for closure build";

  buildable =
    h:
    !(elem h.state [
      "retired"
      "planned"
    ]);

  buildableHosts = isKind: filterAttrs (_: h: isKind h && buildable h) inventory.hosts;
in
{
  inherit mkHost resolveModule;

  nixosConfigurations = mapAttrs (_: mkHost) (buildableHosts isNixosHost);

  darwinConfigurations = mapAttrs (_: mkHost) (buildableHosts isDarwinHost);

  nixosModules = mapAttrs (_: host: {
    imports = baseLinuxModules ++ linuxHostModules host;
  }) (buildableHosts isNixosHost);
}
