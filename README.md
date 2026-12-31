# Pre-Commit Checks Flake

This repository provides a **unified, reusable Nix flake** that defines a standardized set of pre-commit checks for use across multiple repositories.

This is a work in progress.

It is designed to:

- Centralize linting logic
- Avoid duplication of `.pre-commit-config.yaml` across repos
- Allow consumers to **extend excludes** without overriding the base behavior
- Provide consistent, reproducible formatting and linting everywhere

---

## ✨ Features

### 🔧 Base pre-commit checks included

- YAML validation
- End‑of‑file fixer
- Mixed line ending fixer
- Trailing whitespace fixer
- Python (black, flake8)
- Nix (nixfmt, deadnix, statix)
- Shell (shellcheck)
- Dockerfiles (hadolint)
- Markdown / general formatting (prettier)
- Spell checking (codespell)
- GitHub Actions/workflow schema validation

### 🔌 Extensible Excludes

Repositories consuming this flake can **extend** the base exclusion list:

```nix
extraExcludes = [
  "^generated/"
  "^dist/"
  "^third-party/"
];
```

This allows per‑repo customization without duplicating config.

### Link checking

Markdown files are link-checked with [lychee](https://github.com/lycheeverse/lychee)
using a shared base config (headers, accepted status codes, retries, per-host
throttling, and excludes for placeholder hosts such as `http://dockerhost:8080`).

- **Repo-specific exclusions**: add a `.lycheeignore` at the repo root, one
  regular expression per line. Matching URLs are skipped.
- **GitHub rate limits**: set `GITHUB_TOKEN` in the environment that runs
  pre-commit (e.g. `env: GITHUB_TOKEN: ${{ github.token }}` on the CI lint
  step). lychee falls back to the API when a github.com repo link is rate
  limited, but that fallback only confirms the repo exists, so it cannot help
  links to a file inside a public repo.
- **GitHub file links**: `https://github.com/<owner>/<repo>/blob/<ref>/<path>`
  links are checked against `raw.githubusercontent.com`, which is not
  throttled like github.com pages and still returns 404 for a missing file.
- **Nix sandbox**: inside `nix flake check` there is no network, so only local
  file links are checked there.
- **Opting out**: pass `enableLinkCheck = false` to `mkCheck`.

### Shell scripts

`shellcheck-bash` finds scripts by content, so one without an extension (an s6
`with-contenv` script, say) is linted too. In the first two lines of each file
it looks for a `# shellcheck shell=bash` or `shell=sh` directive, then for a
shebang naming `bash` or `sh`. A file with neither is skipped, even if its name
ends in `.sh`: give a sourced library a directive so it is linted. A script
whose shebang is corrupt, with an invalid UTF-8 byte straight after `bash` or
`sh`, can be skipped too.

Earlier versions could silently skip a script, so updating this flake may
report problems in one you have not touched. Fix the script. If a finding is
wrong or deliberate, put `# shellcheck disable=SC<number>` above that line,
with a comment saying why. Exclude the file only if it is not yours to fix,
such as vendored code, and say so beside the exclude.

To leave files out, merge onto the bundle's hook:

```nix
extraHooks.shellcheck-bash =
  (precommit-base.lib.mkBaseCheck { inherit system; }).hooks.shellcheck-bash
  // {
    excludes = [ "^vendor/" ];
  };
```

Do not narrow it with `files` or `types`: scripts without an extension would
silently stop being linted.

On commit it lints only the changed files. Deleting or changing a file that
another script sources does not lint that other script again. Only a run over
every file does: `pre-commit run --all-files`, or a build of the check itself
(`nix flake check` without `--no-build`). Check that your CI has one, and that
it does not set `SKIP=shellcheck-bash`.

### Workflow linting

GitHub Actions workflows are checked with actionlint using a shared config
(a repo-local `.github/actionlint.yaml` is not read). Repos with self-hosted
runners declare their labels on `mkCheck`:

```nix
extraActionlintRunnerLabels = [ "my-self-hosted-label" ];
```

Example `.lycheeignore`:

```text
^https://ais\.feed\.sdrmap\.org
^http://influxdb:8086
```

Placeholder URLs that are not valid URLs at all (such as
`<http://dockerhost:port/>`) cannot be excluded; write them as inline code
instead of links.

---

## 📦 Usage (Consumer Repository)

Add the flake:

```nix
inputs.precommit-base.url = "github:FredSystems/pre-commit-checks";
inputs.nixpkgs.follows = "precommit-base";
```

Then define a check in your flake:

```nix
checks.pre-commit =
  precommit-base.lib.mkCheck {
    system = builtins.currentSystem;
    src = ./.;

    extraExcludes = [
      "^dist/"
      "^generated/"
    ];
  };
```

### Rust

`check_rust = true` adds `cargo-fmt`, `cargo-clippy` and `tombi` (TOML lint,
failing on warnings), plus `xtask-check` with `enableXtask`. It needs the
repository's own toolchain, the same one its dev shell and package build use,
so the hooks lint with exactly the compiler the project builds with:

`rust-bin` comes from `precommit.overlays.rust`, oxalica/rust-overlay at this
flake's pin, so Rust repos share one pin instead of each carrying a
rust-overlay input:

```nix
pkgs = import nixpkgs {
  inherit system;
  overlays = [ precommit-base.overlays.rust ];
};
rustToolchain = pkgs.rust-bin.fromRustupToolchainFile ./rust-toolchain.toml;

checks.pre-commit = precommit-base.lib.mkCheck {
  inherit system rustToolchain;
  src = ./.;
  check_rust = true;
};

devShells.default = pkgs.mkShell {
  packages = [ rustToolchain ] ++ self.checks.${system}.pre-commit.enabledPackages;
  inherit (self.checks.${system}.pre-commit) shellHook;
};
```

The toolchain must include the `clippy` and `rustfmt` components. pcc does not
choose a toolchain or hand one out, and adds no Rust to `enabledPackages`, so
only the repository's toolchain is ever on PATH. Note that rustup only reads
a file named `rust-toolchain.toml` (or `rust-toolchain`).

### JavaScript / TypeScript

`check_javascript = true` adds biome and, with `javascript.enableTsc`, tsc.
Both come from the repository's nixpkgs (it `follows` into this flake), so
they are already served by cache.nixos.org.

Give each tool one owner. biome is a pure linter: let nixpkgs own it, and have
npm scripts call the `biome` on PATH rather than carrying their own
`@biomejs/biome`, or the hook and `npm run lint` can disagree. tsc belongs to
the project (it type-checks against `node_modules` and usually builds it too),
so point the hook at the project's own:

```nix
javascript = {
  enableBiome = true;
  enableTsc = true;
  tsConfig = "./tsconfig.json";
  tscCommand = "acarshub-backend/node_modules/.bin/tsc"; # relative to the repo root
};
```

That hook then needs `node_modules`, so it runs in the dev shell after
`npm ci`; there, a missing `node_modules` fails the hook. The Nix sandbox
(`nix flake check`) never has `node_modules`, so the hook is skipped there with
a notice in the log. Without `tscCommand`, nixpkgs' TypeScript is used and runs
everywhere.

### Repo-local hooks

`extraHooks` adds hooks of your own, merged over the bundles' hooks. A hook
with the same name as a bundle hook replaces it whole; to change only part of
one, see [Changing a bundle hook](#changing-a-bundle-hook). Every entry must
set `enable`:

```nix
extraHooks = {
  my-check = {
    enable = true;
    entry = "./scripts/my-check.sh";
    pass_filenames = false;
  };
};
```

Text fixers (`trailing-whitespace`, `mixed-line-ending`, `end-of-file-fixer`)
run on text files only, so binaries need no excludes of their own.

Run it with:

```sh
nix flake check
```

### Changing a bundle hook

To change when a bundle hook runs, merge the fields to change onto the
bundle's own hook. `excludes` says "not for these files", and `files` says
which files the hook runs for:

```nix
checks.pre-commit =
  let
    rustHooks =
      (precommit-base.lib.mkRustCheck {
        inherit system rustToolchain;
        enableXtask = true;
        xtaskType = "pc";
      }).hooks;
  in
  precommit-base.lib.mkCheck {
    inherit system rustToolchain;
    src = ./.;
    check_rust = true;
    enableXtask = true;
    rust_options.xtaskCheck = "pc";

    extraHooks = {
      # Skip the whole-project check for commits that touch only these files.
      xtask-check = rustHooks.xtask-check // {
        excludes = [ "^Documents/" ];
      };
      # Also run clippy when the sqlx query data changes.
      cargo-clippy = rustHooks.cargo-clippy // {
        files = "(\\.rs$|^\\.sqlx/)";
      };
    };
  };
```

The other bundles' hooks come from `mkBaseCheck`, `mkDockerCheck`,
`mkPythonCheck` and `mkJavascriptCheck` in the same way.

On commit, a hook runs when at least one changed file passes the global
excludes and the hook's own `files`, `excludes` and `types`. Exclude only files
that nothing the hook runs can read: a test may read a Markdown file.

Deleted files do not count. A commit that only deletes files skips the hook
with or without `excludes`. Excluding files adds one more case: a commit that
deletes a source file and otherwise touches only excluded files, where the
edit to the now-excluded file used to trigger the hook.

So before adding `excludes`, name the CI job that still runs the same tool over
the whole project, and check that it really does. A `pre-commit run --all-files`
step with `SKIP=<that hook>` does not, and a job behind a path filter does only
if the filter sees deletions.

An `extraHooks` entry that does not set `enable` is an evaluation error.
git-hooks disables such a hook by default, so a partial entry like
`xtask-check.excludes = [ ... ]` would otherwise remove the hook silently. For
a conditional hook, set `enable` to the condition. `mkMerge`, `mkIf` or
`mkForce` around the whole of `extraHooks` is an error too, because it would
drop every bundle hook; use `//` and `lib.optionalAttrs` there.

The rest is not checked for you:

- **Repeat the bundle's arguments.** The merged hook is built from the
  arguments given to the bundle function (here `mkRustCheck`), not those given
  to `mkCheck`. Without `xtaskType`, `xtask-check` runs `cargo xtask ci`, which
  can be far heavier than `pc`. (Without `enableXtask = true` there is no hook
  to merge onto, which is an error.)
- **`//` replaces lists.** `prettier` already has `excludes`, which keep it off
  Markdown, so extend them: `excludes = baseHooks.prettier.excludes ++ [ "^gen/" ]`,
  with `baseHooks` from `mkBaseCheck`.
- **`enable = true` without the merge drops this flake's settings.** If
  git-hooks has a built-in hook of that name, the built-in runs instead:
  `hadolint` loses its config, patched package and wider file match, and
  `prettier` starts rewriting Markdown. This looks the same as a deliberate
  replacement, so it is not an error. With no such built-in, evaluation fails
  because `entry` has no value.
- **Module values are not inspected.** An entry that is a function, a path, or
  wrapped in `mkMerge`, `mkIf` or `mkForce` can still leave out `enable`
  unnoticed. So can `enable = lib.mkIf false true`.
- **`lib.mkRun` is not checked.** It takes the hook set as given, so a partial
  entry there still removes the hook silently.
- **Global excludes apply first.** `files` cannot bring back a file they
  match. With `check_rust` they include `^Cargo.lock$` and `^target/`, so a
  commit that changes only `Cargo.lock` runs no file-filtered hook.

### Binary cache

A few hook tools are built by this flake itself rather than taken as-is from
nixpkgs. Today that is hadolint, which carries patches. They are built from this
flake's own `nixpkgs-tools` input, which a consumer's `nixpkgs.follows` does not
override. So each one is a single derivation per revision of this flake, and
`.github/workflows/cache.yaml` pushes it to `fredsystems.cachix.org` on every
push to main.

Add the cache to a consumer's CI so it substitutes them instead of compiling
them on every run:

```yaml
- uses: cachix/install-nix-action@<pin> # v31
  with:
    extra_nix_config: |
      extra-substituters = https://fredsystems.cachix.org
      extra-trusted-public-keys = fredsystems.cachix.org-1:XeBBi2vhK7BV9Wez1VIJx2uSYNRsHdjGBQbjssp+/wk=
```

The same tools are exported as `packages.<system>.<name>` (for example
`precommit.packages.${system}.hadolint`) for use outside the hook suite.

### Hook tool: prek

Hooks run with [prek](https://github.com/j178/prek), with a `pre-commit`
command that runs prek, so `pre-commit run --all-files` still works. Every
consumer must use the same tool. Python pre-commit and prek cannot share a
hooks directory: each tool's install moves the other's hook to
`<hook>.legacy` and runs it too ("migration mode"), and the legacy hook then
refuses to run, so every commit fails.

So never call `git-hooks.lib.<system>.run` directly: git-hooks.nix then picks
its own default tool, which can change on any flake bump. Add repo-local hooks
with `mkCheck`'s `extraHooks` (above). For anything `mkCheck` cannot express,
`lib.mkRun` is the low-level entry point. It takes the same arguments as
git-hooks' `run`, plus `system`, minus `package`:

```nix
base = precommit.lib.mkBaseCheck { inherit system; };

run = precommit.lib.mkRun {
  inherit system;
  src = ./.;
  inherit (base) excludes;
  hooks = base.hooks // {
    my-local-hook = {
      enable = true;
      entry = "./scripts/my-check.sh";
    };
  };
};
```

Before installing, the shell hook from `mkRun` (and from `mkCheck`) deletes
what the tool switch left behind: any `.legacy` copy either tool generated,
and any Python pre-commit hook. prek's own hooks and hand-written hooks are
kept. A clone broken by the switch is repaired the next time its dev shell
loads, and a healthy one is not touched.

---

## 🧪 Development Shell (for this flake)

This repository provides its own development shell via:

```sh
nix develop
```

Includes tools such as:

- prek (also as `pre-commit`)
- deadnix
- statix
- nixfmt
- codespell
- markdownlint

---

## 🏗️ Architecture Overview

```bash
pre-commit-checks/
 ├── flake.nix
 └── README.md  ← you are here
```

### Exported API

| Attribute              | Description                                             |
| ---------------------- | ------------------------------------------------------- |
| `lib.mkCheck`          | Main function for generating per‑repo pre-commit checks |
| `lib.mkRun`            | git-hooks' `run` with the hook tool pinned; for extra hooks |
| `overlays.rust`        | rust-overlay at this flake's pin, for building `rustToolchain` |

---

## 📄 License

MIT License unless otherwise stated.

---

## 🤝 Contributing

Issues and PRs are welcome!
If you want additional hook bundles (Rust, Python, Go), open an issue.

---

## 💬 Support

Ping me anytime—happy to help you wire this into your repos!
