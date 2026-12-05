{
  lib,
  stdenvNoCC,
  llvmPackages,
  bpftools,
  libbpf,
  kernel,
}:
stdenvNoCC.mkDerivation {
  pname = "origin-loader";
  inherit (kernel) version;

  src = ./origin-loader.bpf.c;
  dontUnpack = true;

  nativeBuildInputs = [
    llvmPackages.clang-unwrapped
    bpftools
  ];

  buildPhase = ''
    runHook preBuild
    bpftool btf dump file ${kernel.dev}/vmlinux format c > vmlinux.h
    clang -g -O2 -target bpf -mcpu=v3 -Wall -Werror -DBPF_NO_KFUNC_PROTOTYPES \
      -isystem . -I${lib.getDev libbpf}/include \
      -c $src -o origin-loader.bpf.o
    runHook postBuild
  '';

  installPhase = ''
    runHook preInstall
    install -Dm444 origin-loader.bpf.o $out/lib/bpf/origin-loader.bpf.o
    runHook postInstall
  '';

  dontFixup = true;

  meta = {
    description = "binfmt_misc handler that resolves $ORIGIN in the ELF interpreter of ${kernel.version}";
    license = lib.licenses.gpl2Only;
    platforms = lib.platforms.linux;
  };
}
