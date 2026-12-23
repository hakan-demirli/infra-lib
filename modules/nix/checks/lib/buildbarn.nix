{ pkgs, ... }:
let
  inherit (pkgs) lib;

  toolchain = import ../../../lib/relocated-closure {
    inherit pkgs;
    name = "buildbarn-test";
    roots = [
      pkgs.bash
      pkgs.coreutils
    ];
  };

  project = pkgs.runCommand "buildbarn-test-project" { } ''
    mkdir -p $out/toolchains $out/platforms $out/none
    touch $out/.buckroot $out/none/BUCK

    cat > $out/.buckconfig <<'EOF'
    [cells]
      root = .
      prelude = prelude
      toolchains = toolchains
      none = none

    [cell_aliases]
      config = prelude
      ovr_config = prelude
      fbcode = none
      fbsource = none
      fbcode_macros = none
      buck = none

    [external_cells]
      prelude = bundled

    [parser]
      target_platform_detector_spec = target:root//...->prelude//platforms:default target:prelude//...->prelude//platforms:default target:toolchains//...->prelude//platforms:default

    [build]
      execution_platforms = root//platforms:remote

    [buck2_re_client]
      engine_address = grpc://localhost:8980
      action_cache_address = grpc://localhost:8980
      cas_address = grpc://localhost:8980
      tls = false
      instance_name =
    EOF

    cat > $out/toolchains/BUCK <<'EOF'
    load("@root//:defs.bzl", "nix_closure")

    nix_closure(
        name = "closure",
        path = "${toolchain}",
        visibility = ["PUBLIC"],
    )
    EOF

    cat > $out/defs.bzl <<'EOF'
    def _nix_closure_impl(ctx):
        tree = ctx.actions.declare_output("closure", dir = True)
        ctx.actions.run(
            cmd_args("sh", "-c", 'cp -a "$1/." "$2" && chmod -R u+w "$2"', "--", ctx.attrs.path, tree.as_output()),
            category = "nix_closure",
            local_only = True,
        )
        return [DefaultInfo(default_output = tree)]

    nix_closure = rule(
        impl = _nix_closure_impl,
        attrs = {"path": attrs.string()},
    )

    def _host_name_impl(ctx):
        closure = ctx.attrs.closure[DefaultInfo].default_outputs[0]
        out = ctx.actions.declare_output("host")
        ctx.actions.run(
            cmd_args(
                closure.project("${toolchain.locate pkgs.bash}/bin/bash"),
                "-c",
                '"$1" -n > "$2"',
                "--",
                closure.project("${toolchain.locate pkgs.coreutils}/bin/uname"),
                out.as_output(),
                hidden = closure,
            ),
            env = ctx.attrs.env,
            category = "host_name",
            identifier = ctx.label.name,
        )
        return [DefaultInfo(default_output = out)]

    def _script_impl(ctx):
        script = ctx.actions.write(
            "script.sh",
            [
                "#!/usr/bin/env bash",
                "set -euo pipefail",
                "mkdir -p packed/top unpacked",
                'echo "$HOSTNAME $BASH_VERSION" > packed/top/out',
                "tar -czf packed.tar.gz -C packed top",
                "tar -xzf packed.tar.gz -C unpacked --strip-components=1",
                'cp unpacked/out "$1"',
            ],
            is_executable = True,
        )
        out = ctx.actions.declare_output("out")
        ctx.actions.run(cmd_args(script, out.as_output()), category = "script")
        return [DefaultInfo(default_output = out)]

    script = rule(impl = _script_impl, attrs = {})

    def _shell_impl(ctx):
        script = ctx.actions.write(
            "script.sh",
            ["#!/usr/bin/env bash", "set -euo pipefail"] + ctx.attrs.lines,
            is_executable = True,
        )
        out = ctx.actions.declare_output("out")
        ctx.actions.run(cmd_args(script, out.as_output()), category = "shell", identifier = ctx.label.name)
        return [DefaultInfo(default_output = out)]

    shell = rule(impl = _shell_impl, attrs = {"lines": attrs.list(attrs.string())})

    host_name = rule(
        impl = _host_name_impl,
        attrs = {
            "closure": attrs.dep(default = "toolchains//:closure"),
            "env": attrs.dict(attrs.string(), attrs.string(), default = {}),
        },
    )
    EOF

    cat > $out/platforms/BUCK <<'EOF'
    load(":defs.bzl", "remote_platform")

    remote_platform(
        name = "remote",
        cpu_configuration = "prelude//cpu:x86_64",
        os_configuration = "prelude//os:linux",
    )
    EOF

    cat > $out/platforms/defs.bzl <<'EOF'
    load("@prelude//cfg/exec_platform:marker.bzl", "get_exec_platform_marker")

    def _remote_platform_impl(ctx):
        constraints = dict()
        constraints.update(ctx.attrs.cpu_configuration[ConfigurationInfo].constraints)
        constraints.update(ctx.attrs.os_configuration[ConfigurationInfo].constraints)
        cfg = ConfigurationInfo(constraints = constraints, values = {})
        platform = ExecutionPlatformInfo(
            label = ctx.label.raw_target(),
            configuration = cfg,
            executor_config = CommandExecutorConfig(
                local_enabled = True,
                remote_enabled = True,
                use_limited_hybrid = False,
                remote_execution_properties = {"OSFamily": "linux"},
                remote_execution_use_case = "buck2-default",
                remote_output_paths = "output_paths",
            ),
        )
        return [
            DefaultInfo(),
            platform,
            PlatformInfo(label = str(ctx.label.raw_target()), configuration = cfg),
            ExecutionPlatformRegistrationInfo(
                platforms = [platform],
                exec_marker_constraint = get_exec_platform_marker(),
            ),
        ]

    remote_platform = rule(
        impl = _remote_platform_impl,
        attrs = {
            "cpu_configuration": attrs.dep(providers = [ConfigurationInfo]),
            "os_configuration": attrs.dep(providers = [ConfigurationInfo]),
        },
    )
    EOF

    cat > $out/BUCK <<'EOF'
    load(":defs.bzl", "host_name", "script", "shell")

    script(name = "script")

    shell(
        name = "limits",
        lines = [
            "cgroup=/sys/fs/cgroup$(cut -d: -f3 /proc/self/cgroup)",
            'echo "$(cat "$cgroup/cpu.max") $(cat "$cgroup/memory.max") $(cat "$cgroup/memory.swap.max")" > "$1"',
        ],
    )

    shell(
        name = "hog",
        lines = [
            'case "$HOSTNAME" in worker*) ;; *) exit 1 ;; esac',
            'head -c 2G /dev/zero | tail > "$1"',
        ],
    )

    [
        host_name(
            name = name,
            env = {"BUILDBARN_AFFINITY_KEY": "agent/crate"},
        )
        for name in ["first", "second", "third"]
    ]

    [host_name(name = name) for name in ["plain", "after"]]
    EOF
  '';

  common = {
    imports = [
      ../../../system/persistent-dirs.nix
      ../../../services/buildbarn
    ];
    services.cluster-buildbarn = {
      schedulerHost = "scheduler";
      storageHosts = [
        "worker1"
        "worker2"
      ];
      frontend.enable = true;
      storage.sizeGiB = 1;
      openFirewall = true;
    };
    virtualisation.memorySize = 1536;
  };

  worker = {
    imports = [ common ];
    boot.kernelPackages = pkgs.linuxPackages_latest;
    services.cluster-buildbarn = {
      storage.enable = true;
      worker = {
        enable = true;
        slots = 2;
        actionMemoryGiB = 1;
        affinity.enable = true;
      };
    };
    virtualisation.memorySize = lib.mkForce 3072;
    boot.kernel.sysctl."vm.panic_on_oom" = 0;
    services.prometheus.exporters.node = {
      enable = true;
      openFirewall = true;
    };
  };
in
pkgs.testers.runNixOSTest {
  name = "buildbarn";

  node.specialArgs = {
    host = null;
    cluster = null;
  };

  nodes = {
    scheduler = {
      imports = [ common ];
      services.cluster-buildbarn.scheduler = {
        enable = true;
        affinityHosts = {
          worker1 = 2;
          worker2 = 2;
        };
      };
    };

    client = {
      imports = [ common ];
      environment.systemPackages = [ pkgs.buck2 ];
      virtualisation.memorySize = lib.mkForce 3072;
    };

    worker1 = worker;
    worker2 = worker;
  };

  testScript = ''
    import json

    start_all()

    for node in (worker1, worker2):
        node.wait_for_unit("buildbarn-storage.service")
        node.wait_for_unit("buildbarn-worker.service")
        node.wait_for_open_port(8981)
    scheduler.wait_for_unit("buildbarn-scheduler.service")
    scheduler.wait_for_unit("buildbarn-router.service")
    scheduler.wait_for_open_port(8982)
    scheduler.wait_for_open_port(8983)
    client.wait_for_open_port(8980)

    with subtest("every worker registers its shared and affinity queues"):
        scheduler.wait_until_succeeds(
            "test $(curl -sf localhost:9982/metrics"
            " | grep -c '^buildbarn_builder_in_memory_build_queue_workers_created_total') -eq 3",
            timeout=120,
        )

    client.succeed("cp -r ${project} /root/project && chmod -R u+w /root/project")

    def build(*targets):
        return client.succeed(
            "cd /root/project && HOME=/root buck2 build --prefer-remote --show-full-output "
            + " ".join(targets)
            + " 2>&1"
        )

    def output_of(log, target):
        for line in log.splitlines():
            if line.startswith(f"root//:{target} "):
                return client.succeed(f"cat {line.split()[1]}").strip()
        raise AssertionError(f"no output for {target} in:\n{log}")

    with subtest("actions with one affinity key run on one worker host"):
        log = build("//:first", "//:second", "//:plain")
        home = output_of(log, "first")
        assert home in ("worker1", "worker2"), f"unexpected worker {home!r}"
        assert output_of(log, "second") == home, log
        assert output_of(log, "plain") in ("worker1", "worker2"), log

    with subtest("the router keeps the home across a restart, and the scheduler keeps running"):
        homes = json.loads(scheduler.succeed("cat /var/lib/buildbarn/router/homes.json"))
        assert homes == {"agent/crate": home}, homes
        invocation = "systemctl show -p InvocationID --value buildbarn-scheduler.service"
        scheduler_run = scheduler.succeed(invocation)
        scheduler.succeed("systemctl restart buildbarn-router.service")
        scheduler.wait_for_open_port(8985)
        assert scheduler.succeed(invocation) == scheduler_run, "restarting the router restarted the scheduler"
        assert output_of(build("//:third"), "third") == home

    with subtest("scripts run on the static userland of the runner"):
        host, version = output_of(build("//:script"), "script").split(" ", 1)
        assert host in ("worker1", "worker2"), host
        assert version.startswith("${lib.versions.majorMinor pkgs.pkgsStatic.bash.version}."), version

    with subtest("an action has no CPU limit and has a memory limit"):
        quota, _, memory, swap = output_of(build("//:limits"), "limits").split()
        assert quota == "max", quota
        assert memory == str(1024**3), memory
        assert swap == str(1024**3), swap
        for node in (worker1, worker2):
            assert node.succeed("cat /sys/fs/cgroup/builds.slice/cpu.weight").strip() == "20"

    with subtest("an action over its memory fails, and the runners stay up"):
        units = "systemctl show -p InvocationID --value 'buildbarn-runner-*.service' buildbarn-worker.service"
        kills = "cat /sys/fs/cgroup/builds.slice/buildbarn-runner-shared-*.service/memory.events | grep -c '^oom_kill [1-9]' || true"
        runs = [node.succeed(units) for node in (worker1, worker2)]
        client.fail("cd /root/project && HOME=/root buck2 build --prefer-remote //:hog 2>&1")
        assert sum(int(node.succeed(kills)) for node in (worker1, worker2)) == 1, "no runner hit its memory limit"
        assert [node.succeed(units) for node in (worker1, worker2)] == runs, "a runner or a worker restarted"
        assert output_of(build("//:after"), "after") in ("worker1", "worker2")

    with subtest("plain actions come from the cache, affinity actions do not"):
        client.succeed("cd /root/project && HOME=/root buck2 clean")
        log = build("//:plain", "//:first")
        assert "cached: 1, remote: 1" in log, log
        assert output_of(log, "first") == home, log
  '';
}
