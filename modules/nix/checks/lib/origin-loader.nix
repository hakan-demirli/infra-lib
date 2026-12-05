{ pkgs, ... }:
let
  loader = baseNameOf pkgs.stdenv.cc.bintools.dynamicLinker;

  probeSource = pkgs.writeText "probe.c" ''
    #include <stdio.h>
    #include <string.h>
    #include <unistd.h>

    int main(void)
    {
      char exe[4096];
      char line[8192];
      ssize_t length = readlink("/proc/self/exe", exe, sizeof(exe) - 1);
      if (length < 0)
        return 1;
      exe[length] = '\0';
      printf("exe %s\n", exe);

      FILE *maps = fopen("/proc/self/maps", "r");
      if (!maps)
        return 1;
      while (fgets(line, sizeof(line), maps)) {
        char *path = strchr(line, '/');
        if (path)
          printf("mapped %s", path);
      }
      return 0;
    }
  '';

  closure =
    pkgs.runCommandCC "origin-loader-probe"
      {
        nativeBuildInputs = [ pkgs.patchelf ];
      }
      ''
        mkdir -p $out/bin $out/lib
        $CC -O2 ${probeSource} -o $out/bin/probe
        cp ${pkgs.stdenv.cc.bintools.dynamicLinker} ${pkgs.stdenv.cc.libc}/lib/libc.so.6 $out/lib/
        patchelf \
          --set-interpreter '$ORIGIN/../lib/${loader}' \
          --set-rpath '$ORIGIN/../lib' \
          $out/bin/probe
      '';
in
pkgs.testers.runNixOSTest {
  name = "origin-loader";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ ../../../system/origin-loader ];
      boot.kernelPackages = pkgs.linuxPackages_latest;
      system.originLoader.enable = true;
      boot.binfmt.registrations.flush-witness = {
        recognitionType = "extension";
        magicOrExtension = "flushwitness";
        interpreter = "${pkgs.coreutils}/bin/true";
      };
    };

  testScript = ''
    machine.wait_for_unit("origin-loader.service")
    for root in ("/opt/first", "/srv/second", "/opt/setuid", "/opt/setgid"):
        machine.succeed(f"mkdir -p $(dirname {root}) && cp -r ${closure} {root}")
    machine.succeed("chmod u+s /opt/setuid/bin/probe && chmod g+s /opt/setgid/bin/probe")

    def probe(command):
        lines = machine.succeed(command).splitlines()
        return lines[0].removeprefix("exe "), {line.removeprefix("mapped ") for line in lines[1:]}

    def assert_runs_from(root, command):
        exe, mapped = probe(command)
        assert exe == f"{root}/bin/probe", exe
        assert f"{root}/lib/${loader}" in mapped, mapped
        assert f"{root}/lib/libc.so.6" in mapped, mapped
        assert all(path.startswith(f"{root}/") for path in mapped), mapped

    with subtest("a relocated binary runs natively with the loader and libraries of its own closure"):
        for root in ("/opt/first", "/srv/second"):
            assert_runs_from(root, f"{root}/bin/probe")

    with subtest("a symlink resolves against the binary it points to"):
        machine.succeed("ln -s /opt/first/bin/probe /run/probe")
        assert_runs_from("/opt/first", "/run/probe")

    with subtest("without the handler the binary does not start"):
        machine.succeed("echo 0 > /proc/sys/fs/binfmt_misc/origin-loader")
        machine.fail("/opt/first/bin/probe")
        machine.succeed("echo 1 > /proc/sys/fs/binfmt_misc/origin-loader")
        assert_runs_from("/opt/first", "/opt/first/bin/probe")

    with subtest("setuid and setgid binaries are refused"):
        machine.fail("/opt/setuid/bin/probe")
        machine.fail("/opt/setgid/bin/probe")

    with subtest("systemd-binfmt registers the entry again in the run that flushes it"):
        machine.succeed("test -e /proc/sys/fs/binfmt_misc/flush-witness")
        machine.succeed("systemctl restart systemd-binfmt")
        machine.succeed("test -e /proc/sys/fs/binfmt_misc/flush-witness")
        machine.succeed("test -e /proc/sys/fs/binfmt_misc/origin-loader")
        assert_runs_from("/srv/second", "/srv/second/bin/probe")

    with subtest("a new handler takes over the entry when both units restart"):
        machine.succeed("systemctl restart origin-loader.service systemd-binfmt.service")
        machine.succeed("grep -qx 'bpf origin_loader' /proc/sys/fs/binfmt_misc/origin-loader")
        assert_runs_from("/opt/first", "/opt/first/bin/probe")
  '';
}
