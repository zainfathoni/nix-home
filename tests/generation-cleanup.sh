#!/usr/bin/env bash
# Exercise the generated launchd scripts with temporary profiles and fake commands.
set -euo pipefail
job=$1
homeJob=$(awk '/^\/usr\/bin\/sudo / { print $NF }' "$job")
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
cd "$work"
mkdir store
ln -s store system-34-link
ln -s system-34-link system
ln -s store home-manager-1-link
ln -s store home-manager-2-link
ln -s /nix/store/v5i10x12d7g1q49z3a1qkdpp8rkmzpka-home-manager-generation home-manager-18-link
ln -s store home-manager-19-link
ln -s home-manager-19-link home-manager

# Replace absolute commands before execution. Never call sudo or Nix in this test.
isolate() {
  sed -e 's|/Users/zain/.local/state/nix/profiles/||g' \
    -e 's|/nix/var/nix/profiles/system|system|g' \
    -e 's|/nix/var/nix/profiles/default/bin/nix-env|mockEnv|g' \
    -e 's|/nix/var/nix/profiles/default/bin/nix-store|echo store|g' \
    -e 's|/bin/date +%w-%H|echo 0-04|' \
    -e 's|/bin/date -v-60d +%F|echo 2027-01-01|' \
    -e 's|^/usr/bin/sudo .*|bash home.sh|' "$1"
}
isolate "$job" > job.sh
isolate "$homeJob" > home.sh
if grep -E 'sudo|nix-env|nix-store|/Users/|/nix/var/' job.sh home.sh; then exit 1; fi
mockEnv() {
  if [[ $3 == --list-generations ]]; then cat history; else echo "$@"; fi
}
export -f mockEnv

valid='1 2025-01-01 10:00:00
2 2025-02-01 10:00:00
18 2026-10-25 12:32:12
19 2026-12-18 17:50:12 (current)'
reject() {
  if bash job.sh > actions || [[ -s actions ]]; then
    echo "Unsafe cleanup: $1" >&2
    cat actions >&2
    exit 1
  fi
}
echo "$valid" > history
bash job.sh > actions
diff -u - actions <<'EOF'
--profile home-manager --delete-generations 1 2
--profile system --delete-generations 60d
store --gc
EOF
ln -sfn home-manager-1-link home-manager
echo "$valid" | sed 's/ (current)//;1s/$/ (current)/' > history
bash job.sh > actions
diff -u - actions <<'EOF'
--profile home-manager --delete-generations 2
--profile system --delete-generations 60d
store --gc
EOF
ln -sfn home-manager-19-link home-manager
echo "$valid" > history
for profile in system home-manager; do
  mv "$profile" saved
  reject "missing $profile"
  ln -s nonexistent "$profile"
  reject "broken $profile"
  mv -f saved "$profile"
done
: > history
reject empty
echo "$valid" | sed 's/ (current)//' > history
reject 'no current generation'
echo "$valid" | sed '1s/$/ (current)/' > history
reject 'two current generations'
echo "$valid" | sed '1s/2025-01-01/unknown/' > history
reject 'malformed date'
echo "$valid" | sed 's/^19 /20 /' > history
reject 'wrong current generation'
