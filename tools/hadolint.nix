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
if fixShellTracking then
  hl.justStaticExecutables (
    lib.pipe haskellPackages.hadolint [
      (hl.appendPatch shellTrackingPatch)
      skipJunitClockRace
    ]
  )
else
  pkgs.hadolint
