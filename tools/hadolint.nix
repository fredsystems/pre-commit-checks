# hadolint as pre-commit-checks builds it for the docker hook.
#
# `pkgs` is the flake's own `nixpkgs-tools`, never a consumer's nixpkgs, so
# this is one derivation per pre-commit-checks revision. CI builds it once and
# pushes it to fredsystems.cachix.org (.github/workflows/cache.yaml); every
# consumer then substitutes it instead of compiling hadolint on each Lint run.
{ pkgs }:

let
  inherit (pkgs) lib haskellPackages;
  hl = pkgs.haskell.lib.compose;

  # FIXME(nixpkgs-594855-hadolint-ghc912): WORKAROUND, not a fix.
  # https://github.com/NixOS/nixpkgs/issues/594855
  # GHC 9.12 ships time-1.14 and Cabal-syntax-3.14.2.0, which sit outside the
  # cabal upper bounds of language-docker 16.0.0 (`time <1.14`) and spdx
  # 1.1.0.1 (`Cabal-syntax <3.13 || >=3.16.1.0`), breaking hadolint on
  # nixos-unstable. Each jailbreak is guarded on GHC >= 9.12, the affected
  # version, and nixpkgs not having patched it yet, so an upstream fix falls
  # back to the cached pkgs.hadolint automatically. Once the upstream issue is
  # closed, drop fixLanguageDocker/fixSpdx and their override; if no other
  # FIXME below remains, this file can return pkgs.hadolint unchanged. Tracked
  # by fredsystems/nixos .github/workflows/track-upstream-fixes.yaml.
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

  # FIXME(hadolint-junit-clock-race): WORKAROUND, not a fix.
  # test/Hadolint/Formatter/JUnitSpec.hs reads the clock once when the spec
  # loads and builds its expected <testsuite> name and id from it, to the
  # second; the formatter reads the clock again when it renders. When a second
  # boundary falls between the two, all three JUnit tests fail (seen on
  # 2026-12-03: expected 18:31:04, got 18:31:05) and so does the whole
  # hadolint build. Skips only that spec, in the build we make ourselves;
  # every other test still runs, including the ones covering the patch above.
  # Delete this step once upstream's JUnit test no longer depends on the wall
  # clock. Tracked by fredsystems/nixos
  # .github/workflows/track-upstream-fixes.yaml.
  skipJunitClockRace = hl.overrideCabal (drv: {
    testFlags = (drv.testFlags or [ ]) ++ [
      "--skip"
      "/Hadolint.Formatter.JUnit/"
    ];
  });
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
      skipJunitClockRace
    ]
  )
else
  pkgs.hadolint
