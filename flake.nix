{
  description = "Fred's shared modular pre-commit framework";

  inputs = {
    nixpkgs.url = "github:nixos/nixpkgs/nixos-unstable";

    # What this flake builds its own tools from (`tools` below). Separate from
    # `nixpkgs` on purpose: consumers set `precommit.inputs.nixpkgs.follows`,
    # and that must not reach these. Otherwise every consumer's lock is its
    # own derivation and the binary cache never hits.
    nixpkgs-tools.url = "github:nixos/nixpkgs/nixos-unstable";

    git-hooks = {
      url = "github:cachix/git-hooks.nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };

    flake-utils.url = "github:numtide/flake-utils";
    rust-overlay.url = "github:oxalica/rust-overlay";
  };

  outputs =
    {
      self,
      nixpkgs,
      nixpkgs-tools,
      git-hooks,
      flake-utils,
      rust-overlay,
      ...
    }:
    let
      systems = flake-utils.lib.defaultSystems;

      inherit (nixpkgs) lib;

      # ──────────────────────────────────────────────────────────────
      # Tools this flake builds itself rather than taking from a cache
      # that already has them. Built from nixpkgs-tools, so each is one
      # derivation per revision of this flake, pushed to
      # fredsystems.cachix.org by .github/workflows/cache.yaml and
      # exported as `packages.<system>.<name>`.
      # ──────────────────────────────────────────────────────────────
      tools = system: {
        hadolint = import ./tools/hadolint.nix {
          pkgs = import nixpkgs-tools { inherit system; };
        };
      };

      # ──────────────────────────────────────────────────────────────
      # Normalize + merge helpers
      # ──────────────────────────────────────────────────────────────
      normalize = m: {
        hooks = m.hooks or { };
        excludes = m.excludes or [ ];
        passthru = {
          devPackages = m.passthru.devPackages or [ ];
        };
      };

      mergeModules =
        modules:
        let
          ms = map normalize modules;
        in
        {
          hooks = lib.foldl' (a: b: a // b.hooks) { } ms;
          excludes = lib.concatLists (map (m: m.excludes) ms);
          passthru = {
            devPackages = lib.concatLists (map (m: m.passthru.devPackages) ms);
          };
        };

      # ──────────────────────────────────────────────────────────────
      # extraHooks guard
      #
      # An extraHooks entry replaces the bundle hook of the same name whole,
      # and git-hooks defaults `enable` to false. So a partial entry such as
      # `xtask-check.excludes = [ ... ]` would delete the hook with no error.
      # Every entry must therefore set `enable`; one that does not could only
      # ever have been a hook that never runs.
      #
      # The whole of extraHooks must not be a module value either: `//` onto
      # the bundles' hooks would turn the merged set into that value, and the
      # module system would then read only its contents, dropping every
      # bundle hook.
      #
      # An entry that is itself a module value (mkMerge, mkIf, mkForce, a
      # function, a path) is passed through: what it defines is not known
      # until the module system evaluates it.
      #
      # This is not in mkRun, because a bundle may itself hold a hook without
      # `enable`: the rust bundle's xtask-check is empty without enableXtask.
      # The `extra-hooks-guard` check covers what is rejected and accepted.
      # ──────────────────────────────────────────────────────────────
      incompleteExtraHooks =
        extraHooks:
        let
          isIncomplete = hook: lib.isAttrs hook && !(hook ? _type) && !(hook ? enable);
        in
        lib.attrNames (lib.filterAttrs (_: isIncomplete) extraHooks);

      checkExtraHooks =
        extraHooks:
        let
          incomplete = incompleteExtraHooks extraHooks;
        in
        assert lib.assertMsg (!(extraHooks ? _type))
          "pre-commit-checks: extraHooks must be a plain attribute set, not mkMerge, mkIf or mkForce around the whole set, which would drop every bundle hook. Combine sets with `//`, and add hooks conditionally with `lib.optionalAttrs`.";
        assert lib.assertMsg (incomplete == [ ]) ''
          pre-commit-checks: these extraHooks entries do not set `enable`, so they would silently never run: ${lib.concatStringsSep ", " incomplete}
          An entry replaces a bundle hook of the same name whole. To change only some fields, merge onto the bundle hook: (precommit.lib.mkRustCheck { ... }).hooks.<id> // { excludes = [ ... ]; }
          If the entry already does that, the bundle did not provide the hook with those arguments (xtask-check needs `enableXtask = true`).
          A new hook needs `enable = true`; to turn a hook off, set `enable = false`; for a conditional hook, set `enable` to the condition. See "Changing a bundle hook" in the pre-commit-checks README.'';
        extraHooks;

      # ──────────────────────────────────────────────────────────────
      # Hook tool
      #
      # Every consumer runs its hooks with prek. git-hooks.nix's default
      # `package` changed from Python pre-commit to prek in 26f3f17f, so a
      # consumer that called git-hooks' `run` itself switched tools on a
      # flake bump while mkCheck still pinned pre-commit. The two tools
      # cannot share a hooks directory: each one's `uninstall` skips the
      # other's hook, its `install` then moves that hook to `<hook>.legacy`
      # and runs it as well (migration mode), and the legacy hook refuses
      # to run in migration mode, so every commit fails. A tool is pinned
      # here and lib.mkRun is the only way in, so that cannot recur.
      #
      # The same shim git-hooks.nix uses as its default: prek, plus a
      # `pre-commit` command for scripts and habits that call that name.
      # ──────────────────────────────────────────────────────────────
      hookTool =
        pkgs:
        pkgs.symlinkJoin {
          name = "prek-shimful-${pkgs.prek.version}";
          paths = [ pkgs.prek ];
          postBuild = ''
            ln -s prek $out/bin/pre-commit
          '';
          meta = pkgs.prek.meta // {
            mainProgram = "prek";
          };
          passthru = pkgs.prek.passthru // {
            pname = "prek";
          };
        };

      # Runs before git-hooks' own install and removes what the tool switch
      # left behind, found by the marker line both tools write into their
      # scripts: any `<hook>.legacy` either tool generated (migration mode),
      # and any hook Python pre-commit generated (always the wrong tool now).
      # prek's own hooks and hand-written hooks are kept. git-hooks only
      # reinstalls when the config symlink changes, so after deleting
      # anything this also unlinks the config to force that install;
      # otherwise the clone would be left with no hooks at all. A clone
      # already broken by the switch repairs itself the next time its dev
      # shell loads, and an unbroken one is not touched.
      #
      # It only runs when that install will happen: `configPath` (the
      # evaluated one, so a custom path is honoured) must be absent or a
      # symlink, because git-hooks refuses to replace a regular file, and
      # mkRun skips it entirely when `install.enable` is false.
      cleanStaleHooks =
        pkgs: configPath:
        let
          git = lib.getExe pkgs.git;
          grep = lib.getExe pkgs.gnugrep;
        in
        ''
          __pcc_hooks_dir="$(${git} rev-parse --path-format=absolute --git-common-dir 2>/dev/null)/hooks"
          __pcc_config="$(${git} rev-parse --show-toplevel 2>/dev/null)/"${lib.escapeShellArg configPath}
          if [ -d "$__pcc_hooks_dir" ] && { [ -L "$__pcc_config" ] || [ ! -e "$__pcc_config" ]; }; then
            __pcc_removed=
            for __pcc_hook in "$__pcc_hooks_dir"/*; do
              [ -f "$__pcc_hook" ] || continue
              case "$__pcc_hook" in
                *.legacy) __pcc_marker='^# File generated by (pre-commit|prek):' ;;
                *) __pcc_marker='^# File generated by pre-commit:' ;;
              esac
              if ${grep} -qE "$__pcc_marker" "$__pcc_hook"; then
                rm -f "$__pcc_hook"
                __pcc_removed=1
              fi
            done
            if [ -n "$__pcc_removed" ]; then
              echo 1>&2 "pre-commit-checks: removed stale pre-commit/prek hooks; reinstalling with prek"
              [ -L "$__pcc_config" ] && unlink "$__pcc_config"
            fi
          fi
          unset __pcc_hooks_dir __pcc_hook __pcc_marker __pcc_removed __pcc_config
        '';
    in
    {
      # ──────────────────────────────────────────────────────────────
      # Public library
      # ──────────────────────────────────────────────────────────────
      lib = {
        supportedSystems = systems;

        # git-hooks.nix's `run`, with the hook tool pinned to prek and stale
        # hooks from either tool removed before install (see `hookTool`
        # above). Consumers that build their own hook set (extra local
        # hooks, say) must call this instead of `git-hooks.lib.<system>.run`.
        # Takes everything `run` does except `package`.
        mkRun =
          { system, ... }@args:
          let
            pkgs = import nixpkgs { inherit system; };
            run = git-hooks.lib.${system}.run (
              removeAttrs args [ "system" ]
              // {
                package = hookTool pkgs;
              }
            );
          in
          assert lib.assertMsg (
            !(args ? package)
          ) "pre-commit-checks: lib.mkRun pins the hook tool; do not pass `package`";
          run
          // {
            shellHook =
              lib.optionalString run.config.install.enable (cleanStaleHooks pkgs run.config.configPath)
              + (run.shellHook or "");
          };

        mkBaseCheck =
          {
            system,
            extraExcludes ? [ ],
            enableLinkCheck ? true,
            extraActionlintRunnerLabels ? [ ],
          }:
          let
            pkgs = import nixpkgs { inherit system; };
          in
          import ./checks/base.nix {
            inherit
              pkgs
              extraExcludes
              enableLinkCheck
              extraActionlintRunnerLabels
              ;
          };

        # `rustToolchain` is required: the hooks run the consumer's own
        # toolchain. See checks/rust.nix.
        mkRustCheck =
          {
            system,
            rustToolchain,
            extraExcludes ? [ ],
            enableXtask ? false,
            xtaskType ? "ci",
          }:
          let
            pkgs = import nixpkgs { inherit system; };
          in
          import ./checks/rust.nix {
            inherit
              pkgs
              rustToolchain
              extraExcludes
              enableXtask
              xtaskType
              ;
          };

        mkDockerCheck =
          {
            system,
            extraExcludes ? [ ],
          }:
          let
            pkgs = import nixpkgs { inherit system; };
          in
          import ./checks/docker.nix {
            inherit pkgs extraExcludes;
            inherit (tools system) hadolint;
          };

        mkPythonCheck =
          {
            system,
            extraExcludes ? [ ],
            enableBlack ? true,
            enableFlake8 ? true,
          }:
          let
            pkgs = import nixpkgs { inherit system; };
          in
          import ./checks/python.nix {
            inherit
              pkgs
              extraExcludes
              enableBlack
              enableFlake8
              ;
          };

        mkJavascriptCheck =
          {
            system,
            extraExcludes ? [ ],
            enableBiome ? true,
            enableTsc ? false,
            tsConfig ? "tsconfig.json",
            tscCommand ? null,
          }:
          let
            pkgs = import nixpkgs { inherit system; };
          in
          import ./checks/javascript.nix {
            inherit
              pkgs
              extraExcludes
              enableBiome
              enableTsc
              tsConfig
              tscCommand
              ;
          };

        # ──────────────────────────────────────────────────────────────
        # MASTER ENTRY POINT
        # ──────────────────────────────────────────────────────────────
        mkCheck =
          {
            system,
            src,
            extraExcludes ? [ ],

            # Repo-local hooks, merged over the bundles' hooks last. A hook of
            # the same name as a bundle hook replaces it whole, so every entry
            # must set `enable` (see checkExtraHooks).
            extraHooks ? { },

            # Required with check_rust: the consumer's own toolchain (see
            # checks/rust.nix).
            rustToolchain ? null,

            check_rust ? false,
            check_docker ? false,
            check_python ? false,
            check_javascript ? false,

            enableXtask ? false,
            enableLinkCheck ? true,
            extraActionlintRunnerLabels ? [ ],

            rust_options ? {
              xtaskCheck = "ci";
            },

            python ? {
              enableBlack = true;
              enableFlake8 = true;
            },

            # `tscCommand`: run the project's own tsc instead of nixpkgs', e.g.
            # "acarshub-backend/node_modules/.bin/tsc" (relative to the repo
            # root). See checks/javascript.nix.
            javascript ? {
              enableBiome = true;
              enableTsc = false;
              tsConfig = "tsconfig.json";
            },
          }:
          let
            base = self.lib.mkBaseCheck {
              inherit
                system
                extraExcludes
                enableLinkCheck
                extraActionlintRunnerLabels
                ;
            };

            rust =
              if check_rust then
                assert lib.assertMsg (rustToolchain != null)
                  "pre-commit-checks: check_rust needs `rustToolchain`, the repo's own toolchain, e.g. pkgs.rust-bin.fromRustupToolchainFile ./rust-toolchain.toml";
                self.lib.mkRustCheck {
                  inherit
                    system
                    rustToolchain
                    extraExcludes
                    enableXtask
                    ;
                  xtaskType = rust_options.xtaskCheck or "ci";
                }
              else
                null;

            docker = if check_docker then self.lib.mkDockerCheck { inherit system extraExcludes; } else null;

            pythonCheck =
              if check_python then
                self.lib.mkPythonCheck {
                  inherit system extraExcludes;
                  inherit (python) enableBlack enableFlake8;
                }
              else
                null;

            javascriptCheck =
              if check_javascript then
                self.lib.mkJavascriptCheck {
                  inherit system extraExcludes;
                  inherit (javascript) enableBiome enableTsc tsConfig;
                  tscCommand = javascript.tscCommand or null;
                }
              else
                null;

            modules = [
              base
            ]
            ++ lib.optionals (rust != null) [ rust ]
            ++ lib.optionals (docker != null) [ docker ]
            ++ lib.optionals (pythonCheck != null) [ pythonCheck ]
            ++ lib.optionals (javascriptCheck != null) [ javascriptCheck ];

            merged = mergeModules modules;

            hooksRun = self.lib.mkRun {
              inherit system src;
              hooks = merged.hooks // checkExtraHooks extraHooks;
              inherit (merged) excludes;
            };

            # The check derivation runs in the network-less Nix sandbox; tell
            # network-dependent hooks (lychee) explicitly. `nix develop` also
            # sets NIX_BUILD_TOP, so that cannot be used to detect a build.
            # overrideAttrs drops the extra attributes git-hooks attaches
            # (shellHook, enabledPackages, config, ...), so they are taken
            # from hooksRun and only the derivation itself from the override.
            run = hooksRun.overrideAttrs (old: {
              env = (old.env or { }) // {
                PRE_COMMIT_CHECKS_OFFLINE = "1";
              };
            });
          in
          hooksRun
          // run
          // {
            inherit (merged) passthru;
            shellHook = hooksRun.shellHook or "";
            enabledPackages = hooksRun.enabledPackages or [ ];
          };
      };

      ##############################################################################
      ## OVERLAYS
      ##
      ## rust: oxalica/rust-overlay at this flake's pin, so Rust consumers share
      ## one pin (bumped with this flake) instead of each carrying their own
      ## rust-overlay input. It supplies `rust-bin`; the consumer still chooses
      ## its toolchain from it and passes that to mkCheck as `rustToolchain`:
      ##   pkgs = import nixpkgs { inherit system; overlays = [ precommit.overlays.rust ]; };
      ##   rustToolchain = pkgs.rust-bin.fromRustupToolchainFile ./rust-toolchain.toml;
      ##############################################################################
      overlays.rust = import rust-overlay;

      ##############################################################################
      ## PACKAGES
      ##
      ## link-check: the lychee hook on its own, for consumers whose CI runs
      ## the hooks inside the Nix sandbox (no network) and so needs a separate
      ## online link-check step:
      ##   nix run --inputs-from . <input>#link-check -- <files>
      ##
      ## Everything from `tools` too, so a consumer that wants one of them
      ## outside the hook suite (a dev shell, say) gets the cached build:
      ##   precommit.packages.${system}.hadolint
      ##############################################################################
      packages = nixpkgs.lib.genAttrs systems (
        system:
        tools system
        // {
          link-check = (self.lib.mkBaseCheck { inherit system; }).linkCheck;
        }
      );

      ##############################################################################
      ## CHECKS FOR *THIS* REPO
      ##
      ## These double as a "does the exported hook suite still build?" gate.
      ## Every variant a consumer can request via `lib.mkCheck` is instantiated
      ## here against this repo's own source, so CI (linux + darwin) proves that
      ## a PR will not break the hook suite for downstream consumers: every hook
      ## binary must resolve and the git-hooks run derivation must build.
      ##############################################################################
      checks = nixpkgs.lib.genAttrs systems (
        system:
        let
          mk =
            args:
            self.lib.mkCheck (
              {
                inherit system;
                src = ./.;
              }
              // args
            );

          # Stands in for a consumer's own toolchain, built the way a consumer
          # builds it: from the exported overlay.
          rustToolchain =
            (import nixpkgs {
              inherit system;
              overlays = [ self.overlays.rust ];
            }).rust-bin.stable.latest.default;
        in
        {
          # Back-compat: the original python variant.
          pre-commit = mk { check_python = true; };

          # Base hooks only (no language bundles).
          suite-base = mk { };

          # Each language bundle layered on top of the base.
          suite-python = mk { check_python = true; };
          suite-rust = mk {
            check_rust = true;
            inherit rustToolchain;
          };
          suite-docker = mk { check_docker = true; };
          suite-javascript = mk { check_javascript = true; };

          # Everything at once: the maximal hook set a consumer could enable.
          suite-all = mk {
            check_rust = true;
            inherit rustToolchain;
            check_docker = true;
            check_python = true;
            check_javascript = true;
          };

          # extraHooks is merged in, and replaces a bundle hook of the same
          # name whole.
          suite-extra-hooks = mk {
            extraHooks = {
              pcc-extra-hook = {
                enable = true;
                name = "extraHooks smoke test";
                entry = "true";
                pass_filenames = false;
              };
              check-yaml.enable = false;
            };
          };

          # Which files shellcheck-bash lints, and as which shell. Runs the
          # hook's own wrapper with a stand-in shellcheck that prints its
          # arguments. The wrapper gets no other tool, neither from its
          # runtimeInputs nor from the caller's PATH, so detection cannot go
          # back to starting processes for every file.
          shellcheck-selection =
            let
              pkgs = nixpkgs.legacyPackages.${system};
              withheld = throw "shellcheck-selection: the shellcheck wrapper must detect scripts with bash built-ins only";
              hook =
                (import ./checks/base.nix {
                  pkgs = pkgs // {
                    shellcheck = pkgs.writeShellScriptBin "shellcheck" ''printf '%s\n' "$@"'';
                    coreutils = withheld;
                    gnugrep = withheld;
                  };
                }).hooks.shellcheck-bash;
            in
            assert lib.assertMsg (hook.types == [ "file" ] && hook.files == ".*")
              "shellcheck-selection: shellcheck-bash must be given every file; narrowing it by type or name drops scripts without an extension";
            pkgs.runCommand "shellcheck-selection" { } ''
              mkdir files && cd files

              # Selected as bash.
              printf '#!/bin/bash\n' > bash-path
              printf '#!/usr/bin/env bash' > bash-env-no-newline
              printf '#!/usr/bin/env -S bash -e\n' > bash-env-args
              printf '#!/command/with-contenv bash\r\n' > bash-contenv-crlf
              printf '# comment\n#!/bin/bash\n' > bash-second-line
              printf '#!/bin/sh\n# shellcheck shell=bash\n' > bash-directive-wins
              printf ' \t#shellcheck\tshell=bash\n' > bash-directive-only
              printf '#!/bin/bash\n' > 'bash name with spaces'
              printf '#!/bin/bash\n' > ./-bash-leading-dash

              # Selected as sh.
              printf '#!/bin/sh\n' > sh-path
              printf '#!/bin/busybox sh\n' > sh-busybox
              printf '#!/usr/bin/with-contenv sh\n' > sh-contenv
              printf '#!/bin/bash\n# shellcheck shell=sh\n' > sh-directive-wins

              # Not selected.
              printf '#!/usr/bin/env python3\n' > no-python
              printf '#!/bin/zsh\n' > no-zsh
              printf '#!/bin/bash_like\n' > no-longer-word
              printf 'x\ny\n#!/bin/bash\n' > no-third-line
              printf 'echo bash\n' > no-shebang
              printf '\0\377#!/bin/bash\n' > no-binary
              : > no-empty
              mkdir no-directory
              # Comes right after bash-second-line, whose lines it must not
              # inherit.
              printf '#!/bin/bash\n' > bash-second-line-unreadable
              chmod 000 bash-second-line-unreadable

              cat > ../expected <<'EOF'
              --shell=bash
              --external-sources
              ./-bash-leading-dash
              bash name with spaces
              bash-contenv-crlf
              bash-directive-only
              bash-directive-wins
              bash-env-args
              bash-env-no-newline
              bash-path
              bash-second-line
              --shell=sh
              --external-sources
              sh-busybox
              sh-contenv
              sh-directive-wins
              sh-path
              EOF

              # Fixes the order `*` expands in.
              LC_ALL=C
              for locale in C C.UTF-8; do
                LC_ALL="$locale" PATH=/no-such-directory ${hook.entry} * no-such-file > ../actual
                diff -u ../expected ../actual
              done
              touch "$out"
            '';

          # The extraHooks guard (checkExtraHooks) rejects plain entries that
          # would silently never run, and leaves working ones alone. Without
          # the guard all of `rejected` evaluates, so this check fails if it
          # is removed or no longer wired into mkCheck. CI builds only the
          # names listed in .github/workflows/lint.yaml.
          extra-hooks-guard =
            let
              check =
                extraHooks:
                mk {
                  check_rust = true;
                  check_docker = true;
                  enableXtask = true;
                  inherit rustToolchain extraHooks;
                };
              rustHooks = args: (self.lib.mkRustCheck ({ inherit system rustToolchain; } // args)).hooks;

              evaluates = extraHooks: (builtins.tryEval (check extraHooks).drvPath).success;
              isEnabled = id: extraHooks: (check extraHooks).config.hooks.${id}.enable;
              runs = id: extraHooks: evaluates extraHooks && isEnabled id extraHooks;
              isOff = id: extraHooks: evaluates extraHooks && !(isEnabled id extraHooks);

              partial.excludes = [ "^docs/" ];
              whole = {
                enable = true;
                entry = "true";
              };

              rejected = {
                partial-xtask.xtask-check = partial;
                partial-bundle-hook.cargo-clippy = partial;
                partial-builtin-hook.hadolint = partial;
                merge-without-enableXtask.xtask-check = (rustHooks { }).xtask-check // partial;
                entry-without-enable.pcc-extra-hook.entry = "true";
                empty.pcc-extra-hook = { };
                partial-beside-whole = {
                  cargo-clippy = partial;
                  pcc-extra-hook = whole;
                };
                whole-set-mkMerge = lib.mkMerge [ { pcc-extra-hook = whole; } ];
                whole-set-mkIf = lib.mkIf true { pcc-extra-hook = whole; };
                whole-set-mkForce = lib.mkForce { pcc-extra-hook = whole; };
              };

              # tryEval cannot see the error message, so the names it lists
              # are checked here.
              named = incompleteExtraHooks {
                cargo-clippy = partial;
                check-yaml.enable = false;
                hadolint = partial;
                pcc-extra-hook = whole;
              };

              # The merged hook keeps the bundle's command and gains the change.
              mergeKeeps =
                id: hook: change:
                let
                  extraHooks.${id} = hook // change;
                  merged = (check extraHooks).config.hooks.${id};
                  expected = {
                    inherit (hook) entry args;
                  }
                  // change;
                in
                runs id extraHooks && lib.intersectAttrs expected merged == expected;

              accepted = {
                new-hook = runs "pcc-extra-hook" { pcc-extra-hook = whole; };
                disable = isOff "check-yaml" { check-yaml.enable = false; };
                enable-builtin = runs "gofmt" { gofmt.enable = true; };
                merge-excludes = mergeKeeps "xtask-check" (rustHooks { enableXtask = true; }).xtask-check partial;
                merge-files = mergeKeeps "cargo-clippy" (rustHooks { }).cargo-clippy {
                  files = "\\.(rs|sql)$";
                };
                mkMerge = runs "pcc-extra-hook" { pcc-extra-hook = lib.mkMerge [ whole ]; };
                mkIf = runs "pcc-extra-hook" { pcc-extra-hook = lib.mkIf true whole; };
                function = runs "pcc-extra-hook" { pcc-extra-hook = _: whole; };
              };

              wronglyAccepted = lib.attrNames (lib.filterAttrs (_: evaluates) rejected);
              wronglyRejected = lib.attrNames (lib.filterAttrs (_: ok: !ok) accepted);
            in
            assert lib.assertMsg (
              wronglyAccepted == [ ]
            ) "extra-hooks-guard: accepted, but must be rejected: ${lib.concatStringsSep ", " wronglyAccepted}";
            assert lib.assertMsg (
              wronglyRejected == [ ]
            ) "extra-hooks-guard: must work, but does not: ${lib.concatStringsSep ", " wronglyRejected}";
            assert lib.assertMsg (
              named == [
                "cargo-clippy"
                "hadolint"
              ]
            ) "extra-hooks-guard: the error names the wrong entries: ${lib.concatStringsSep ", " named}";
            nixpkgs.legacyPackages.${system}.runCommand "extra-hooks-guard" { } ''
              echo "${toString (lib.length (lib.attrNames rejected))} shapes rejected, ${toString (lib.length (lib.attrNames accepted))} accepted" | tee "$out"
            '';
        }
      );

      ##############################################################################
      ## DEV SHELL FOR THIS REPO
      ##############################################################################
      devShells = nixpkgs.lib.genAttrs systems (
        system:
        let
          pkgs = import nixpkgs { inherit system; };

          chk = self.checks.${system}.pre-commit;
        in
        {
          default = pkgs.mkShell {
            buildInputs =
              chk.enabledPackages
              ++ [ (hookTool pkgs) ]
              ++ (with pkgs; [
                check-jsonschema
                codespell
                typos
                nixfmt
                markdownlint-cli2
              ]);

            shellHook = ''
              ${chk.shellHook}
              alias pre-commit="pre-commit run --all-files"
            '';
          };
        }
      );
    };
}
