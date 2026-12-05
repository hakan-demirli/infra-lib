{
  config,
  lib,
  pkgs,
  ...
}:
let
  cfg = config.system.originLoader;
  handler = pkgs.callPackage ./handler.nix { inherit (config.boot.kernelPackages) kernel; };
  name = "origin-loader";
  links = "/sys/fs/bpf/${name}";
in
{
  options.system.originLoader.enable = lib.mkEnableOption ''
    the binfmt_misc handler that runs ELF binaries whose PT_INTERP starts with
    "$ORIGIN/" natively, with that loader resolved against the directory of
    the binary
  '';

  config = lib.mkIf cfg.enable {
    assertions = [
      {
        assertion = lib.versionAtLeast config.boot.kernelPackages.kernel.version "7.3";
        message = "system.originLoader needs the BPF binfmt_misc handlers of Linux 7.3; this host boots ${config.boot.kernelPackages.kernel.version}.";
      }
    ];

    environment.etc."binfmt.d/${name}.conf".text = ''
      :${name}:B::::origin_loader:
    '';

    systemd.additionalUpstreamSystemUnits = lib.mkIf (config.boot.binfmt.registrations == { }) [
      "proc-sys-fs-binfmt_misc.automount"
      "proc-sys-fs-binfmt_misc.mount"
      "systemd-binfmt.service"
    ];

    systemd.services = {
      ${name} = {
        description = "Load the binfmt_misc handler that resolves $ORIGIN in the ELF interpreter";
        wantedBy = [ "systemd-binfmt.service" ];
        before = [
          "systemd-binfmt.service"
          "shutdown.target"
        ];
        conflicts = [ "shutdown.target" ];
        unitConfig.DefaultDependencies = false;
        path = [ pkgs.bpftools ];
        serviceConfig = {
          Type = "oneshot";
          RemainAfterExit = true;
        };
        script = ''
          rm -rf ${links}
          mkdir ${links}
          bpftool struct_ops register ${handler}/lib/bpf/origin-loader.bpf.o ${links}
        '';
        preStop = ''
          rm -rf ${links}
        '';
      };

      systemd-binfmt.restartTriggers = [ handler ];
    };
  };
}
