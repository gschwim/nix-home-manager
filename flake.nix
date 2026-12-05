{
  description = "Home Manager configuration.";

  inputs = {
    # Stable 25.11 for Linux (and any future non-Intel-darwin systems)
    nixpkgs-25-11.url = "github:NixOS/nixpkgs/nixos-25.11";

    # Final supported release for x86_64-darwin (Intel Macs).
    # 26.05 is the last nixpkgs release with x86_64-darwin support.
    nixpkgs-26-05-darwin.url = "github:NixOS/nixpkgs/nixpkgs-26.05-darwin";

    home-manager-25-11 = {
      url = "github:nix-community/home-manager/release-25.11";
      inputs.nixpkgs.follows = "nixpkgs-25-11";
    };

    # Home Manager release branch matching the pinned 26.05-darwin nixpkgs
    home-manager-26-05 = {
      url = "github:nix-community/home-manager/release-26.05";
      inputs.nixpkgs.follows = "nixpkgs-26-05-darwin";
    };

    # User's Neovim configuration (Kickstart-based with custom plugins)
    dotfiles-nvim = {
      url = "github:gschwim/dotfiles.nvim";
      flake = false;
    };

    # Official xAI Grok Build CLI (TUI coding agent) - maintained binary wrapper
    llm-agents.url = "github:numtide/llm-agents.nix";
  };

  outputs = { self, nixpkgs-25-11, nixpkgs-26-05-darwin, home-manager-25-11, home-manager-26-05, dotfiles-nvim, llm-agents, ... }@inputs:
    let
      # The hmctl script content.
      # This is inlined as a plain string so that `builtins.readFile ./bin/hmctl`
      # (and the associated flake source-tree snapshot problems) are never involved
      # when evaluating homeConfigurations, packages, or the activation data.
      #
      # Why: Home Manager's checkFilesChanged + darwin/fonts onChange etc. can
      # materialize additional `*-source` trees of the config while building
      # the home-manager-generation drv. Any relative path read at flake eval
      # time for a file that isn't committed can produce the exact error the
      # user was seeing:
      #   "opening file '/nix/store/...-source/bin/homectl': No such file or directory"
      #
      # bin/hmctl on disk remains the convenient copy for direct execution
      # (`./bin/hmctl info`, testing logic changes quickly, etc.). When you
      # modify the behavior, keep the string here and the file in bin/ in sync.
      hmctlScript = ''
        #!/usr/bin/env bash
        # hmctl - NixOS/Darwin-aware Home Manager deployment helper
        # See plan.md for design. Uses NIX_HOME_MANAGER_CONFIGS_DIR and /etc/nixos-host-info (when present).
        #
        # This is the direct-execution / development copy.
        # The version that ends up in PATH (via home.packages) and via `nix run .#hmctl`
        # is inlined as a string literal inside flake.nix (hmctlScript). This completely
        # avoids any flake source-tree / builtins.readFile dependency on this file, which
        # was the source of the "opening file ...-source/bin/homectl" errors during
        # home-manager-generation / checkFilesChanged / darwin fonts activation.
        #
        # When changing behavior, update both for convenience (direct runs here, packaged
        # version from the inlined string after the next switch).
        set -euo pipefail

        print_usage() {
          cat <<'EOF'
        Usage: hmctl [--fallback] [--target NAME] {switch|info|generations|target|pull} [args...]

          switch [...]   Deploy the detected homeConfiguration
                         (remaining args are passed to home-manager switch)
          info           Show detected flake dir, target, host hints, last switched
          generations    List generations (wraps home-manager generations)
          target         Print just the detected target (or error + list)
          pull           git pull origin master in the nix-home-manager repo (NIX_HOME_MANAGER_CONFIGS_DIR)

          --target NAME  Use this homeConfiguration. Unknown names fail; they are not guessed past.
          --fallback     Opt in when detection finds nothing. Headless Linux then selects
                         linux-x86 and prints a warning. HMCTL_FALLBACK=1 is the same switch.
                         HOMECTL_FALLBACK is accepted and prints a deprecation warning.
                         Does not override a target that already resolved.

        Detection uses /etc/nixos-host-info (if present) + hostname + uname, in order:
          1. --target
          2. FLAKE_TARGET, only when it also names a homeConfiguration
             (nixctl uses FLAKE_TARGET as the NixOS attr; pleiades matches both)
          3. exact hostname match
          4. Darwin → osx-intel (darwin-intel is explicit-only)
          5. graphical desktop_environment → linux-x86-desktop
          6. role=server → linux-x86
        No match fails the switch. That is a missing host declaration, not a guess:
        declare my.host.role in nixos-configs, pass --target, or pass --fallback.
        linux-x86-docker is explicit-only.
        EOF
        }

        FLAKE_DIR="''${NIX_HOME_MANAGER_CONFIGS_DIR:-$HOME/src/nix-home-manager}"

        if [[ ! -d "$FLAKE_DIR" || ! -f "$FLAKE_DIR/flake.nix" ]]; then
          echo "hmctl: cannot find home-manager flake dir at $FLAKE_DIR (set NIX_HOME_MANAGER_CONFIGS_DIR)" >&2
          exit 1
        fi

        # Parse host info file if present (KEY=VALUE lines). Allow override via
        # HOST_INFO_FILE for testing/advanced use; defaults to the /etc location
        # produced by nixos-configs (or equivalent on standalone Darwin).
        HOST_INFO_FILE="''${HOST_INFO_FILE:-/etc/nixos-host-info}"
        hostname=""
        desktop_environment="none"
        role=""
        flake_target=""
        if [[ -f "$HOST_INFO_FILE" ]]; then
          while IFS='=' read -r key value || [[ -n "$key" ]]; do
            key="''${key// /}"
            key="''${key,,}"  # lowercase for case-insensitive matching (nixos-configs side often uses UPPER_SNAKE_CASE)
            value="''${value// /}"
            value="''${value//\"/}"  # strip quotes if any
            case "$key" in
              hostname) hostname="$value" ;;
              desktop_environment|desktopenvironment) desktop_environment="$value" ;;
              role) role="$value" ;;
              flake_target|flaketarget) flake_target="$value" ;;
            esac
          done < "$HOST_INFO_FILE"
        fi

        # Fallback hostname
        if [[ -z "$hostname" ]]; then
          hostname="$(hostname -s 2>/dev/null || echo unknown)"
        fi

        is_darwin=false
        if [[ "$(uname -s)" == "Darwin" ]]; then
          is_darwin=true
        fi

        has_target() {
          local t="$1"
          nix eval --json "$FLAKE_DIR#homeConfigurations" \
            --apply "attrs: builtins.hasAttr \"$t\" attrs" \
            --no-update-lock-file 2>/dev/null | grep -qx true
        }

        list_targets() {
          nix eval --json "$FLAKE_DIR#homeConfigurations" \
            --apply 'builtins.attrNames' \
            --no-update-lock-file 2>/dev/null | tr -d '[]"' | tr ',' '\n' | sed 's/ //g' | sort
        }

        # Flags may appear before or after the subcommand. They are hmctl's, not
        # home-manager's. `--` keeps the rest for the subcommand.
        use_fallback=false
        case "''${HMCTL_FALLBACK:-}" in
          1|true|TRUE|yes|YES) use_fallback=true ;;
        esac
        # HOMECTL_FALLBACK is the previous name. Honor it, but say so.
        if [[ -n "''${HOMECTL_FALLBACK:-}" ]]; then
          echo "hmctl: warning: HOMECTL_FALLBACK is deprecated; use HMCTL_FALLBACK" >&2
          if [[ "$use_fallback" == false ]]; then
            case "''${HOMECTL_FALLBACK}" in
              1|true|TRUE|yes|YES) use_fallback=true ;;
            esac
          fi
        fi
        explicit_target=""
        positional=()
        while [[ $# -gt 0 ]]; do
          case "$1" in
            --fallback)
              use_fallback=true
              shift
              ;;
            --target)
              if [[ $# -lt 2 || -z "''${2:-}" ]]; then
                echo "hmctl: --target needs a homeConfiguration name" >&2
                exit 1
              fi
              explicit_target="$2"
              shift 2
              ;;
            --target=*)
              explicit_target="''${1#*=}"
              if [[ -z "$explicit_target" ]]; then
                echo "hmctl: --target needs a homeConfiguration name" >&2
                exit 1
              fi
              shift
              ;;
            --)
              shift
              positional+=("$@")
              break
              ;;
            *)
              positional+=("$1")
              shift
              ;;
          esac
        done
        if (( ''${#positional[@]} )); then
          set -- "''${positional[@]}"
        else
          set --
        fi

        target=""
        used_fallback=false
        explicit_miss=false

        # --target wins. FLAKE_TARGET is the NixOS flake attr for nixctl and is
        # only accepted here when it also names a homeConfiguration (pleiades).
        # role=server is the declared headless mapping. An unset role is not guessed.
        if [[ -n "$explicit_target" ]]; then
          if has_target "$explicit_target"; then
            target="$explicit_target"
          else
            explicit_miss=true
          fi
        elif [[ -n "$flake_target" ]] && has_target "$flake_target"; then
          target="$flake_target"
        elif has_target "$hostname"; then
          target="$hostname"
        elif $is_darwin; then
          # On darwin we default to osx-intel (the profile that pulls in desktop
          # apps via targets/osx.nix: obsidian, signal-desktop, vscodium, wezterm,
          # etc.). CLI-only macs are extremely rare ("who has a CLI-only mac??"),
          # so darwin-intel (the bare modules=[]) is now considered legacy/minimal.
          # If you really need the minimal one, use an explicit hostname match
          # in homeConfigurations or set FLAKE_TARGET=darwin-intel in
          # /etc/nixos-host-info. Hostname match above always takes precedence.
          target="osx-intel"
          # (We no longer look at desktop_environment for the darwin decision
          # during auto-detection; it was only there to choose between the two
          # and we're deprecating the minimal path for typical laptops.)
        elif [[ "$desktop_environment" != "none" ]]; then
          target="linux-x86-desktop"
        elif [[ "$role" == "server" ]]; then
          target="linux-x86"
        elif [[ "$use_fallback" == true && "$explicit_miss" == false && "$(uname -s)" == "Linux" ]]; then
          # Opt-in only. Headless Linux (no desktop, role unset) selects the CLI
          # profile. linux-x86-docker stays explicit-only.
          target="linux-x86"
          used_fallback=true
        fi

        explain_unresolved() {
          if [[ "$explicit_miss" == true ]]; then
            echo "hmctl: --target '$explicit_target' is not a homeConfiguration." >&2
          elif [[ ! -f "$HOST_INFO_FILE" ]]; then
            echo "hmctl: $HOST_INFO_FILE is missing, so ROLE is unset." >&2
            echo "hmctl: an unresolved target means this host did not declare how it is used." >&2
          elif [[ -z "$role" ]]; then
            echo "hmctl: $HOST_INFO_FILE has no ROLE." >&2
            echo "hmctl: an unresolved target means this host did not declare how it is used." >&2
          else
            echo "hmctl: role='$role' is set, but it did not select a homeConfiguration." >&2
          fi
          echo "Fix:" >&2
          echo "  - declare my.host.role in nixos-configs (server for a headless host), rebuild, and re-run" >&2
          echo "  - or pass an explicit target:  hmctl switch --target linux-x86" >&2
          echo "  - or opt into the headless default for this run only:  hmctl switch --fallback" >&2
          echo "    (HMCTL_FALLBACK=1 is the same switch; HOMECTL_FALLBACK still works, with a warning)" >&2
        }

        print_no_target() {
          echo "hmctl: no matching home-manager target found" >&2
          echo "  hostname=$hostname" >&2
          echo "  flake_target=''${flake_target:-}" >&2
          echo "  desktop_environment=$desktop_environment" >&2
          echo "  role=''${role:-}" >&2
          echo "  os=$(uname -s)" >&2
          echo "  flake=$FLAKE_DIR" >&2
          explain_unresolved
          echo "Available targets:" >&2
          list_targets >&2
          exit 1
        }

        warn_fallback() {
          echo "hmctl: warning: no resolvable target; --fallback selected '$target'" >&2
          if [[ ! -f "$HOST_INFO_FILE" ]]; then
            echo "hmctl: warning: $HOST_INFO_FILE is missing (no ROLE). Declare my.host.role in nixos-configs." >&2
          elif [[ -z "$role" ]]; then
            echo "hmctl: warning: $HOST_INFO_FILE has no ROLE. Declare my.host.role in nixos-configs." >&2
          fi
        }

        # State for "current implemented"
        STATE_DIR="''${XDG_STATE_HOME:-$HOME/.local/state}/hmctl"
        STATE_TARGET="$STATE_DIR/last-target"

        if [[ $# -eq 0 ]]; then
          print_usage
          exit 0
        fi

        cmd="$1"
        shift

        case "$cmd" in
          switch)
            if [[ -z "$target" ]]; then
              print_no_target
            fi
            if [[ "$used_fallback" == true ]]; then
              warn_fallback
            fi
            echo "hmctl: using target '$target'"
            mkdir -p "$STATE_DIR"
            echo "$target" > "$STATE_TARGET"
            exec home-manager switch --flake "$FLAKE_DIR#$target" "$@"
            ;;
          info)
            if [[ "$used_fallback" == true ]]; then
              warn_fallback
            fi
            echo "flake_dir: $FLAKE_DIR"
            echo "detected_target: ''${target:-<none>}"
            echo "hostname: $hostname"
            echo "flake_target: ''${flake_target:-}"
            echo "desktop_environment: $desktop_environment"
            echo "role: ''${role:-}"
            echo "os: $(uname -s)"
            echo "fallback: $used_fallback"
            if [[ -z "$target" ]]; then
              explain_unresolved
            fi
            if [[ -f "$HOST_INFO_FILE" ]]; then
              echo "host_info:"
              cat "$HOST_INFO_FILE"
            else
              echo "host_info: missing ($HOST_INFO_FILE)"
            fi
            if [[ -f "$STATE_TARGET" ]]; then
              echo "last_switched_target: $(cat "$STATE_TARGET")"
            fi
            ;;
          generations)
            exec home-manager generations "$@"
            ;;
          target)
            if [[ -z "$target" ]]; then
              print_no_target
            fi
            if [[ "$used_fallback" == true ]]; then
              warn_fallback
            fi
            echo "$target"
            ;;
          pull)
            echo "hmctl: git pull origin master in $FLAKE_DIR"
            (cd "$FLAKE_DIR" && git pull origin master "$@")
            ;;
          *)
            echo "hmctl: unknown command '$cmd'" >&2
            print_usage >&2
            exit 1
            ;;
        esac

      '';

      # hmctl packages (defined early so we can pass to home configs for PATH installation)
      hmctlFor = system:
        let
          p = if system == "x86_64-linux"
              then import nixpkgs-25-11 { inherit system; config.allowUnfree = true; }
              else import nixpkgs-26-05-darwin { inherit system; config.allowUnfree = true; };
        in
          p.writeShellScriptBin "hmctl" hmctlScript;

      # Deprecated `nix run .#homectl` only. Not a package, so it is not
      # installed onto PATH (systemd-homed already owns that name).
      hmctlAliasFor = system:
        let
          p = if system == "x86_64-linux"
              then import nixpkgs-25-11 { inherit system; config.allowUnfree = true; }
              else import nixpkgs-26-05-darwin { inherit system; config.allowUnfree = true; };
          hmctl = hmctlFor system;
        in
          p.writeShellScript "homectl" ''
            echo "homectl: deprecated; use hmctl (systemd-homed owns homectl on NixOS)" >&2
            exec ${hmctl}/bin/hmctl "$@"
          '';

      mkHome = { nixpkgs', home-manager', system, username, modules ? [], enablePersonal ? true }:
        home-manager'.lib.homeManagerConfiguration {
          pkgs = import nixpkgs' {
            inherit system;
            # Allow unfree packages (e.g. Dropbox, some fonts, etc.).
            # This makes standalone `home-manager switch --flake` work
            # without needing NIXPKGS_ALLOW_UNFREE=1 --impure every time.
            config = {
              allowUnfree = true;
              # Allow packages marked broken in the final x86_64-darwin nixpkgs
              # snapshot (e.g. arrow-cpp transitive dep pulled by pyproj/scipy/xarray
              # etc. when including modern scientific stacks like MetPy + Siphon in
              # the daily global Python).
              allowBroken = true;
            };
          };
          extraSpecialArgs = {
            inherit username;
            inherit dotfiles-nvim;
            inherit llm-agents;
            hmctl = hmctlFor system;
            inherit enablePersonal;
          };
          modules = modules ++ [
            ./home.nix
          ];
        };
    in {
      # Project devShells (Poetry-first, Rust, etc.).
      # Defined in devshells/ (one file per shell + thin composer) per the approved plan.
      # Daily global Python lives in the CLI Home Manager profile, not here.
      devShells = import ./devshells {
        inherit nixpkgs-25-11 nixpkgs-26-05-darwin;
      };

      homeConfigurations = {
        # Linux pinned to 25.11 stable (no unstable)
        linux-x86 = mkHome {
          nixpkgs' = nixpkgs-25-11;
          home-manager' = home-manager-25-11;
          system = "x86_64-linux";
          username = "schwim";
          modules = [
            ./targets/linux.nix
          ];
        };

        # Docker / portable CLI-only variant (used by ~/src/gshell sister repo).
        # enablePersonal=false excludes the maintainer update timers/Starship bits.
        # username "nixuser" + /home/nixuser; the real homedir is bind-mounted from host at runtime.
        linux-x86-docker = mkHome {
          nixpkgs' = nixpkgs-25-11;
          home-manager' = home-manager-25-11;
          system = "x86_64-linux";
          username = "nixuser";
          enablePersonal = false;
          modules = [
            ./targets/linux.nix
          ];
        };

        # Linux with desktop/GUI apps (use this when you have GNOME, KDE, etc.)
        linux-x86-desktop = mkHome {
          nixpkgs' = nixpkgs-25-11;
          home-manager' = home-manager-25-11;
          system = "x86_64-linux";
          username = "schwim";
          modules = [
            ./targets/linux-desktop.nix
          ];
        };

        # Real machine: pleiades (imports linux-desktop target + host-specific overrides)
        pleiades = mkHome {
          nixpkgs' = nixpkgs-25-11;
          home-manager' = home-manager-25-11;
          system = "x86_64-linux";
          username = "schwim";
          modules = [
            ./hosts/pleiades.nix
          ];
        };

        # Intel macOS pinned to last supported release (26.05)
        # NOTE: darwin-intel is the bare/minimal profile (modules = []).
        # It is now considered legacy. Typical mac laptops should use osx-intel
        # (which imports targets/osx.nix and therefore gets desktop apps like
        # obsidian, signal-desktop, vscodium, etc.).
        # darwin-intel is kept only for explicit use via hostname match or
        # FLAKE_TARGET=darwin-intel. CLI-only macs are rare.
        darwin-intel = mkHome {
          nixpkgs' = nixpkgs-26-05-darwin;
          home-manager' = home-manager-26-05;
          system = "x86_64-darwin";
          username = "schwim";
          modules = [];
        };

        osx-intel = mkHome {
          nixpkgs' = nixpkgs-26-05-darwin;
          home-manager' = home-manager-26-05;
          system = "x86_64-darwin";
          username = "schwim";
          modules = [
            ./targets/osx.nix
          ];
        };
      };

      # hmctl - the deployment helper (switch/info/generations + auto target selection from /etc/nixos-host-info + hostname)
      # Exposed so `nix run .#hmctl switch` (or from remote) works, and installable into profile for PATH.
      # `nix run .#homectl` is a deprecated alias app (warning, then exec hmctl). It is not a package.
      # The script body is inlined above (hmctlScript) precisely so that no
      # `builtins.readFile ./bin/...` or source path from the flake root ever
      # participates in home-manager-generation / activation data evaluation.
      packages = {
        x86_64-linux.hmctl = hmctlFor "x86_64-linux";
        x86_64-darwin.hmctl = hmctlFor "x86_64-darwin";

        # Portable CLI docker image (headless profile parity for gshell portable shell).
        # The sister repo ~/src/gshell (starts on its own master) provides the Dockerfile,
        # publish workflow, and examples. It pins this flake and builds from the attr.
        # The container's /home/nixuser is bind-mounted from the host at `docker run` time.
        # Build here: nix build .#nix-home-cli-image ; docker load < result
        x86_64-linux.nix-home-cli-image =
          let
            pkgs = import nixpkgs-25-11 {
              system = "x86_64-linux";
              config = { allowUnfree = true; allowBroken = true; };
            };
            dockerHome = mkHome {
              nixpkgs' = nixpkgs-25-11;
              home-manager' = home-manager-25-11;
              system = "x86_64-linux";
              username = "nixuser";
              enablePersonal = false;
              modules = [ ./targets/linux.nix ];
            };

            # Small entrypoint that auto-activates the baked-in home-manager profile
            # the first time the container is started against a fresh/empty volume.
            gshellEntrypoint = pkgs.writeShellScriptBin "gshell-entrypoint" ''
              set -euo pipefail

              if [ ! -e "$HOME/.nix-profile" ]; then
                echo "[gshell] First run with empty home - activating profile..."
                "${dockerHome.activationPackage}/activate" || true
              fi

              exec ${pkgs.zsh}/bin/zsh "$@"
            '';
          in
          pkgs.dockerTools.buildLayeredImage {
            name = "gshell";
            tag = "latest";
            contents = [
              pkgs.bashInteractive
              pkgs.coreutils
              # Provide a working sh for any scripts.
              (pkgs.runCommand "bin-sh" {} ''
                mkdir -p $out/bin
                ln -s ${pkgs.bashInteractive}/bin/bash $out/bin/sh
              '')
              # The entrypoint wrapper (symlinked into /bin in extraCommands).
              gshellEntrypoint
              # The full home-manager activation + profile for this CLI-only config.
              # Brings zsh + starship + tmux + nvim (with baked dotfiles.nvim) + all
              # home.packages (global python+poetry+metpy etc., network tools, hmctl, etc.).
              dockerHome.activationPackage
            ];

            # We must create the "nixuser" account that the image declares via
            # `config.User = "nixuser"`. dockerTools does not do this automatically.
            # Without /etc/passwd + /etc/group entries Docker will refuse to start:
            #   "unable to find user nixuser: no matching entries in passwd file"
            extraCommands = ''
              # Skeleton dirs. Real state comes from the host bind-mount of /home/nixuser
              # (e.g. -v $HOME/.local/gshell-home:/home/nixuser).
              mkdir -p etc home/nixuser/.local/{bin,state} bin
              mkdir -p home/nixuser/.config

              # Minimal user database so the container can actually start as nixuser.
              cat > etc/passwd <<'EOF'
              root:x:0:0:root:/root:/bin/sh
              nixuser:x:1000:1000::/home/nixuser:/bin/sh
              EOF

              cat > etc/group <<'EOF'
              root:x:0:
              nixuser:x:1000:
              EOF

              # Stable location for the entrypoint script.
              ln -sf ${gshellEntrypoint}/bin/gshell-entrypoint bin/gshell-entrypoint
            '';

            config = {
              # NOTE: We deliberately do **not** set User here.
              #
              # Default is root. This is required for very locked-down environments
              # (e.g. corporate Windows + Docker Business / Docker Desktop with
              # restricted policies, no ability to create host users, weird bind
              # mount ownership from Windows, etc.).
              #
              # On normal Linux hosts you can (and should) run as the unprivileged
              # user:
              #   docker run --user nixuser ...
              #   docker run --user 1000:1000 ...
              #
              # The nixuser account (uid 1000) is still created inside the image
              # (see extraCommands) so --user nixuser works when the environment
              # allows it.
              WorkingDir = "/home/nixuser";
              Env = [
                "HOME=/home/nixuser"
                # USER is intentionally left unset here so it reflects reality
                # (root by default, or whatever --user the caller chose).
                "SHELL=${pkgs.zsh}/bin/zsh"
                "TERM=xterm-256color"
                # Make the HM profile bins visible regardless of which user runs.
                "PATH=/home/nixuser/.nix-profile/bin:/nix/var/nix/profiles/default/bin:/usr/local/bin:/usr/bin:/bin"
              ];
              Entrypoint = [ "/bin/gshell-entrypoint" ];
              Cmd = [ "-i" ];
            };
          };
      };

      apps = {
        x86_64-linux.hmctl = {
          type = "app";
          program = self.packages.x86_64-linux.hmctl + "/bin/hmctl";
        };
        x86_64-darwin.hmctl = {
          type = "app";
          program = self.packages.x86_64-darwin.hmctl + "/bin/hmctl";
        };
        # Deprecated name. Not installed by Home Manager.
        x86_64-linux.homectl = {
          type = "app";
          program = "${hmctlAliasFor "x86_64-linux"}";
        };
        x86_64-darwin.homectl = {
          type = "app";
          program = "${hmctlAliasFor "x86_64-darwin"}";
        };
      };
    };
}
