{ pkgs, lib, ... }:
let
  terminfoDirs = [
    "$HOME/.nix-profile/share/terminfo"
    "/etc/profiles/per-user/$USER/share/terminfo"
    "/run/current-system/sw/share/terminfo"
    "/nix/var/nix/profiles/default/share/terminfo"
    "/usr/share/terminfo"
    "/Applications/Ghostty.app/Contents/Resources/terminfo"
  ];
  terminfoDirsValue = lib.concatStringsSep ":" terminfoDirs;

  sshTailnetConfig = pkgs.writeText "sshd-tailnet.conf" ''
    Port 22022
    ListenAddress 127.0.0.1
    PidFile none

    HostKey /etc/ssh/ssh_host_ed25519_key
    HostKey /etc/ssh/ssh_host_ecdsa_key
    HostKey /etc/ssh/ssh_host_rsa_key

    UsePAM yes
    AuthenticationMethods publickey
    PubkeyAuthentication yes
    PasswordAuthentication no
    KbdInteractiveAuthentication no
    PermitEmptyPasswords no
    PermitRootLogin no
    AllowUsers zain
    AuthorizedKeysFile .ssh/authorized_keys
    StrictModes yes
    SetEnv TERMINFO_DIRS=${terminfoDirsValue}

    DisableForwarding yes
    PermitTunnel no
    X11Forwarding no

    AcceptEnv LANG LC_*
    Subsystem sftp /usr/libexec/sftp-server
  '';

  sshTailnetDaemon = pkgs.writeShellScript "ssh-tailnet-daemon" ''
    set -eu

    /usr/bin/ssh-keygen -A
    /usr/sbin/sshd -t -f ${sshTailnetConfig}
    exec /usr/sbin/sshd -D -e -f ${sshTailnetConfig}
  '';

  sshTailnetServeReconciler = pkgs.writeShellScript "ssh-tailnet-serve-reconciler" ''
    set -u

    tailscale=/usr/local/bin/tailscale
    expected_tailnet=zainfathoni.github
    expected_forward=127.0.0.1:22022
    attempt=0

    while [ "$attempt" -lt 60 ]; do
      attempt=$((attempt + 1))

      if [ -x "$tailscale" ]; then
        status_json=$("$tailscale" status --json 2>/dev/null || true)
        backend_state=$(printf '%s' "$status_json" | ${pkgs.jq}/bin/jq -r '.BackendState // empty' 2>/dev/null || true)
        current_tailnet=$(printf '%s' "$status_json" | ${pkgs.jq}/bin/jq -r '.CurrentTailnet.Name // empty' 2>/dev/null || true)

        if [ "$backend_state" = "Running" ] && [ "$current_tailnet" != "$expected_tailnet" ]; then
          exit 0
        fi

        if [ "$backend_state" = "Running" ] && [ "$current_tailnet" = "$expected_tailnet" ]; then
          serve_json=$("$tailscale" serve status --json 2>/dev/null || true)
          current_forward=$(printf '%s' "$serve_json" | ${pkgs.jq}/bin/jq -r '.TCP["22"].TCPForward // empty' 2>/dev/null || true)

          if [ "$current_forward" = "$expected_forward" ]; then
            exit 0
          fi

          if "$tailscale" serve --bg --yes --tcp=22 "tcp://$expected_forward"; then
            serve_json=$("$tailscale" serve status --json 2>/dev/null || true)
            current_forward=$(printf '%s' "$serve_json" | ${pkgs.jq}/bin/jq -r '.TCP["22"].TCPForward // empty' 2>/dev/null || true)
            if [ "$current_forward" = "$expected_forward" ]; then
              exit 0
            fi
          fi
        fi
      fi

      /bin/sleep 5
    done

    exit 1
  '';

  nixBin = "/nix/var/nix/profiles/default/bin";
  pruneHomeGenerations = pkgs.writeShellScript "prune-home-generations" ''
    set -euo pipefail
    profile=/Users/zain/.local/state/nix/profiles/home-manager
    # Vikas's pre-December 18 rollback. Generation numbers differ on each Mac.
    recovery=/nix/store/v5i10x12d7g1q49z3a1qkdpp8rkmzpka-home-manager-generation
    active=$(/usr/bin/readlink "$profile")
    if [[ ! -d $profile || ! $active =~ ^home-manager-[1-9][0-9]*-link$ ]]; then
      echo "Invalid Home Manager profile: $profile" >&2
      exit 1
    fi
    cutoff=$(/bin/date -v-60d +%F)
    history=$(${nixBin}/nix-env --profile "$profile" --list-generations)
    # Like Nix, retain the generation in use at the cutoff as well as current.
    candidates=$(/usr/bin/awk -v cutoff="$cutoff" -v active="$active" '
      $1 !~ /^[1-9][0-9]*$/ || $1 <= last ||
      $2 !~ /^[0-9]{4}-(0[1-9]|1[0-2])-(0[1-9]|[12][0-9]|3[01])$/ ||
      $3 !~ /^([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]$/ ||
      (NF != 3 && !(NF == 4 && $4 == "(current)")) { exit 1 }
      { last = $1 + 0 }
      NF == 4 {
        if (active != "home-manager-" $1 "-link") exit 1
        current++
      }
      $2 < cutoff {
        if (previous) print previous
        previous = NF == 4 ? 0 : $1
      }
      END { if (current != 1) exit 1 }
    ' <<< "$history") || { echo "Invalid Home Manager history" >&2; exit 1; }
    remove=()
    for id in $candidates; do
      [[ $id =~ ^[0-9]+$ ]] || exit 1
      target=$(/usr/bin/readlink "$profile-$id-link")
      if [[ $target != "$recovery" ]]; then
        remove+=("$id")
      fi
    done
    if (( ''${#remove[@]} )); then
      ${nixBin}/nix-env --profile "$profile" --delete-generations "''${remove[@]}"
    fi
  '';

  cleanupGenerations = pkgs.writeShellScript "cleanup-generations" ''
    set -euo pipefail
    # launchd can deliver a missed calendar event when the Mac wakes.
    now=$(/bin/date +%w-%H)
    if [[ $now != 0-04 ]]; then
      echo "Skipping cleanup outside Sunday 04:00–04:59"
      exit 0
    fi
    system=/nix/var/nix/profiles/system
    active=$(/usr/bin/readlink "$system")
    if [[ ! -d $system || ! $active =~ ^system-[1-9][0-9]*-link$ ]]; then
      echo "Invalid system profile: $system" >&2
      exit 1
    fi
    /usr/bin/sudo -n -H -u zain -- ${pruneHomeGenerations}
    ${nixBin}/nix-env --profile "$system" --delete-generations 60d
    # One store-wide pass. All unrooted paths are eligible, including unrelated builds.
    ${nixBin}/nix-store --gc
  '';

in
{
  # Remove roots that can validate the compromised eMudhra intermediates.
  # https://emudhra.we-have-a-problem.com/
  security.pki.caCertificateBlacklist = [
    "Comodo AAA Services root"
    "emSign ECC Root CA - G3"
  ];

  # Make sure the nix daemon always runs
  # Without this configuration, the switch command won't work due to this error:
  # error: The daemon is not enabled but this is a multi-user install, aborting activation
  nix.useDaemon = true;

  # Configure extra options: https://nix-community.github.io/home-manager/options.html#opt-nix.extraOptions
  # `auto-optimise-store` | Storage optimization: https://nixos.wiki/wiki/Storage_optimization
  # `experimental-features` | Enable flakes permanently: https://nixos.wiki/wiki/Flakes#Permanent
  # `extra-nix-path` | Temporary fix for `nix-shell`: https://github.com/DeterminateSystems/nix-installer/pull/270
  # Include Ghostty's own terminfo directory so terminals using
  # `xterm-ghostty` can resolve terminal capabilities in Nix-managed
  # environments (including nix-darwin's generated set-environment script).
  environment.variables.TERMINFO_DIRS = lib.mkForce terminfoDirsValue;

  nix.extraOptions = ''
    auto-optimise-store = true
    experimental-features = nix-command flakes
    extra-nix-path = nixpkgs=flake:nixpkgs
  '';

  # Add trusted substituters
  # I grabbed the public key from https://app.cachix.org/cache/zain#pull
  # Example: https://github.com/LnL7/nix-darwin/blob/0e6857fa1d632637488666c08e7b02c08e3178f8/modules/examples/lnl.nix#L97-L98
  nix.settings.trusted-public-keys = [ "zain.cachix.org-1:BN70psyYfOc8wFoWbRhJo8C40bSejomRRci0BaNhCLE=" ];
  nix.settings.trusted-substituters = [ https://zain.cachix.org ];

  # Let activation replace the /etc zsh files left by the Nix installer and
  # macOS, instead of aborting with "Unexpected files in /etc".
  # Hashes come from the .before-nix-darwin backups on each machine.
  environment.etc."zshrc".knownSha256Hashes = [
    "27274e44b88a1174787f9a3d437d3387edc4f9aaaf40356054130797f5dc7912"
  ];
  environment.etc."zprofile".knownSha256Hashes = [
    "f320016e2cf13573731fbee34f9fe97ba867dd2a31f24893d3120154e9306e92"
  ];

  # macOS system defaults configuration
  # https://daiderd.com/nix-darwin/manual/index.html#opt-system.defaults.dock.autohide
  system.defaults.dock.autohide = true;

  # Keyboard mapping
  # https://daiderd.com/nix-darwin/manual/index.html#opt-system.keyboard.enableKeyMapping
  # system.keyboard.enableKeyMapping = true;
  # https://daiderd.com/nix-darwin/manual/index.html#opt-system.keyboard.remapCapsLockToEscape
  # system.keyboard.remapCapsLockToEscape = true;

  # Explicitly set the home directory for the user.
  # https://github.com/nix-community/home-manager/issues/4026#issuecomment-1565487545
  # https://github.com/nix-community/home-manager/issues/4026#issuecomment-1565974702
  # https://daiderd.com/nix-darwin/manual/index.html#opt-users.users._name_.home
  users.users.zain.home = "/Users/zain";

  # Keep Apple's LAN-visible, socket-activated Remote Login service disabled.
  # A dedicated sshd listens only on loopback; Tailscale Serve owns the
  # tailnet-only TCP/22 boundary and preserves unrelated Serve mappings.
  services.openssh.enable = false;

  launchd.daemons.ssh-tailnet = {
    command = sshTailnetDaemon;
    serviceConfig = {
      Label = "dev.zainf.ssh-tailnet";
      KeepAlive = true;
      ProcessType = "Interactive";
      ThrottleInterval = 10;
      ExitTimeOut = 10;
      StandardOutPath = "/var/log/dev.zainf.ssh-tailnet.log";
      StandardErrorPath = "/var/log/dev.zainf.ssh-tailnet.log";
    };
  };

  launchd.user.agents.ssh-tailnet-serve = {
    command = sshTailnetServeReconciler;
    serviceConfig = {
      Label = "dev.zainf.ssh-tailnet-serve";
      RunAtLoad = true;
      StartInterval = 300;
      ProcessType = "Background";
      StandardOutPath = "/Users/zain/Library/Logs/dev.zainf.ssh-tailnet-serve.log";
      StandardErrorPath = "/Users/zain/Library/Logs/dev.zainf.ssh-tailnet-serve.log";
    };
  };

  # nix-darwin system stateVersion
  #@see https://mynixos.com/nix-darwin/option/system.stateVersion
  system.stateVersion = 5;

  # Determinate Nix requires nix.enable = false, so nix.gc is unavailable.
  launchd.daemons.nix-generation-cleanup = {
    command = cleanupGenerations;
    serviceConfig = {
      Label = "dev.zainf.nix-generation-cleanup-system";
      StartCalendarInterval = [{ Weekday = 0; Hour = 4; Minute = 0; }];
      ProcessType = "Background";
      LowPriorityIO = true;
      StandardOutPath = "/var/log/dev.zainf.nix-generation-cleanup.log";
      StandardErrorPath = "/var/log/dev.zainf.nix-generation-cleanup.log";
    };
  };

  # Disable nix-darwin's management of the Nix installation
  # error: Determinate detected, aborting activation
  # Determinate uses its own daemon to manage the Nix installation that
  # conflicts with nix-darwin’s native Nix management.
  # To turn off nix-darwin’s management of the Nix installation, set:
  #     nix.enable = false;
  # This will allow you to use nix-darwin with Determinate. Some nix-darwin
  # functionality that relies on managing the Nix installation, like the
  # `nix.*` options to adjust Nix settings or configure a Linux builder,
  # will be unavailable.
  nix.enable = false;
}
