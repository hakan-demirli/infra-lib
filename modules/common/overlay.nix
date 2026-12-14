_final: prev: {
  headscale =
    prev.lib.throwIfNot (prev.lib.versionOlder prev.headscale.version "0.30.0")
      "headscale ${prev.headscale.version} answers the map request of a deleted node with 404 itself (juanfont/headscale#3692). Drop patches/headscale-deleted-node-map-404.patch from modules/common/overlay.nix."
      (
        prev.headscale.overrideAttrs (old: {
          patches = (old.patches or [ ]) ++ [ ./patches/headscale-deleted-node-map-404.patch ];
        })
      );
}
