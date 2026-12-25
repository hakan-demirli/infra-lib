{ lib }:
with lib;
with types;
let
  mac = strMatching "^([0-9a-fA-F]{2}:){5}[0-9a-fA-F]{2}$";
  ip4 = strMatching "^([0-9]{1,3}\\.){3}[0-9]{1,3}(/[0-9]{1,2})?$";
  ip4Octet = "(25[0-5]|2[0-4][0-9]|1[0-9][0-9]|[1-9]?[0-9])";
  ip4Address = strMatching "^(${ip4Octet}\\.){3}${ip4Octet}$";
  ip4Prefix = strMatching "^(${ip4Octet}\\.){3}${ip4Octet}/(3[0-2]|[12]?[0-9])$";
  ip6 = strMatching "^[0-9a-fA-F:]+(/[0-9]{1,3})?$";
  slug = strMatching "^[a-z0-9][a-z0-9_-]*$";
  hostId = strMatching "^[a-z][a-z0-9-]*[a-z0-9]$";
  date = strMatching "^[0-9]{4}-[0-9]{2}-[0-9]{2}$";
  tailnetTag = strMatching "^tag:[a-z0-9][a-z0-9-]*$";
  diskById = strMatching "^/dev/disk/by-id/[^/]+$";
  pciBusId = strMatching "^PCI:([0-9]+@)?[0-9]+:[0-9]+:[0-9]+$";
  nixCachePublicKey = strMatching "^[^:[:space:]]+:[A-Za-z0-9+/]+={0,2}$";

  memberRole = enum [
    "admin"
    "member"
    "viewer"
  ];

  userCohort = enum [
    "staff"
    "student"
    "reviewer"
    "device"
    "service"
  ];

  adminScope = enum [
    "fleet"
    "tailnet"
  ];

  topologyRole = enum [
    "admin-client"
    "compute"
    "login"
    "storage"
    "controller"
    "mgmt"
    "external"
  ];

  osFamily = enum [
    "linux"
    "darwin"
    "openwrt"
    "ubuntu"
    "pebbleos"
    "sonic"
    "frr"
    "generic"
  ];

  hardwareArch = enum [
    "x86_64-linux"
    "aarch64-linux"
    "riscv64-linux"
    "x86_64-darwin"
    "aarch64-darwin"
    "arm-none-eabi"
  ];

  secretPath = submodule {
    options = {
      source_key = mkOption { type = str; };
      path = mkOption { type = str; };
      owner = mkOption {
        type = str;
        default = "root";
      };
      group = mkOption {
        type = str;
        default = "root";
      };
      mode = mkOption {
        type = str;
        default = "0400";
      };
    };
  };

  systemAccount = submodule {
    options = {
      username = mkOption { type = strMatching "^[a-z_][a-z0-9_-]{0,31}$"; };
      uid = mkOption { type = ints.between 1000 65535; };
      shell = mkOption {
        type = enum [
          "bash"
          "zsh"
          "fish"
          "nushell"
        ];
        default = "bash";
      };
      groups = mkOption {
        type = listOf str;
        default = [ ];
      };
      hashed_password_key = mkOption {
        type = nullOr str;
        default = null;
      };
    };
  };

  networkEgress = submodule {
    options = {
      via = mkOption {
        type = nullOr hostId;
        default = null;
      };
      upstream_dns = mkOption {
        type = listOf ip4;
        default = [ ];
      };
      it_registered_macs = mkOption {
        type = listOf mac;
        default = [ ];
      };
    };
  };

  site = _: {
    options = {
      id = mkOption { type = slug; };
      location = mkOption {
        type = str;
        default = "";
      };
      power_budget_kw = mkOption {
        type = ints.positive;
        default = 1;
      };
      cooling = mkOption {
        type = enum [
          "air"
          "liquid"
          "hybrid"
        ];
        default = "air";
      };
    };
  };

  rack = _: {
    options = {
      id = mkOption { type = slug; };
      site = mkOption { type = slug; };
      position = mkOption {
        type = str;
        default = "";
      };
      power_kw = mkOption {
        type = numbers.positive;
        default = 10;
      };
      switch_id = mkOption {
        type = nullOr str;
        default = null;
      };
    };
  };

  network = _: {
    options = {
      id = mkOption { type = slug; };
      purpose = mkOption {
        type = str;
        default = "";
      };
      vlan_id = mkOption {
        type = nullOr (ints.between 0 4094);
        default = null;
      };
      prefix_v4 = mkOption {
        type = nullOr ip4;
        default = null;
      };
      prefix_v6 = mkOption {
        type = nullOr ip6;
        default = null;
      };
      gateway_v4 = mkOption {
        type = nullOr ip4;
        default = null;
      };
      gateway_v6 = mkOption {
        type = nullOr ip6;
        default = null;
      };
      bgp_asn = mkOption {
        type = nullOr ints.positive;
        default = null;
      };
      vrf = mkOption {
        type = nullOr slug;
        default = null;
      };
      qos_class = mkOption {
        type = enum [
          "best-effort"
          "priority"
          "lossless"
        ];
        default = "best-effort";
      };
      egress = mkOption {
        type = networkEgress;
        default = { };
      };
      tailnet_router = mkOption {
        type = nullOr hostId;
        default = null;
        description = "Tailnet host that routes the routed hosts of this network into the tailnet.";
      };
    };
  };

  deploymentRole = _: {
    options = {
      id = mkOption { type = slug; };
      description = mkOption {
        type = str;
        default = "";
      };
      kind = mkOption {
        type = enum [
          "nixos"
          "darwin"
        ];
        default = "nixos";
      };
      modules = mkOption {
        type = listOf (strMatching "^(infra|self):[a-z0-9][a-z0-9_.-]*(/[a-z0-9][a-z0-9_.-]*)*$");
        default = [ ];
        description = "Modules with an explicit library or consumer owner and no relative path traversal.";
      };
      secret_paths = mkOption {
        type = attrsOf secretPath;
        default = { };
      };
    };
  };

  user = _: {
    options = {
      id = mkOption { type = slug; };
      kind = mkOption {
        type = enum [
          "human"
          "service"
          "machine"
        ];
        default = "human";
      };
      cohort = mkOption {
        type = userCohort;
        default = "staff";
      };
      admin_scopes = mkOption {
        type = listOf adminScope;
        default = [ ];
        description = "Global control-plane authority; never grants a Unix account, groups, sudo, or root SSH.";
      };
      keys = mkOption {
        type = submodule {
          options = {
            ssh = mkOption {
              type = listOf str;
              default = [ ];
            };
            age = mkOption {
              type = listOf str;
              default = [ ];
            };
            u2f = mkOption {
              type = listOf str;
              default = [ ];
            };
          };
        };
        default = { };
      };
      system_account = mkOption {
        type = nullOr systemAccount;
        default = null;
      };
      allowed_hosts = mkOption {
        type = listOf str;
        default = [ "all" ];
      };
      xrdp_access = mkOption {
        type = bool;
        default = false;
      };
      expires = mkOption {
        type = nullOr date;
        default = null;
      };
      archived = mkOption {
        type = bool;
        default = false;
      };
      archived_at = mkOption {
        type = nullOr date;
        default = null;
      };
      headscale_user = mkOption {
        type = nullOr slug;
        default = null;
      };
      labels = mkOption {
        type = attrsOf str;
        default = { };
      };
    };
  };

  teamMember = submodule {
    options = {
      user = mkOption { type = slug; };
      role = mkOption {
        type = memberRole;
        default = "member";
      };
    };
  };

  team = _: {
    options = {
      id = mkOption { type = slug; };
      description = mkOption {
        type = str;
        default = "";
      };
      members = mkOption {
        type = listOf teamMember;
        default = [ ];
      };
      maintainers = mkOption {
        type = listOf slug;
        default = [ ];
      };
      labels = mkOption {
        type = attrsOf str;
        default = { };
      };
    };
  };

  unixAccessTier = _: {
    options = {
      id = mkOption { type = slug; };
      description = mkOption {
        type = str;
        default = "";
      };
      ssh = mkOption {
        type = submodule {
          options = {
            allowed = mkOption {
              type = bool;
              default = true;
            };
          };
        };
        default = { };
      };
      sudo = mkOption {
        type = submodule {
          options.extra_rule = mkOption {
            type = nullOr (strMatching ".+");
            default = null;
          };
        };
        default = { };
      };
      groups = mkOption {
        type = listOf str;
        default = [ ];
        description = "Supplementary Unix groups granted by this tier.";
      };
      root_ssh = mkOption {
        type = bool;
        default = false;
        description = "Whether users receiving this tier also contribute their SSH keys to root.";
      };
    };
  };

  nic = submodule {
    options = {
      name = mkOption { type = str; };
      mac = mkOption { type = mac; };
      network = mkOption { type = slug; };
      bond = mkOption {
        type = nullOr slug;
        default = null;
      };
      role = mkOption {
        type = enum [
          "data"
          "mgmt"
          "bmc"
          "storage"
          "dpu"
        ];
        default = "data";
      };
      ipv4 = mkOption {
        type = nullOr ip4;
        default = null;
      };
      ipv6 = mkOption {
        type = nullOr ip6;
        default = null;
      };
    };
  };

  bmc = submodule {
    options = {
      mac = mkOption { type = mac; };
      network = mkOption { type = slug; };
      vendor = mkOption {
        type = enum [
          "supermicro"
          "dell"
          "hpe"
          "lenovo"
          "asrock"
          "other"
        ];
        default = "other";
      };
      ipmi_user = mkOption {
        type = str;
        default = "ADMIN";
      };
    };
  };

  hw = submodule {
    options = {
      chassis = mkOption {
        type = str;
        default = "";
      };
      cpu_sockets = mkOption { type = ints.positive; };
      cpu_cores_per_socket = mkOption { type = ints.positive; };
      cpu_threads_per_core = mkOption { type = ints.positive; };
      cpu_efficiency_cores_per_socket = mkOption {
        type = ints.unsigned;
        default = 0;
        description = ''
          Efficiency cores per socket of a hybrid CPU, such as the E-cores
          of Intel processors. An efficiency core has one thread.
          cpu_cores_per_socket and cpu_threads_per_core then describe the
          performance cores, and Slurm gives only those to jobs.
        '';
      };
      cpu_vendor = mkOption {
        type = enum [
          "amd"
          "intel"
          "apple"
          "qualcomm"
          "mediatek"
          "samsung"
          "sifive"
          "ampere"
          "axera"
          "sifli"
        ];
      };
      cpu_model = mkOption {
        type = str;
        default = "";
      };
      simd_arch = mkOption {
        type = nullOr str;
        default = null;
      };
      ram_mib = mkOption { type = ints.positive; };
      arch = mkOption { type = hardwareArch; };
      os = mkOption {
        type = osFamily;
        default = "linux";
      };
      mainboard = mkOption {
        type = nullOr slug;
        default = null;
      };
      vendor = mkOption {
        type = nullOr slug;
        default = null;
      };
      gpu = mkOption {
        type = nullOr (enum [
          "nvidia"
          "amd"
          "intel"
          "amd+nvidia"
          "intel+nvidia"
          "apple-silicon"
        ]);
        default = null;
      };
      gpu_bus_ids = mkOption {
        type = submodule {
          options = {
            amd = mkOption {
              type = nullOr pciBusId;
              default = null;
            };
            intel = mkOption {
              type = nullOr pciBusId;
              default = null;
            };
            nvidia = mkOption {
              type = nullOr pciBusId;
              default = null;
            };
          };
        };
        default = { };
        description = "PCI bus IDs of the GPUs of a hybrid system, in the form \"PCI:bus:device:function\". Find them with `lspci -k | grep -EA3 '3D|VGA'`.";
      };
      nixos_hardware = mkOption {
        type = nullOr str;
        default = null;
        example = "framework/desktop/amd-ai-max-300-series";
        description = "Profile of the host in nixos-hardware.";
      };
      backlight = mkOption {
        type = nullOr str;
        default = null;
        example = "intel_backlight";
        description = "Device of the built-in display in /sys/class/backlight.";
      };
      fingerprint_reader = mkOption {
        type = bool;
        default = false;
      };
      tablet_mode = mkOption {
        type = bool;
        default = false;
        description = "The device folds into a tablet: it has an orientation sensor and needs an on-screen keyboard.";
      };
      fpgas = mkOption {
        type = listOf anything;
        default = [ ];
      };
    };
  };

  diskEncryption = submodule {
    options.unlock = mkOption {
      type = enum [
        "passphrase"
        "tpm2-pin"
      ];
      description = ''
        How stage 1 unlocks the LUKS2 root volume. The installer always
        formats the volume with a passphrase, which stays as the recovery
        key.

        "passphrase"
            Stage 1 asks for that passphrase.

        "tpm2-pin"
            Stage 1 asks for a short PIN. The TPM releases the volume key
            only for the correct PIN and limits wrong guesses with its
            dictionary-attack lockout. Enroll it once after the first boot
            with `disk-encryption-enroll`. Until then stage 1 asks for the
            passphrase.
      '';
    };
  };

  disko = submodule {
    options = {
      root_disk = mkOption { type = str; };
      layout = mkOption {
        type = enum [
          "btrfs-lvm"
          "btrfs-single"
          "ext4-single"
          "zfs-single"
        ];
        default = "btrfs-lvm";
      };
      swap_size = mkOption {
        type = str;
        default = "8G";
      };
      managed = mkOption {
        type = bool;
        default = false;
      };
      encryption = mkOption {
        type = nullOr diskEncryption;
        default = null;
        description = "Encrypt the root disk with LUKS2. Null keeps it unencrypted.";
      };
      installer.enable = mkOption {
        type = bool;
        default = false;
        description = "Generate an explicitly invoked destructive installer for this host.";
      };
      image = mkOption {
        type = bool;
        default = false;
        description = "Generate a raw image of the disk, which another computer writes to it.";
      };
    };
  };

  bgp = submodule {
    options = {
      asn = mkOption { type = ints.positive; };
      loopback_v4 = mkOption {
        type = nullOr ip4;
        default = null;
      };
      loopback_v6 = mkOption {
        type = nullOr ip6;
        default = null;
      };
    };
  };

  cephOsdDisk = submodule {
    options = {
      name = mkOption {
        type = str;
        description = "Stable OSD identifier used as the disko key (disk.<name> or lvs.<name>).";
      };
      path = mkOption {
        type = str;
        description = ''
          /dev/disk/by-id/... path to the underlying device. For
          block.db / block.wal roles this is the shared NVMe; many
          entries can share one path.
        '';
      };
      role = mkOption {
        type = enum [
          "data"
          "block.db"
          "block.wal"
        ];
        default = "data";
      };
      class = mkOption {
        type = enum [
          "hdd"
          "ssd"
          "nvme"
        ];
        default = "ssd";
      };
      size_gib = mkOption {
        type = nullOr ints.positive;
        default = null;
      };
      vg_name = mkOption {
        type = str;
        default = "";
      };
    };
  };

  hostCeph = submodule {
    options = {
      osd_disks = mkOption {
        type = listOf cephOsdDisk;
        default = [ ];
      };
    };
  };

  localStorageRole = submodule {
    options = {
      disk = mkOption {
        type = nullOr diskById;
        default = null;
        description = "Disk for this role. The host boots without the disk.";
      };
      extra_disks = mkOption {
        type = listOf diskById;
        default = [ ];
        description = ''
          More disks for this role. They join the filesystem of `disk`
          as one volume without redundancy, so the role needs every
          disk. The host boots without any of them.
        '';
      };
    };
  };

  hostLocalStorage = submodule {
    options = {
      scratch = mkOption {
        type = localStorageRole;
        default = { };
        description = "Disk for /scratch: rebuildable data that survives reboots and has no backup.";
      };
      persistent_tmp = mkOption {
        type = listOf slug;
        default = [ ];
        description = ''
          Names under /tmp that survive reboots and the /tmp age
          cleaner. Each /tmp/<name> is a bind mount of
          /scratch/tmp/<name>. For tools that hardcode a /tmp path.
        '';
      };
    };
  };

  hostSystemReserved = submodule {
    options = {
      memory_mib = mkOption {
        type = ints.positive;
        description = ''
          Memory that Slurm does not give to jobs. It covers the part of
          hardware.ram_mib that the firmware and the kernel keep, and the
          memory of everything that runs outside Slurm, except the Nix
          daemon of the host, which nix_builds.memory_mib covers.
        '';
      };
    };
  };

  hostNixBuilds = submodule {
    options = {
      jobs = mkOption {
        type = ints.positive;
        description = ''
          Nix builds that one client of the Nix daemon of this host runs
          at the same time. The builds share the logical CPUs.
        '';
      };
      memory_mib = mkOption {
        type = ints.positive;
        description = ''
          Memory that the Nix daemon of this host and its builds cannot
          exceed together. Slurm does not give this memory to jobs. A build
          of the Nix farm is not in this limit: on a Slurm node it runs in
          a room, a job with the memory that the build needs.
        '';
      };
      evaluation_memory_mib = mkOption {
        type = nullOr ints.positive;
        default = null;
        description = ''
          Memory that the CI agent on this host cannot exceed when it
          evaluates. Slurm does not give this memory to jobs. Null: the
          host runs no agent.
        '';
      };
    };
  };

  hostRemoteExecutionWorker = submodule {
    options = {
      slots = mkOption {
        type = nullOr ints.positive;
        default = null;
        description = "Actions that run at the same time on this worker. Null uses the logical CPU count.";
      };
      cache_gib = mkOption {
        type = ints.positive;
        default = 8;
        description = "Size of the local cache of action input files.";
      };
      affinity = mkOption {
        type = bool;
        default = true;
        description = ''
          Whether the host takes affinity actions, which keep state on the
          host between runs, such as rustc incremental directories.
        '';
      };
    };
  };

  hostTailnetPeerRelay = submodule {
    options = {
      port = mkOption {
        type = port;
        description = "UDP port of the relay. The host opens it outside the tailnet, because peers reach the relay over the underlay.";
      };
      public_ipv4 = mkOption {
        type = nullOr ip4Address;
        default = null;
        description = ''
          Public IPv4 address that a 1:1 NAT maps to the host. The relay
          advertises it with the port. Set it when the relay cannot discover
          the address itself: Tailscale reads only the AWS metadata service
          and STUN replies from the DERP regions.
        '';
      };
    };
  };

  hostOci = submodule {
    options = {
      region = mkOption {
        type = strMatching "^[a-z]+(-[a-z]+)+-[0-9]+$";
        description = "OCI region of the host, such as `eu-zurich-1`.";
      };
      security_list = mkOption {
        type = strMatching "^ocid1\\.securitylist\\.[a-z0-9]+\\.[a-z0-9-]*(\\.[a-z0-9-]+)?\\.[a-z0-9]+$";
        description = "OCID of the security list of the host's subnet. Its ingress rules follow the NixOS firewall of the host.";
      };
      vcn_cidr = mkOption {
        type = ip4Prefix;
        description = "IPv4 prefix of the VCN. The security list accepts ICMP destination unreachable messages from it.";
      };
    };
  };

  location = submodule {
    options = {
      kind = mkOption {
        type = enum [
          "rack"
          "laptop"
          "cloud-vm"
          "kvm-guest"
          "workstation"
          "switch-rack"
          "network-equipment"
        ];
      };
      rack = mkOption {
        type = nullOr slug;
        default = null;
      };
      slot = mkOption {
        type = nullOr ints.unsigned;
        default = null;
      };
      provider = mkOption {
        type = nullOr str;
        default = null;
      };
      host = mkOption {
        type = nullOr hostId;
        default = null;
      };
      site = mkOption {
        type = nullOr slug;
        default = null;
      };
    };
  };

  ownership = submodule {
    options = {
      class = mkOption {
        type = enum [
          "personal"
          "company"
          "leased"
          "borrowed"
        ];
      };
      owner = mkOption {
        type = nullOr slug;
        default = null;
      };
      team = mkOption {
        type = nullOr slug;
        default = null;
      };
      operator = mkOption {
        type = nullOr slug;
        default = null;
      };
      custodian = mkOption {
        type = nullOr slug;
        default = null;
      };
      budget_line = mkOption {
        type = nullOr str;
        default = null;
      };
    };
  };

  lifecycle = submodule {
    options = {
      created_at = mkOption {
        type = nullOr date;
        default = null;
      };
      purchased_at = mkOption {
        type = nullOr date;
        default = null;
      };
      provisioned_at = mkOption {
        type = nullOr date;
        default = null;
      };
      last_audited_at = mkOption {
        type = nullOr date;
        default = null;
      };
      warranty_expires = mkOption {
        type = nullOr date;
        default = null;
      };
      expires_at = mkOption {
        type = nullOr date;
        default = null;
      };
      decommissioned_at = mkOption {
        type = nullOr date;
        default = null;
      };
      cost_usd = mkOption {
        type = nullOr ints.unsigned;
        default = null;
      };
      sponsor = mkOption {
        type = nullOr slug;
        default = null;
      };
    };
  };

  asset = submodule {
    options = {
      serial = mkOption {
        type = nullOr str;
        default = null;
      };
      asset_tag = mkOption {
        type = nullOr str;
        default = null;
      };
      instance_id = mkOption {
        type = nullOr str;
        default = null;
      };
      power_w_typical = mkOption {
        type = nullOr ints.positive;
        default = null;
      };
      power_w_max = mkOption {
        type = nullOr ints.positive;
        default = null;
      };
    };
  };

  hostBoot = submodule {
    options = {
      efi_registration = mkOption {
        type = enum [
          "nvram"
          "fallback"
        ];
        default = "nvram";
      };
      kernel_package = mkOption {
        type = nullOr str;
        default = null;
        example = "linuxPackages_6_1";
      };
    };
  };

  hostImpermanence = submodule {
    options = {
      enable = mkOption {
        type = bool;
        default = false;
      };
      persisted_paths = mkOption {
        type = listOf str;
        default = [ ];
        description = ''
          Extra SYSTEM-side directories to bind-mount from
          /persist/system/<X> over /<X>. Appended to the fleet
          defaults declared by `system.impermanence.persistentDirs`
          in modules/system/impermanence.nix.

          This is for things like /var/lib/libvirt, /var/log,
          /var/lib/bluetooth -- daemon state that lives outside the
          user's $HOME.
        '';
      };
      persisted_files = mkOption {
        type = listOf str;
        default = [ ];
      };
      rollback_backend = mkOption {
        type = enum [ "btrfs" ];
        default = "btrfs";
      };
      home_mode = mkOption {
        type = enum [
          "persist-all"
          "selective"
          "ephemeral"
          "user-managed"
        ];
        default = "persist-all";
        description = ''
          How user $HOME survives the boot-time root wipe. Enabled
          impermanence requires the btrfs-lvm or btrfs-single layout.

          "persist-all" (DEFAULT)
              /home is its own btrfs subvolume, untouched by rollback-root.
              ALL user state (browser cookies, bash history, project
              repos, ssh keys, undeclared dotfiles) survives boots.
              Matches normal Linux home semantics.

          "selective"
              /home lives inside the /root subvolume and is WIPED on boot.
              Only the directories named by
                system.impermanence.{persistentUserDirs, extraPersistentUserDirs}
              survive, via bind-mounts from /persist/home/<u>/. The
              dotfiles-era model. Footgun: every new HM service that
              writes user state needs a matching extra entry.

          "ephemeral"
              /home wiped + nothing persisted across boots. Kiosk /
              demo / CI-test-bed mode. The user has nothing across
              reboots except what system.impermanence persists via
              persistentDirs (system side, not user side).

           "user-managed"
              /home is wiped, while the system provisions fixed persistent
              and temporary storage buckets for each user. An immutable
              user-published marker selects the next boot's root and a
              user-owned tmpfiles policy selects per-path exceptions. Missing
              policy defaults to a conventional fully persistent home.
        '';
      };
    };
  };

  hostLabelFacts =
    { config, ... }:
    {
      config = {
        hibernation = mkDefault ((config.labels.hibernation or null) == "true");
        remote_desktop = mkDefault (
          {
            "true" = "desktop";
            headless = "headless";
          }
          .${config.labels.sunshine or ""} or null
        );
        tailnet_auth_key = mkDefault ((config.labels.tailscale_auth_key or "true") == "true");
        deploy.cache_public_key = mkDefault (config.labels.nix_cache_public_key or null);
        hardware = {
          fingerprint_reader = mkDefault ((config.labels.fingerprint or null) == "true");
          tablet_mode = mkDefault ((config.labels.tablet or null) == "true");
          nixos_hardware = mkDefault (config.labels.nixos_hardware or null);
          backlight = mkDefault (config.labels.backlight or null);
          gpu_bus_ids = {
            amd = mkDefault (config.labels.gpu_amd_bus_id or null);
            intel = mkDefault (config.labels.gpu_intel_bus_id or null);
            nvidia = mkDefault (config.labels.gpu_nvidia_bus_id or null);
          };
        };
      };
    };

  host = _: {
    imports = [ hostLabelFacts ];

    options = {
      id = mkOption { type = hostId; };
      hostname = mkOption {
        type = nullOr str;
        default = null;
      };
      deployment_roles = mkOption {
        type = listOf slug;
        default = [ ];
        description = "Deployment compositions that select modules and secret buckets.";
      };
      topology_roles = mkOption {
        type = listOf topologyRole;
        default = [ ];
        description = "Operational placement used by topology policy; it never selects modules or assigns Tailnet tags.";
      };
      state = mkOption {
        type = enum [
          "planned"
          "provisioning"
          "provisioned"
          "paused"
          "draining"
          "retired"
          "burn-in"
          "rma"
        ];
        default = "planned";
      };
      replaces = mkOption {
        type = nullOr hostId;
        default = null;
      };
      location = mkOption { type = location; };
      ownership = mkOption { type = ownership; };
      lifecycle = mkOption {
        type = lifecycle;
        default = { };
      };
      asset = mkOption {
        type = asset;
        default = { };
      };
      nics = mkOption {
        type = listOf nic;
        default = [ ];
      };
      bmc = mkOption {
        type = nullOr bmc;
        default = null;
      };
      hardware = mkOption {
        type = hw;
        default = { };
      };
      disko = mkOption {
        type = nullOr disko;
        default = null;
      };
      ceph = mkOption {
        type = hostCeph;
        default = { };
      };
      local_storage = mkOption {
        type = hostLocalStorage;
        default = { };
      };
      boot = mkOption {
        type = hostBoot;
        default = { };
      };
      impermanence = mkOption {
        type = hostImpermanence;
        default = { };
      };
      labels = mkOption {
        type = attrsOf str;
        default = { };
      };
      hibernation = mkOption {
        type = bool;
        default = false;
        description = "Whether the host hibernates after a time in suspend.";
      };
      remote_desktop = mkOption {
        type = nullOr (enum [
          "desktop"
          "headless"
        ]);
        default = null;
        description = "How the host streams with Sunshine: the session of its desktop, or a headless session that starts on demand. Null: the host does not stream.";
      };
      bgp = mkOption {
        type = nullOr bgp;
        default = null;
      };
      cluster = mkOption {
        type = nullOr slug;
        default = null;
      };
      slurm_features = mkOption {
        type = listOf str;
        default = [ ];
      };
      slurm_gres = mkOption {
        type = listOf str;
        default = [ ];
      };
      slurm_weight = mkOption {
        type = ints.positive;
        default = 100;
      };
      system_reserved = mkOption {
        type = nullOr hostSystemReserved;
        default = null;
        description = "Resources of a Slurm node that Slurm does not give to jobs.";
      };
      nix_builds = mkOption {
        type = nullOr hostNixBuilds;
        default = null;
        description = "Limits of the Nix builds on the host. Null leaves the Nix daemon without limits.";
      };
      remote_execution_worker = mkOption {
        type = nullOr hostRemoteExecutionWorker;
        default = null;
        description = "Runs a worker of the remote execution service of the host's cluster.";
      };
      tailnet_auth_key = mkOption {
        type = bool;
        default = true;
        description = "Whether the host registers on the tailnet with the sops-managed auth key.";
      };
      tailnet_member = mkOption {
        type = bool;
        default = true;
        description = "Whether the host joins the tailnet; non-members get no cluster and no policy tag.";
      };
      tailnet_exit_node = mkOption {
        type = bool;
        default = false;
        description = "Whether the host offers its internet uplink to admin clients of the tailnet.";
      };
      tailnet_peer_relay = mkOption {
        type = nullOr hostTailnetPeerRelay;
        default = null;
        description = ''
          Relays tailnet traffic over UDP for peers that cannot connect
          directly. Peers try the relay before DERP when they connect to a
          host of the relay's cluster.
        '';
      };
      oci = mkOption {
        type = nullOr hostOci;
        default = null;
        description = "Oracle Cloud network resources of the host, when location.provider is `oracle`.";
      };
      deploy = mkOption {
        type = submodule {
          options = {
            wave = mkOption {
              type = ints.unsigned;
              default = 0;
              description = ''
                Rollout wave. The lowest wave takes every deploy revision first;
                a later wave takes the newest revision that the trusted hosts of
                the previous wave ran without failures for the controller's soak
                time. All members of a Slurm cluster share one wave.
              '';
            };
            hold = mkOption {
              type = nullOr (submodule {
                options = {
                  reason = mkOption { type = strMatching ".*[^[:space:]].*"; };
                  until = mkOption {
                    type = nullOr date;
                    default = null;
                    description = "Last UTC day of the hold. Null holds until the entry is removed.";
                  };
                };
              });
              default = null;
              description = "Keeps the host on its current configuration.";
            };
            controller = mkOption {
              type = bool;
              default = false;
              description = "Builds, gates and serves the deployments of the whole fleet.";
            };
            cache_public_key = mkOption {
              type = nullOr nixCachePublicKey;
              default = null;
              description = "Public key of the binary cache of the deploy controller.";
            };
            delivery = mkOption {
              type = enum [
                "pull"
                "push"
              ];
              default = "pull";
              description = ''
                How the host receives its generation. A pull host builds the
                planned revision from the fleet flake. A push host reaches no
                private service: the deploy controller builds its generation and
                copies only that closure into its store over SSH.
              '';
            };
          };
        };
        default = { };
      };
      monitoring = mkOption {
        type = submodule {
          options = {
            enabled = mkOption {
              type = bool;
              default = true;
            };
            always_on = mkOption {
              type = bool;
              default = true;
              description = ''
                Whether this host is expected to be continuously reachable
                by the scraper. Servers/VPSes: true. Laptops that sleep,
                close lids, or roam off-tailnet: false.

                When false, host-down / heartbeat alerts skip this host
                (scrapes still happen when the host is up; only the
                unreachability alarms are suppressed).
              '';
            };
            exporters = mkOption {
              type = listOf (enum [
                "node"
                "smartctl"
                "ipmi"
                "lm-sensors"
                "ceph"
                "slurm"
                "zfs"
              ]);
              default = [ "node" ];
            };
            scrape_targets = mkOption {
              type = listOf str;
              default = [ ];
              example = [ "127.0.0.1:8080" ];
            };
          };
        };
        default = { };
      };
      keys = mkOption {
        type = submodule {
          options = {
            ssh = mkOption {
              type = listOf str;
              default = [ ];
            };
            age = mkOption {
              type = listOf str;
              default = [ ];
            };
          };
        };
        default = { };
      };
      ssh_trust = mkOption {
        type = attrsOf (listOf slug);
        default = { };
      };
      ssh_trust_intent = mkOption {
        type = attrsOf (submodule {
          options = {
            allow_paths = mkOption {
              type = listOf (enum [
                "tailnet"
                "lan"
                "jumpbox"
                "external"
              ]);
              default = [ "tailnet" ];
              description = ''
                Paths intent-check accepts when verifying that the
                ssh_trust grant on this target account is actually
                reachable. Default `["tailnet"]` requires that any
                trusted user's headscale-eligible devices have an ACL
                rule reaching this host on port 22. Add `"lan"` /
                `"jumpbox"` / `"external"` to opt out of that check
                for explicitly-acknowledged out-of-band paths.
              '';
            };
          };
        });
        default = { };
        description = ''
          Per-target ssh_trust intent annotations. Keys mirror keys
          of `ssh_trust`. Targets without an entry default to
          `allow_paths = ["tailnet"]`, i.e. intent-check requires a
          headscale ACL match. Hosts with the `admin-client` topology
          role are exempt from that default because they do not accept
          inbound Tailnet SSH.
        '';
      };
      virt = mkOption {
        type = submodule {
          options = {
            role = mkOption {
              type = enum [
                "host"
                "guest"
              ];
              default = "host";
            };
            enable = mkOption {
              type = bool;
              default = false;
            };
            pool_path = mkOption {
              type = nullOr str;
              default = null;
              description = "Path to libvirt storage pool for guest disks.";
            };
            bridge = mkOption {
              type = nullOr str;
              default = null;
              description = "Bridge interface guests attach to.";
            };
            images = mkOption {
              type = attrsOf (submodule {
                options = {
                  url = mkOption { type = str; };
                  sha256 = mkOption { type = str; };
                  format = mkOption {
                    type = enum [
                      "qcow2"
                      "raw"
                    ];
                    default = "qcow2";
                  };
                };
              });
              default = { };
              example = lib.literalExpression ''
                {
                  ubuntu-24-04 = {
                    url = "https://cloud-images.ubuntu.com/.../disk.img";
                    sha256 = "...";
                  };
                }
              '';
            };
            image = mkOption {
              type = nullOr str;
              default = null;
            };
            cpus = mkOption {
              type = nullOr ints.positive;
              default = null;
            };
            ram_gb = mkOption {
              type = nullOr ints.positive;
              default = null;
            };
            disk_gb = mkOption {
              type = nullOr ints.positive;
              default = null;
            };
          };
        };
        default = { };
      };
    };
  };

  clusterNetwork = submodule {
    options = {
      intra_cluster = mkOption {
        type = enum [
          "mesh"
          "none"
          "spine-leaf"
          "fat-tree"
          "hub-spoke"
          "flat-l2"
        ];
        default = "mesh";
      };
      topology = mkOption {
        type = nullOr slug;
        default = null;
      };
      egress = mkOption {
        type = submodule {
          options = {
            clusters = mkOption {
              type = listOf slug;
              default = [ ];
            };
            internet = mkOption {
              type = bool;
              default = true;
            };
          };
        };
        default = { };
      };
      ingress = mkOption {
        type = submodule {
          options = {
            clusters = mkOption {
              type = listOf slug;
              default = [ ];
            };
            public = mkOption {
              type = listOf str;
              default = [ ];
            };
          };
        };
        default = { };
      };
      storage = mkOption {
        type = submodule {
          options = {
            kind = mkOption {
              type = enum [
                "none"
                "beegfs"
                "nfs"
                "lustre"
                "gpfs"
                "ceph"
                "smb"
              ];
              default = "none";
            };
            ports_tcp = mkOption {
              type = listOf ints.positive;
              default = [ ];
            };
          };
        };
        default = { };
      };
      tailscale_tag = mkOption {
        type = nullOr tailnetTag;
        default = null;
        description = "Tailnet policy namespace for the cluster. This declares ACL names only and never assigns tags to nodes.";
      };
      services = mkOption {
        type = attrsOf clusterService;
        default = { };
        description = "TCP services that the cluster serves on the tailnet. Each entry generates the ACL rule, the intent model entry and the tailnet-only firewall port of the serving nodes.";
      };
    };
  };

  clusterService = submodule {
    options = {
      port = mkOption {
        type = port;
      };
      role = mkOption {
        type = enum [
          "controller"
          "login"
          "compute"
          "storage"
        ];
        description = "Topology role of the cluster nodes that serve the service.";
      };
      clients = mkOption {
        type = listOf slug;
        default = [ ];
        description = "Other clusters whose nodes may connect. Nodes of the declaring cluster can always connect.";
      };
      firewall = mkOption {
        type = enum [
          "tailnet-only"
          "public"
        ];
        default = "tailnet-only";
        description = "Whether the serving nodes open the port on the tailnet only, or another module already opens it publicly and only the ACL rule is generated.";
      };
    };
  };

  remoteExecutionAffinity = submodule {
    options = {
      slots_per_worker = mkOption {
        type = ints.positive;
        default = 2;
        description = "Affinity actions that run at the same time on each worker host.";
      };
      move_above = mkOption {
        type = number;
        default = 1.5;
        description = "Load per thread above which an affinity key may move to another host.";
      };
      move_below = mkOption {
        type = number;
        default = 0.5;
        description = "Load per thread below which a host may take a moved affinity key.";
      };
      state_max_age_days = mkOption {
        type = ints.positive;
        default = 14;
        description = "Days after which a worker deletes affinity state that no action used.";
      };
    };
  };

  clusterRemoteExecution = submodule {
    options = {
      scheduler = mkOption {
        type = hostId;
        description = "Host that runs bb_scheduler and the affinity router.";
      };
      storage = mkOption {
        type = nonEmptyListOf hostId;
        description = "Hosts that keep the CAS and the action cache. With two hosts, each blob is on both.";
      };
      storage_size_gib = mkOption {
        type = ints.positive;
        default = 64;
        description = "Size of the CAS on each storage host.";
      };
      action_memory_gib = mkOption {
        type = ints.positive;
        description = ''
          Memory that one action cannot exceed, on every worker of the
          cluster. An action can also use this amount of swap.
        '';
      };
      affinity = mkOption {
        type = remoteExecutionAffinity;
        default = { };
      };
    };
  };

  clusterNixFarm = submodule {
    options = {
      scheduler = mkOption {
        type = hostId;
        description = "Host that keeps the build queue and the index of the cache. It runs no builds.";
      };
      builders = mkOption {
        type = nonEmptyListOf hostId;
        description = "Hosts that run the builds. A builder that is a Slurm node runs each build in a room that Slurm gives.";
      };
      storage = mkOption {
        type = nonEmptyListOf hostId;
        description = ''
          Hosts that keep the objects of the cache. Each object is on at
          most three of them. One host, or three and more: with two, the
          cache takes no object while one is down.
        '';
      };
      storage_size_gib = mkOption {
        type = ints.positive;
        default = 64;
        description = "Space for the objects of the cache on each storage host.";
      };
      systems = mkOption {
        type = nonEmptyListOf str;
        description = ''
          Systems that the farm builds for, natively or through emulation.
          Requests for another system go to the first one.
        '';
      };
      cache_public_key = mkOption {
        type = str;
        description = "Public half of the key that signs the cache.";
      };
      retention_days = mkOption {
        type = ints.positive;
        default = 30;
        description = "Days after which the cache drops a closure that nothing published again.";
      };
    };
  };

  slurmPartition = submodule {
    options = {
      nodes = mkOption {
        type = listOf str;
        default = [ ];
      };
      default = mkOption {
        type = bool;
        default = false;
      };
      max_time = mkOption {
        type = str;
        default = "INFINITE";
      };
      gres = mkOption {
        type = nullOr str;
        default = null;
      };
    };
  };

  clusterScheduler = submodule {
    options = {
      kind = mkOption {
        type = enum [
          "slurm"
          "none"
        ];
        default = "none";
      };
      controllers = mkOption {
        type = listOf hostId;
        default = [ ];
      };
      partitions = mkOption {
        type = attrsOf slurmPartition;
        default = { };
      };
    };
  };

  clusterMembers = submodule {
    options = {
      hosts = mkOption {
        type = listOf hostId;
        default = [ ];
      };
      deployment_roles = mkOption {
        type = listOf slug;
        default = [ ];
      };
    };
  };

  clusterOwnership = submodule {
    options = {
      class = mkOption {
        type = enum [
          "personal"
          "company"
          "leased"
          "borrowed"
        ];
        default = "company";
      };
      owner = mkOption {
        type = nullOr slug;
        default = null;
      };
      team = mkOption {
        type = nullOr slug;
        default = null;
      };
      budget_line = mkOption {
        type = nullOr str;
        default = null;
      };
    };
  };

  unixTierGrant = either str (attrsOf str);

  clusterTeamGrant = submodule {
    options = {
      team = mkOption { type = slug; };
      unix_tier = mkOption {
        type = unixTierGrant;
      };
      can_submit_to = mkOption {
        type = listOf slug;
        default = [ ];
      };
    };
  };

  clusterUserGrant = submodule {
    options = {
      user = mkOption { type = slug; };
      unix_tier = mkOption {
        type = slug;
      };
      can_submit_to = mkOption {
        type = listOf slug;
        default = [ ];
      };
    };
  };

  clusterAccess = submodule {
    options = {
      teams = mkOption {
        type = listOf clusterTeamGrant;
        default = [ ];
      };
      users = mkOption {
        type = listOf clusterUserGrant;
        default = [ ];
      };
    };
  };

  cluster = _: {
    options = {
      id = mkOption { type = slug; };
      description = mkOption {
        type = str;
        default = "";
      };
      kind = mkOption {
        type = enum [
          "shared"
          "single-user"
          "adhoc"
          "project"
          "temporary"
        ];
        default = "shared";
      };
      state = mkOption {
        type = enum [
          "planned"
          "active"
          "draining"
          "expiring"
          "retired"
        ];
        default = "active";
      };
      project = mkOption {
        type = nullOr slug;
        default = null;
      };
      parent_cluster = mkOption {
        type = nullOr slug;
        default = null;
      };
      ownership = mkOption {
        type = clusterOwnership;
        default = { };
      };
      lifecycle = mkOption {
        type = lifecycle;
        default = { };
      };
      scheduler = mkOption {
        type = clusterScheduler;
        default = { };
      };
      members = mkOption {
        type = clusterMembers;
        default = { };
      };
      access = mkOption {
        type = clusterAccess;
        default = { };
      };
      network = mkOption {
        type = clusterNetwork;
        default = { };
      };
      keys = mkOption {
        type = submodule {
          options = {
            ssh = mkOption {
              type = listOf str;
              default = [ ];
            };
            age = mkOption {
              type = listOf str;
              default = [ ];
            };
          };
        };
        default = { };
      };
      secret_paths = mkOption {
        type = attrsOf secretPath;
        default = { };
      };
      cluster_fs = mkOption {
        type = nullOr (submodule {
          options = {
            backend = mkOption {
              type = enum [
                "cephfs"
                "nfs"
              ];
            };
            mountpoint = mkOption {
              type = str;
              default = "/mnt/shared";
            };
            cephfs = mkOption {
              type = nullOr (submodule {
                options = {
                  fsid = mkOption { type = str; };
                  fs_name = mkOption {
                    type = str;
                    default = "cephfs";
                  };
                  monitors = mkOption {
                    type = listOf str;
                  };
                  client_name = mkOption {
                    type = str;
                    default = "client.admin";
                  };
                  mds_active = mkOption {
                    type = nullOr hostId;
                    default = null;
                  };
                  mds_standby = mkOption {
                    type = nullOr hostId;
                    default = null;
                  };
                };
              });
              default = null;
            };
            nfs = mkOption {
              type = nullOr (submodule {
                options = {
                  server = mkOption { type = str; };
                  export = mkOption { type = str; };
                };
              });
              default = null;
            };
          };
        });
        default = null;
      };
      remote_execution = mkOption {
        type = nullOr clusterRemoteExecution;
        default = null;
        description = "Buildbarn remote execution service of the cluster.";
      };
      nix_farm = mkOption {
        type = nullOr clusterNixFarm;
        default = null;
        description = "Nix build farm of the cluster.";
      };
      labels = mkOption {
        type = attrsOf str;
        default = { };
      };
      synthesised = mkOption {
        type = bool;
        default = false;
      };
    };
  };

  switchPort = submodule {
    options = {
      name = mkOption { type = str; };
      mac = mkOption {
        type = nullOr mac;
        default = null;
      };
      speed_gbps = mkOption {
        type = nullOr ints.positive;
        default = null;
      };
      role = mkOption {
        type = enum [
          "uplink"
          "downlink-host"
          "downlink-switch"
          "mlag-peer"
          "mgmt"
          "oob"
          "unused"
        ];
        default = "unused";
      };
      peer = mkOption {
        type = nullOr str;
        default = null;
      };
      peer_port = mkOption {
        type = nullOr str;
        default = null;
      };
      vlan = mkOption {
        type = nullOr (ints.between 0 4094);
        default = null;
      };
      vlans_tagged = mkOption {
        type = listOf (ints.between 0 4094);
        default = [ ];
      };
      ipv4 = mkOption {
        type = nullOr ip4;
        default = null;
      };
      ipv6 = mkOption {
        type = nullOr ip6;
        default = null;
      };
      bond = mkOption {
        type = nullOr slug;
        default = null;
      };
      description = mkOption {
        type = str;
        default = "";
      };
    };
  };

  switch = _: {
    options = {
      id = mkOption { type = hostId; };
      description = mkOption {
        type = str;
        default = "";
      };
      role = mkOption {
        type = enum [
          "spine"
          "leaf"
          "access"
          "tor"
          "oob"
          "mgmt"
          "core"
          "border"
        ];
        default = "leaf";
      };
      state = mkOption {
        type = enum [
          "planned"
          "provisioning"
          "provisioned"
          "draining"
          "retired"
        ];
        default = "planned";
      };
      location = mkOption { type = location; };
      ownership = mkOption { type = ownership; };
      lifecycle = mkOption {
        type = lifecycle;
        default = { };
      };
      asset = mkOption {
        type = asset;
        default = { };
      };
      hardware = mkOption {
        type = submodule {
          options = {
            vendor = mkOption {
              type = str;
              default = "";
            };
            model = mkOption {
              type = str;
              default = "";
            };
            os = mkOption {
              type = osFamily;
              default = "openwrt";
            };
            os_version = mkOption {
              type = str;
              default = "";
            };
            firmware_image = mkOption {
              type = nullOr str;
              default = null;
            };
          };
        };
        default = { };
      };
      mgmt_ipv4 = mkOption {
        type = nullOr ip4;
        default = null;
      };
      mgmt_ipv6 = mkOption {
        type = nullOr ip6;
        default = null;
      };
      mgmt_network = mkOption {
        type = nullOr slug;
        default = null;
      };
      bgp = mkOption {
        type = nullOr bgp;
        default = null;
      };
      ports = mkOption {
        type = attrsOf switchPort;
        default = { };
      };
      labels = mkOption {
        type = attrsOf str;
        default = { };
      };
    };
  };

  topology = _: {
    options = {
      id = mkOption { type = slug; };
      description = mkOption {
        type = str;
        default = "";
      };
      kind = mkOption {
        type = enum [
          "spine-leaf"
          "leaf-leaf-mesh"
          "hub-spoke"
          "fat-tree"
          "rail-optimized"
          "flat-l2"
          "ring"
          "star"
        ];
      };
      spines = mkOption {
        type = listOf hostId;
        default = [ ];
      };
      leaves = mkOption {
        type = listOf hostId;
        default = [ ];
      };
      edge = mkOption {
        type = listOf hostId;
        default = [ ];
      };
      spine_ports = mkOption {
        type = nullOr ints.positive;
        default = null;
      };
      leaf_uplinks = mkOption {
        type = nullOr ints.positive;
        default = null;
      };
      labels = mkOption {
        type = attrsOf str;
        default = { };
      };
    };
  };

  link = _: {
    options = {
      id = mkOption { type = slug; };
      a = mkOption {
        type = submodule {
          options = {
            node = mkOption { type = hostId; };
            port = mkOption { type = str; };
          };
        };
      };
      b = mkOption {
        type = submodule {
          options = {
            node = mkOption { type = hostId; };
            port = mkOption { type = str; };
          };
        };
      };
      speed_gbps = mkOption {
        type = nullOr ints.positive;
        default = null;
      };
      medium = mkOption {
        type = enum [
          "copper"
          "dac"
          "aoc"
          "fiber-mm"
          "fiber-sm"
          "wireless"
          "virtual"
        ];
        default = "copper";
      };
      bond = mkOption {
        type = nullOr slug;
        default = null;
      };
      labels = mkOption {
        type = attrsOf str;
        default = { };
      };
    };
  };

  project = _: {
    options = {
      id = mkOption { type = slug; };
      description = mkOption {
        type = str;
        default = "";
      };
      state = mkOption {
        type = enum [
          "planned"
          "active"
          "expiring"
          "retired"
        ];
        default = "active";
      };
      kind = mkOption {
        type = enum [
          "permanent"
          "temporary"
          "research"
          "infrastructure"
          "personal"
        ];
        default = "permanent";
      };
      lifecycle = mkOption {
        type = lifecycle;
        default = { };
      };
      sponsor = mkOption {
        type = nullOr slug;
        default = null;
      };
      teams = mkOption {
        type = listOf slug;
        default = [ ];
      };
      notify = mkOption {
        type = listOf slug;
        default = [ ];
      };
      labels = mkOption {
        type = attrsOf str;
        default = { };
      };
    };
  };

  routedHostTeamGrant = submodule {
    options = {
      team = mkOption { type = slug; };
      ports = mkOption {
        type = listOf port;
        description = "TCP ports that the team members may reach.";
      };
    };
  };

  routedHostUserGrant = submodule {
    options = {
      user = mkOption { type = slug; };
      ports = mkOption {
        type = listOf port;
        description = "TCP ports that the user may reach.";
      };
    };
  };

  routedHostAccess = submodule {
    options = {
      teams = mkOption {
        type = listOf routedHostTeamGrant;
        default = [ ];
      };
      users = mkOption {
        type = listOf routedHostUserGrant;
        default = [ ];
      };
    };
  };

  routedHost = _: {
    options = {
      id = mkOption { type = hostId; };
      description = mkOption {
        type = str;
        default = "";
      };
      network = mkOption {
        type = slug;
        description = "Network whose tailnet router routes the address into the tailnet.";
      };
      ipv4 = mkOption { type = ip4Address; };
      access = mkOption {
        type = routedHostAccess;
        default = { };
        description = "Personal tailnet devices of the granted users and team members may reach the granted TCP ports.";
      };
    };
  };

in
{
  siteModule = site;
  rackModule = rack;
  networkModule = network;
  deploymentRoleModule = deploymentRole;
  userModule = user;
  teamModule = team;
  unixAccessTierModule = unixAccessTier;
  hostModule = host;
  clusterModule = cluster;
  switchModule = switch;
  topologyModule = topology;
  linkModule = link;
  projectModule = project;
  routedHostModule = routedHost;

  hostType = submodule host;
}
