{
  pkgs,
  extraExcludes ? [ ],
  enableBiome ? true,
  enableTsc ? false,
  tsConfig ? "tsconfig.json$",
  # The project's own tsc, as a command run from the repository root, e.g.
  # "acarshub-backend/node_modules/.bin/tsc". tsc type-checks against
  # node_modules and is usually a build dependency too, so in a project with
  # an npm toolchain it belongs to that toolchain: nixpkgs' TypeScript is a
  # different version (and `npx tsc` can resolve to a hoisted transitive
  # copy). The hook then needs node_modules, i.e. it runs in the dev shell
  # after `npm ci`. The Nix sandbox never has node_modules, so there it is
  # skipped with a notice (see `projectTsc`). Null means nixpkgs' tsc.
  tscCommand ? null,
}:

let
  excludes = extraExcludes;

  # TypeScript 7 (the Go port) is what this ruleset targets. Which attribute
  # carries it depends on the consumer's nixpkgs, because consumers set
  # `inputs.nixpkgs.follows` and therefore pick the attribute set, not us:
  #
  #   * newer nixpkgs — `typescript` IS the Go port (7.x) and `typescript-go`
  #     was removed, so referencing the latter is a fatal eval error.
  #   * older nixpkgs — `typescript` is the 5.x TypeScript and the Go port
  #     lives under `typescript-go`.
  #
  # Select on the version rather than on attribute existence: the removed
  # `typescript-go` alias still *exists* as an attribute whose value throws,
  # so `pkgs ? typescript-go` and `or` fallbacks do not help. Testing
  # `typescript.version` first keeps the throwing branch unevaluated.
  tscPackage =
    if pkgs.lib.versionAtLeast pkgs.typescript.version "7" then pkgs.typescript else pkgs.typescript-go;

  useNixpkgsTsc = enableTsc && tscCommand == null;

  # The project's tsc lives in node_modules, which the Nix sandbox (the
  # `nix flake check` build of the hooks) never has. There it is skipped
  # with a notice rather than failing every check. Only there: in a dev
  # shell a missing node_modules still fails, so a broken setup cannot pass
  # unnoticed. Sandbox detection is the same as lychee's in checks/base.nix.
  projectTsc = pkgs.lib.getExe (
    pkgs.writeShellApplication {
      name = "tsc-project";
      text = ''
        if [ -n "''${PRE_COMMIT_CHECKS_OFFLINE:-}" ] ||
          { [ -n "''${NIX_BUILD_TOP:-}" ] && [ -z "''${IN_NIX_SHELL:-}" ]; }; then
          echo "tsc: not run in the Nix build sandbox (no node_modules); it runs in the dev shell after npm ci." >&2
          exit 0
        fi
        exec ${tscCommand} "$@"
      '';
    }
  );

  hooks =
    { }
    // pkgs.lib.optionalAttrs enableBiome {
      biome = {
        enable = true;
        entry = "${pkgs.biome}/bin/biome";
        files = "\\.(js|jsx|ts|tsx)$";
        args = [
          "check"
        ];
      };
    }
    // pkgs.lib.optionalAttrs enableTsc {
      tsc = {
        enable = true;
        entry = if tscCommand != null then projectTsc else "${tscPackage}/bin/tsc";
        args = [
          "--build"
          tsConfig
        ];
        pass_filenames = false;
        # Shows the sandbox notice, which prek would otherwise hide on a
        # passing hook. tsc itself prints nothing when it succeeds.
        verbose = tscCommand != null;
      };
    };
in
{
  inherit hooks excludes;

  passthru = {
    devPackages =
      (pkgs.lib.optional enableBiome pkgs.biome) ++ (pkgs.lib.optional useNixpkgsTsc tscPackage);
  };
}
