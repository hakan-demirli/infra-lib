{
  logicalCpus =
    hardware:
    hardware.cpu_sockets
    * (
      hardware.cpu_cores_per_socket * hardware.cpu_threads_per_core
      + hardware.cpu_efficiency_cores_per_socket
    );

  hasNvidia =
    hardware:
    builtins.elem hardware.gpu [
      "nvidia"
      "amd+nvidia"
      "intel+nvidia"
    ];
}
