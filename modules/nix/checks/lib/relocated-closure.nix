{ pkgs, ... }:
let
  rustc = pkgs.pkgsStatic.buildPackages.rustc.unwrapped;
  lld = pkgs.llvmPackages.lld;
  twins = pkgs.runCommand "twins" { } ''
    mkdir -p $out/bin $out/libexec/nested/deeper $out/share
    cp ${pkgs.hello}/bin/hello $out/bin/hello
    ln $out/bin/hello $out/libexec/nested/deeper/hello
    touch $out/share/empty
  '';
  toolchain = import ../../../lib/relocated-closure {
    inherit pkgs;
    name = "rust-musl";
    roots = [
      rustc
      lld
      twins
    ];
  };
  root = "/opt/toolchain";
  sysroot = "${root}/${toolchain.locate rustc}";
  relocatedRustc = "${sysroot}/bin/rustc";
  relocatedLld = "${root}/${toolchain.locate lld}/bin/ld.lld";
  hello = pkgs.writeText "hello.rs" ''
    fn main() {
        println!("relocated");
    }
  '';
in
pkgs.testers.runNixOSTest {
  name = "relocated-closure";

  nodes.machine =
    { pkgs, ... }:
    {
      imports = [ ../../../system/origin-loader ];
      boot.kernelPackages = pkgs.linuxPackages_latest;
      system.originLoader.enable = true;
      environment.systemPackages = [ pkgs.bubblewrap ];
      virtualisation.memorySize = 2048;
    };

  testScript = ''
    machine.wait_for_unit("origin-loader.service")
    machine.succeed("mkdir -p ${root} /tmp/work && cp ${hello} /tmp/work/hello.rs")
    sealed = "bwrap --ro-bind / / --ro-bind ${toolchain} ${root} --tmpfs /nix/store --dev /dev --proc /proc --bind /tmp /tmp --chdir /tmp/work"

    with subtest("the store is hidden in the sealed view"):
        machine.fail(f"{sealed} ${pkgs.coreutils}/bin/true")

    with subtest("hard-linked copies of one binary at different depths load their own closure"):
        for binary in ("bin/hello", "libexec/nested/deeper/hello"):
            output = machine.succeed(f"{sealed} ${root}/${toolchain.locate twins}/{binary}")
            assert output.strip() == "Hello, world!", output

    with subtest("rustc derives its default sysroot from the relocated tree"):
        default_sysroot = machine.succeed(f"{sealed} ${relocatedRustc} --print sysroot").strip()
        assert default_sysroot.startswith("${root}/nix/store/"), default_sysroot

    with subtest("rustc links a static musl binary with lld and its self-contained objects"):
        machine.succeed(
            f"{sealed} ${relocatedRustc} --sysroot ${sysroot} --edition 2021 --target x86_64-unknown-linux-musl"
            " -C target-feature=+crt-static -C linker=${relocatedLld} -C linker-flavor=ld.lld"
            " -C link-self-contained=yes hello.rs -o hello"
        )
        assert machine.succeed(f"{sealed} ./hello").strip() == "relocated"
  '';
}
