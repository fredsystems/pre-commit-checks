{
  pkgs,
  extraExcludes ? [ ],
}:

let
  hadolintConfig = pkgs.writeTextFile {
    name = "hadolint.yaml";
    text = ''
      failure-threshold: warning
      ignored:
        - DL3007  # don't use latest tag
        - DL3008  # pin versions
        - DL3018  # pin apk versions
    '';
  };

  baseExcludes = [
    "^.*\\.png$"
    "^.*\\.jpg$"
  ];

  excludes = baseExcludes ++ extraExcludes;

  # FIXME(nixpkgs-594855-hadolint-ghc912): WORKAROUND, not a fix.
  # https://github.com/NixOS/nixpkgs/issues/594855
  # GHC 9.12 ships time-1.14 and Cabal-syntax-3.14.2.0, which sit outside the
  # cabal upper bounds of language-docker 16.0.0 (`time <1.14`) and spdx
  # 1.1.0.1 (`Cabal-syntax <3.13 || >=3.16.1.0`), breaking hadolint on
  # nixos-unstable. Each jailbreak is guarded on GHC >= 9.12, the affected
  # version, and nixpkgs not having patched it yet, so an upstream fix falls
  # back to the cached pkgs.hadolint automatically. Once the upstream issue is
  # closed, drop fixLanguageDocker/fixSpdx and their override; if no other
  # FIXME below remains, drop the whole binding and the `package` line on the
  # hook. Tracked by fredsystems/nixos
  # .github/workflows/track-upstream-fixes.yaml.
  hadolint =
    let
      inherit (pkgs) lib haskellPackages;
      hl = pkgs.haskell.lib.compose;
      isUnpatched =
        drv:
        (drv.patches or [ ]) == [ ]
        && !(lib.hasInfix "jailbreak-cabal" (drv.postPatch or ""))
        && !(lib.hasInfix "Replace Cabal file with edited version" (drv.prePatch or ""));
      ghc912OrNewer = lib.versionAtLeast haskellPackages.ghc.version "9.12";
      fixLanguageDocker =
        ghc912OrNewer
        && haskellPackages.language-docker.version == "16.0.0"
        && isUnpatched haskellPackages.language-docker;
      fixSpdx =
        ghc912OrNewer && haskellPackages.spdx.version == "1.1.0.1" && isUnpatched haskellPackages.spdx;
      # FIXME(hadolint-1257-shell-after-arg): WORKAROUND, not a fix.
      # hadolint 2.15.x resets the tracked shell to /bin/sh on every ARG/ENV,
      # so any RUN after `SHELL ["/bin/bash", ...]` + ARG/ENV is shellchecked
      # as POSIX sh and valid bash raises SC3xxx false positives
      # (https://github.com/hadolint/hadolint/issues/1257). Fixed upstream by
      # 474a638 but not yet released. Guarded on the version the patch was
      # verified against; delete this (and `shellTrackingPatch` below) once a
      # hadolint release containing 474a638 reaches nixos-unstable. Tracked by
      # fredsystems/nixos .github/workflows/track-upstream-fixes.yaml.
      fixShellTracking = haskellPackages.hadolint.version == "2.15.1";
      shellTrackingPatch = pkgs.fetchpatch {
        name = "hadolint-shellcheck-state-tracking.patch";
        url = "https://github.com/hadolint/hadolint/commit/474a6388b820a52e1c2b682e4b8731ce47b03ad4.patch";
        hash = "sha256-v6pUCXHtmwYq7V3Wjqzxjt1c3rEXkk11F/b4sN2zoPI=";
      };
    in
    if fixLanguageDocker || fixSpdx || fixShellTracking then
      hl.justStaticExecutables (
        lib.pipe haskellPackages.hadolint [
          (
            drv:
            drv.override (
              lib.optionalAttrs fixLanguageDocker {
                language-docker = hl.doJailbreak haskellPackages.language-docker;
              }
              // lib.optionalAttrs fixSpdx {
                spdx = hl.doJailbreak haskellPackages.spdx;
              }
            )
          )
          (if fixShellTracking then hl.appendPatch shellTrackingPatch else lib.id)
        ]
      )
    else
      pkgs.hadolint;

  hooks = {
    hadolint = {
      enable = true;
      package = hadolint;
      args = [
        "--config"
        "${hadolintConfig}"
      ];

      files = "(^|/)Dockerfile.*+$|\\.Dockerfile$";
    };
  };
in

{
  inherit hooks excludes;

  enabledPackages = [ ];
  passthru = {
    devPackages = [ ];
    libPath = [ ];
  };
}
