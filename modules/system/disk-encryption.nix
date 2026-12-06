{
  config,
  lib,
  pkgs,
  host ? null,
  ...
}:
let
  d = if host == null then null else (host.disko or null);
  encryption = if d == null || !d.managed then null else (d.encryption or null);
  tpm2Pin = encryption != null && encryption.unlock == "tpm2-pin";
  luks = import ./disko/_luks.nix;

  emptyPcr15 = "15:sha256=${lib.strings.replicate 64 "0"}";

  enroll = pkgs.writeShellApplication {
    name = "disk-encryption-enroll";
    runtimeInputs = [
      config.systemd.package
      pkgs.coreutils
      pkgs.gawk
      pkgs.tpm2-tools
    ];
    text = ''
      device=${lib.escapeShellArg config.boot.initrd.luks.devices.${luks.name}.device}
      export TPM2TOOLS_TCTI=device:/dev/tpmrm0

      if (( EUID != 0 )); then
        echo "disk-encryption-enroll must run as root" >&2
        exit 1
      fi

      lockout_auth_set="$(tpm2_getcap properties-variable | awk '$1 == "lockoutAuthSet:" { print $2 }')"
      case "$lockout_auth_set" in
        1) ;;
        0)
          echo "The TPM lockout authorization is empty, so anyone can reset the PIN retry counter."
          echo "Setting a random lockout authorization that nobody keeps."
          tpm2_changeauth --object-context=lockout "hex:$(od -An -tx1 -N32 /dev/urandom | tr -d ' \n')"
          ;;
        *)
          echo "cannot read lockoutAuthSet from the TPM" >&2
          exit 1
          ;;
      esac

      tpm2_getcap properties-variable \
        | awk '$1 ~ /^TPM2_PT_(MAX_AUTH_FAIL|LOCKOUT_INTERVAL|LOCKOUT_RECOVERY):$/'

      systemd-cryptenroll "$device" \
        --wipe-slot=tpm2 \
        --tpm2-device=auto \
        --tpm2-with-pin=yes \
        --tpm2-argon2id-memory=1G \
        --tpm2-pcrs=${emptyPcr15}
    '';
  };
in
{
  config = lib.mkIf (encryption != null) (
    lib.mkMerge [
      {
        fileSystems."/".options = [ "x-systemd.device-timeout=infinity" ];
      }
      (lib.mkIf tpm2Pin {
        assertions = [
          {
            assertion = config.boot.initrd.systemd.tpm2.enable;
            message = "disko.encryption.unlock = \"tpm2-pin\" needs boot.initrd.systemd.tpm2.enable.";
          }
        ];

        boot.kernelParams = [ "systemd.tpm2_measured_os=1" ];

        boot.initrd.luks.devices.${luks.name}.crypttabExtraOpts = [
          "tpm2-device=auto"
          "tpm2-measure-pcr=yes"
        ];

        environment.systemPackages = [ enroll ];
      })
    ]
  );
}
