{
  pkgs,
  extraExcludes ? [ ],
  enableLinkCheck ? true,
  extraActionlintRunnerLabels ? [ ],
}:

let
  # Every file in the repo reaches this wrapper, because a script need not have
  # an extension (s6 `with-contenv` scripts mostly do not). So detection uses
  # bash built-ins only: a process per file costs seconds of CPU on a run over
  # all files. The regexes avoid `\b` and `\s`: those are GNU extensions, and
  # bash uses the platform's regex library, which on macOS is not GNU's.
  # The `shellcheck-selection` check covers which files are selected.
  shellcheckWrapper = pkgs.writeShellApplication {
    name = "shellcheck-wrapper";
    runtimeInputs = [ pkgs.shellcheck ];
    text = ''
      set -euo pipefail

      bash_files=()
      sh_files=()

      bash_directive='^[[:space:]]*#[[:space:]]*shellcheck[[:space:]]+shell=bash'
      sh_directive='^[[:space:]]*#[[:space:]]*shellcheck[[:space:]]+shell=sh'
      # The shell's name as a whole word anywhere in the shebang, so `env`,
      # `busybox` and `with-contenv` forms match as well as a direct path.
      bash_shebang='^#!(.*[^[:alnum:]_])?bash([^[:alnum:]_]|$)'
      sh_shebang='^#!(.*[^[:alnum:]_])?sh([^[:alnum:]_]|$)'

      for f in "$@"; do
        [ -f "$f" ] || continue

        # A name starting with a dash would be taken as an option.
        [[ $f != -* ]] || f="./$f"

        # Read first 2 lines only (shebang + shellcheck directive). `read`
        # fails on a missing final newline but still sets the variable, and
        # an unreadable file leaves both empty.
        line1=
        line2=
        { IFS= read -r line1; IFS= read -r line2; } 2>/dev/null <"$f" || true

        # An explicit shellcheck directive wins over the shebang.
        if [[ $line1 =~ $bash_directive || $line2 =~ $bash_directive ]]; then
          bash_files+=("$f")
        elif [[ $line1 =~ $sh_directive || $line2 =~ $sh_directive ]]; then
          sh_files+=("$f")
        elif [[ $line1 =~ $bash_shebang || $line2 =~ $bash_shebang ]]; then
          bash_files+=("$f")
        elif [[ $line1 =~ $sh_shebang || $line2 =~ $sh_shebang ]]; then
          sh_files+=("$f")
        fi
      done

      # Run shellcheck per shell type
      if [ "''${#bash_files[@]}" -gt 0 ]; then
        shellcheck \
          --shell=bash \
          --external-sources \
          "''${bash_files[@]}"
      fi

      if [ "''${#sh_files[@]}" -gt 0 ]; then
        shellcheck \
          --shell=sh \
          --external-sources \
          "''${sh_files[@]}"
      fi
    '';
  };

  baseExcludes = [
    "^.*\\.png$"
    "^.*\\.jpg$"
  ];

  markdownlintConfig = pkgs.writeTextFile {
    name = "config.markdownlint.yaml";
    text = ''
      default: true
      MD013: false
      MD033: false
      # MD060 ("table-column-style") only recognizes three fixed padding
      # conventions (aligned/compact/tight) and *always* enforces one of
      # them, even with `style: any` (the default) -- it just reports
      # whichever style is the closest match. There is no config value that
      # means "don't check table width at all", so the rule must be
      # disabled outright to allow ragged/hand-edited table widths.
      MD060: false
    '';
  };

  # actionlint's built-in runner label list lags GitHub's hosted runners
  # (v1.7.12 does not know ubuntu-26.04), so newer hosted labels are
  # declared here as if they were self-hosted. Repos add the labels of
  # their own self-hosted runners via extraActionlintRunnerLabels, because
  # a repo-local .github/actionlint.yaml is not read (see the hook below).
  actionlintRunnerLabels = [
    "ubuntu-26.04"
    "ubuntu-26.04-arm"
  ]
  ++ extraActionlintRunnerLabels;

  actionlintConfig = pkgs.writeTextFile {
    name = "actionlint.yaml";
    text = ''
      self-hosted-runner:
        labels:
      ${pkgs.lib.concatMapStrings (l: "    - ${builtins.toJSON l}\n") actionlintRunnerLabels}
      # `uses: $/<path>` (self-repository reference at the running commit,
      # Actions runner >= 2.336) is valid but unknown to actionlint 1.7.12.
      paths:
        .github/workflows/**/*.{yml,yaml}:
          ignore:
            - 'specifying action "\$/[^"]*" in invalid format because ref is missing'
    '';
  };

  # Shared lychee defaults. Repos add their own URL exclusions in a
  # `.lycheeignore` at the repo root (one regex per line), which lychee
  # reads from the working directory on its own.
  lycheeConfig = pkgs.writeTextFile {
    name = "lychee.toml";
    text = ''
      no_progress = true
      max_retries = 3
      retry_wait_time = 2
      timeout = 20
      max_concurrency = 16
      host_concurrency = 4

      # 403 and 429 mean the host answered but refused a bot or rate
      # limited us; neither means the link is dead.
      accept = ["200..=206", "403", "429"]

      # A timeout (after retries) says the host or our network was slow, not
      # that the link is dead; dead links fail with DNS, connection or HTTP
      # errors, which still fail the check. Failing on timeouts makes the
      # hook flaky (e.g. www.gnu.org stalls from some networks).
      accept_timeouts = true

      user_agent = "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/605.1.15 (KHTML, like Gecko) Version/16.2 Safari/605.1.15"
      header = { "accept" = "text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", "accept-language" = "en-US,en;q=0.9" }

      # github.com blob pages are throttled (429/503) for automated clients,
      # persistently enough from shared CI IPs that retries do not help, and
      # GITHUB_TOKEN does not cover them: lychee's API fallback only checks
      # that a public repo exists, never a path inside it. The raw CDN serves
      # the same file and returns a real 404 when it is gone. lychee already
      # does this rewrite itself for blob links with a #fragment or #L line.
      remap = [
        '^https://github\.com/([^/]+)/([^/]+)/blob/(.+)$ https://raw.githubusercontent.com/$1/$2/$3',
      ]

      exclude_all_private = true

      exclude = [
        # Single-label hostnames (dockerhost, myip, compose service
        # names, ...) are placeholders, never public URLs.
        '^https?://[^./:@]+(:[^/]*)?([/?#]|$)',
        '^https?://([^/]+\.)?(mysite|mydomain)\.',
        'YOUR[-_]?[A-Z]+',
      ]
    '';
  };

  # The Nix sandbox has no network, so only local file links are checked
  # there. A Nix build is detected either by PRE_COMMIT_CHECKS_OFFLINE
  # (set by mkCheck) or by NIX_BUILD_TOP without IN_NIX_SHELL: builds set
  # the former only, while `nix develop` / `nix-shell` set both. The second
  # form covers repos that call git-hooks' `run` themselves instead of
  # mkCheck (to add repo-local hooks). The sandbox also points
  # SSL_CERT_FILE at a missing file, and lychee refuses to start without a
  # CA bundle even when offline. GITHUB_TOKEN, when set, is picked up by
  # lychee to avoid github.com rate limiting.
  lycheeWrapper = pkgs.writeShellApplication {
    name = "lychee-wrapper";
    runtimeInputs = [ pkgs.lychee ];
    text = ''
      args=(--config "${lycheeConfig}")
      if [ -n "''${PRE_COMMIT_CHECKS_OFFLINE:-}" ] ||
        { [ -n "''${NIX_BUILD_TOP:-}" ] && [ -z "''${IN_NIX_SHELL:-}" ]; }; then
        args+=(--offline)
        export SSL_CERT_FILE="${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt"
        echo "lychee: running inside a Nix build sandbox (no network)." >&2
        echo "lychee: only local file links are checked; remote links are NOT checked." >&2
      fi
      exec lychee "''${args[@]}" -- "$@"
    '';
  };

  excludes = baseExcludes ++ extraExcludes;

  hooks = {
    check-yaml.enable = true;
    end-of-file-fixer.enable = true;

    # Text files only, as end-of-file-fixer (a git-hooks built-in) already
    # is. Without `types`, git-hooks defaults to every file, so these
    # "fixed" fonts, archives and other binaries, and repos excluded them
    # one extension at a time.
    trailing-whitespace = {
      enable = true;
      entry = "${pkgs.python3Packages.pre-commit-hooks}/bin/trailing-whitespace-fixer";
      types = [ "text" ];
    };

    mixed-line-ending = {
      enable = true;
      entry = "${pkgs.python3Packages.pre-commit-hooks}/bin/mixed-line-ending";
      args = [ "--fix=auto" ];
      types = [ "text" ];
    };

    check-executables-have-shebangs.enable = true;
    check-shebang-scripts-are-executable.enable = true;
    check-added-large-files = {
      enable = true;
      args = [ "--maxkb=600" ];
    };
    check-symlinks.enable = true;
    detect-private-key = {
      enable = true;
      entry = "${pkgs.python3Packages.pre-commit-hooks}/bin/detect-private-key";
    };

    check-case-conflict = {
      enable = true;
      entry = "${pkgs.python3Packages.pre-commit-hooks}/bin/check-case-conflict";
    };

    check-merge-conflict = {
      enable = true;
      entry = "${pkgs.python3Packages.pre-commit-hooks}/bin/check-merge-conflict";
    };

    forbid-new-submodules = {
      enable = true;
      entry = "${pkgs.python3Packages.pre-commit-hooks}/bin/forbid-new-submodules";
    };

    check-json = {
      enable = true;
      entry = "${pkgs.python3Packages.pre-commit-hooks}/bin/check-json";
      files = "\\.json$";
    };

    no-commit-to-branch.enable = true;

    nixfmt.enable = true;
    shellcheck.enable = false;

    shellcheck-bash = {
      enable = true;

      entry = "${shellcheckWrapper}/bin/shellcheck-wrapper";

      # Let wrapper decide; we only need filenames
      types = [ "file" ];
      files = ".*";
      pass_filenames = true;
    };

    prettier = {
      enable = true;
      # Prettier has no config option to leave table formatting alone (it's
      # a long-standing, still-open upstream feature request) -- it always
      # re-pads GFM tables to its "aligned" style on `--write`, silently
      # rewriting files. In a CI-only setup (no local pre-commit hook)
      # contributors don't see that diff except by reading CI logs, so it
      # looks like an opaque failure for something markdownlint (MD060,
      # disabled above) no longer cares about.
      #
      # Markdown is excluded here entirely rather than just tables: the
      # `markdownlint` hook below is check-only (no `--fix`) and already
      # enforces the same style concerns (emphasis style, bullet markers,
      # blank lines, ...) via `default: true`, surfacing them as a named,
      # actionable rule failure instead of a silent rewrite.
      excludes = [ "\\.mdx?$" ];
    };
    check-toml.enable = true;
    check-vcs-permalinks.enable = true;

    markdownlint = {
      enable = true;
      entry = "${pkgs.markdownlint-cli2}/bin/markdownlint-cli2";
      files = "\\.(md|mdx)$";

      args = [
        "--config"
        "${markdownlintConfig}"
        "--no-glob"
      ];
    };

    lychee = {
      enable = enableLinkCheck;
      entry = "${lycheeWrapper}/bin/lychee-wrapper";
      files = "\\.(md|mdx)$";
      pass_filenames = true;
      # One lychee process at a time, so the per-host limits in
      # lycheeConfig are not multiplied by pre-commit's parallel batches.
      require_serial = true;
      # Show the summary on success too, so a run that skipped remote links
      # (Nix sandbox) is visible rather than a silent "Passed".
      verbose = true;
    };

    deadnix = {
      enable = true;
      entry = "${pkgs.deadnix}/bin/deadnix";
      args = [ "--fail" ];
      files = "\\.nix$";
    };

    statix = {
      enable = true;
      entry = "${pkgs.statix}/bin/statix";
      args = [ "check" ];
      files = "\\.nix$";
    };

    codespell = {
      enable = true;
      entry = "${pkgs.codespell}/bin/codespell";
      args = [ "--ignore-words=.dictionary.txt" ];
      files = "\\.(c|cpp|rs|py|sh|txt|md|toml|yaml|yml)$";
    };

    check-github-actions = {
      enable = true;
      entry = "${pkgs.check-jsonschema}/bin/check-jsonschema";
      args = [
        "--builtin-schema"
        "github-actions"
      ];
      files = "^\\.github/actions/.*\\.ya?ml$";
      pass_filenames = true;
    };

    check-github-workflows = {
      enable = true;
      entry = "${pkgs.check-jsonschema}/bin/check-jsonschema";
      args = [
        "--builtin-schema"
        "github-workflows"
      ];
      files = "^\\.github/workflows/.*\\.ya?ml$";
      pass_filenames = true;
    };

    # Semantic lint for workflows, beyond check-github-workflows' schema
    # validation: expression and context typos, unknown runner labels, and
    # shellcheck on every `run:` block (the nixpkgs actionlint is wrapped
    # with shellcheck). The shared config above is passed explicitly, which
    # means a repo-local .github/actionlint.yaml is NOT read; repos declare
    # their self-hosted runner labels with extraActionlintRunnerLabels.
    actionlint = {
      enable = true;
      entry = "${pkgs.actionlint}/bin/actionlint";
      args = [
        "-config-file"
        "${actionlintConfig}"
      ];
      files = "^\\.github/workflows/.*\\.ya?ml$";
      pass_filenames = true;
    };
  };
in

{
  inherit hooks excludes;

  # The link checker on its own (shared config, same offline handling), for
  # CI that runs hooks in the Nix sandbox but must check links online.
  linkCheck = lycheeWrapper;

  passthru = {
    devPackages = [ ];
  };
}
