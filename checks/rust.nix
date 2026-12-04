{
  pkgs,
  # The consumer's own toolchain, the same derivation its dev shell and
  # package build use, so the hooks lint with exactly the compiler the
  # project builds with. Build it from the repo's toolchain file, e.g.
  #   pkgs.rust-bin.fromRustupToolchainFile ./rust-toolchain.toml
  # It must include the `clippy` and `rustfmt` components.
  #
  # This module never picks a toolchain and never hands one out: a toolchain
  # chosen here could not match the consumer's pin, and one built from the
  # consumer-followed `nixpkgs` is a different derivation per consumer, so
  # it would not be cached either.
  rustToolchain,
  extraExcludes ? [ ],
  enableXtask ? false,
  xtaskType ? "ci",
}:

let
  defaultExcludes = [
    "^target/"
    "^Cargo.lock$"
    "\\.profraw$"
  ];

  excludes = defaultExcludes ++ extraExcludes;

  # cargo finds `fmt` and `clippy` (cargo-fmt, cargo-clippy) on PATH, not
  # beside itself, so calling the toolchain's cargo directly ran whichever
  # cargo-fmt the caller's PATH had, if any: nixpkgs' in most dev shells,
  # and none in the Nix sandbox. The toolchain goes first on PATH here.
  cargo = pkgs.lib.getExe (
    pkgs.writeShellApplication {
      name = "cargo";
      runtimeInputs = [ rustToolchain ];
      text = ''exec cargo "$@"'';
    }
  );

  # The Nix sandbox has no network, and tombi fetches the schemastore
  # catalog by default. Offline it uses its built-in schemas (Cargo
  # manifests included), so it still lints manifests in full. Detected the
  # same way as for lychee in checks/base.nix.
  tombi = pkgs.lib.getExe (
    pkgs.writeShellApplication {
      name = "tombi-lint";
      runtimeInputs = [ pkgs.tombi ];
      text = ''
        args=(lint --error-on-warnings)
        if [ -n "''${PRE_COMMIT_CHECKS_OFFLINE:-}" ] ||
          { [ -n "''${NIX_BUILD_TOP:-}" ] && [ -z "''${IN_NIX_SHELL:-}" ]; }; then
          args+=(--offline)
        fi
        exec tombi "''${args[@]}" "$@"
      '';
    }
  );

  # Named `cargo-fmt` / `cargo-clippy`, not `rustfmt` / `clippy`: those are
  # git-hooks.nix built-ins, and a hook of the same name merges with the
  # built-in. Ours only replaced `entry`, so the built-in's `package` (nixpkgs'
  # cargo, clippy and rustfmt) stayed, reached every dev shell through
  # `enabledPackages`, and competed on PATH with the real toolchain. None of
  # the cargo hooks sets `package`, so this module adds no Rust to PATH.
  # tombi does: it is a lint tool, and `enabledPackages` putting the same
  # tombi on a dev shell's PATH is the point of it.
  hooks = {
    cargo-fmt = {
      enable = true;
      name = "cargo fmt";
      entry = cargo;
      args = [
        "fmt"
        "--all"
      ];
      files = "\\.rs$";
      pass_filenames = false;
    };

    cargo-clippy = {
      enable = true;
      name = "cargo clippy";
      entry = cargo;
      args = [
        "clippy"
        "--workspace"
        "--all-targets"
      ];
      files = "\\.rs$";
      pass_filenames = false;
    };

    # Every Cargo manifest and TOML config, failing on warnings as well as
    # errors.
    tombi = {
      enable = true;
      name = "tombi (TOML lint)";
      package = pkgs.tombi;
      entry = tombi;
      files = "\\.toml$";
      pass_filenames = true;
    };

    xtask-check = pkgs.lib.optionalAttrs enableXtask {
      enable = true;
      entry = cargo;
      args = [
        "xtask"
        xtaskType
      ];
      pass_filenames = false;
    };
  };
in
{
  inherit hooks excludes;
}
