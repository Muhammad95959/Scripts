#!/usr/bin/env bash
# Sync ~/Arch-Setup/root with the live system.
#   status  show drift (no changes)
#   backup  live system -> repo  (safe: keeps differing repo files unless --force)
#   deploy  repo -> live system  (renders @ROOT_UUID@, refreshes units/snapper)
set -euo pipefail

REPO="$HOME/Arch-Setup"
DEST="$REPO/root"

usage() {
  cat <<EOF
usage: $(basename "$0") <status|backup|deploy> [options]

commands:
  status   show drift between the live system and ~/Arch-Setup/root
  backup   copy live configs into ~/Arch-Setup/root (system -> repo)
  deploy   install ~/Arch-Setup/root into the live system (repo -> system)

options:
  -n, --dry-run   report changes without applying them (backup, deploy)
  -d, --diff      show unified diffs for differing files
  -f, --force     backup only: overwrite repo files that differ from live
  -h, --help      show this help
EOF
}

die() { echo "$*" >&2; exit 2; }
notify() { command -v notify-send >/dev/null && notify-send -t 3000 "$@"; return 0; }

cmd="${1:-}"
if [[ -z "$cmd" || "$cmd" == -h || "$cmd" == --help ]]; then
  usage; [[ -n "$cmd" ]] && exit 0 || exit 2
fi
shift
case "$cmd" in
  status|backup|deploy) ;;
  *) die "unknown command: $cmd (expected status, backup or deploy)" ;;
esac

DRY=0
SHOW_DIFF=0
FORCE=0
for arg in "$@"; do
  case "$arg" in
    -n|--dry-run)
      [[ "$cmd" == status ]] && die "--dry-run is not valid for status"
      DRY=1 ;;
    -d|--diff) SHOW_DIFF=1 ;;
    -f|--force)
      [[ "$cmd" == backup ]] || die "--force is only valid for backup"
      FORCE=1 ;;
    -h|--help) usage; exit 0 ;;
    *) die "unknown option: $arg" ;;
  esac
done

[[ -d "$DEST" ]] || { echo "missing $DEST" >&2; exit 1; }

ROOT_UUID="$(findmnt -no UUID / || true)"
tmp_a="$(mktemp)"
tmp_b="$(mktemp)"
trap 'rm -f "$tmp_a" "$tmp_b"' EXIT

skip_on_live() {  # REL
  [[ "$1" == boot/loader/entries/arch-fallback.conf && ! -f /boot/initramfs-linux.img ]]
}

mode_repo() {  # REL SRC
  if [[ "$1" == usr/local/bin/* ]]; then echo 755
  else stat -c '%a' "$2"
  fi
}

mode_live() {  # REL
  if [[ "$1" == boot/* ]]; then echo 644
  elif [[ "$1" == usr/local/bin/* ]]; then echo 755
  else sudo stat -c '%a' "/$1"
  fi
}

to_repo() {  # REL SRC OUT  (live -> repo form)
  local rel="$1" src="$2" out="$3"
  case "$rel" in
    boot/loader/entries/arch*.conf)
      sudo sed 's/root=UUID=[0-9a-fA-F-]*/root=UUID=@ROOT_UUID@/' "$src" | tee "$out" >/dev/null
      ;;
    usr/local/bin/snapper-systemd-boot.sh)
      sudo cat "$src" | tee "$out" >/dev/null
      python3 - "$out" <<'PY'
import re, sys
p = sys.argv[1]
s = open(p).read()
m = re.search(r'^ROOT_UUID="([^"]*)"$', s, re.M)
# Only rewrite the legacy hard-coded UUID; leave the auto-detect form alone.
if not m or not re.fullmatch(r'[0-9a-fA-F-]{36}', m.group(1)):
    sys.exit(0)
uuid = m.group(1)
new = (
    '# Auto-detect root UUID at runtime so a fresh install with a new disk works.\n'
    "# Fallback is the previous machine's UUID (kept for reference only).\n"
    'ROOT_UUID="$(findmnt -no UUID / 2>/dev/null || true)"\n'
    'if [[ -z "$ROOT_UUID" ]]; then\n'
    '  ROOT_UUID="%s"\n'
    'fi' % uuid
)
s = re.sub(r'^ROOT_UUID="[^"]*"$', lambda _: new, s, flags=re.M, count=1)
open(p, "w").write(s)
PY
      ;;
    *)
      sudo cat "$src" | tee "$out" >/dev/null
      ;;
  esac
}

to_live() {  # REL SRC OUT  (repo -> live form)
  local rel="$1" src="$2" out="$3"
  if [[ "$rel" == boot/loader/entries/arch*.conf ]]; then
    sed "s/@ROOT_UUID@/$ROOT_UUID/g" "$src" > "$out"
  else
    cp "$src" "$out"
  fi
}

cmd_status() {
  local differs=() missing=() modes=()
  local rel src live cur want

  while IFS= read -r src; do
    rel="${src#"$DEST"/}"
    live="/$rel"
    skip_on_live "$rel" && continue

    to_live "$rel" "$src" "$tmp_a"

    if [[ ! -e "$live" ]]; then
      missing+=("$rel")
      continue
    fi

    if ! sudo cmp -s "$tmp_a" "$live"; then
      differs+=("$rel")
      continue
    fi

    if [[ "$rel" != boot/* ]]; then
      cur="$(sudo stat -c '%a' "$live")"
      want="$(mode_repo "$rel" "$src")"
      [[ "$cur" != "$want" ]] && modes+=("$rel (mode $cur, repo $want)")
    fi
  done < <(find "$DEST" -type f | sort)

  for r in "${differs[@]}"; do echo "  ! differs $r"; done
  for r in "${missing[@]}"; do echo "  + missing on system $r"; done
  for r in "${modes[@]}"; do echo "  ~ $r"; done

  echo "differs ${#differs[@]}, missing-on-system ${#missing[@]}, mode-only ${#modes[@]}"
  if ((${#differs[@]} + ${#missing[@]} + ${#modes[@]})); then
    echo "deploy would update the live system; backup keeps differing repo files unless --force."
    exit 2
  fi
  echo "system is in sync with $DEST"
}

cmd_backup() {
  local updated=() would=() changed=() missing=()
  local same=0 rel src live

  while IFS= read -r src; do
    rel="${src#"$DEST"/}"
    live="/$rel"

    if [[ ! -e "$live" && ! -L "$live" ]]; then
      missing+=("$live")
      continue
    fi

    to_repo "$rel" "$live" "$tmp_a"

    if cmp -s "$tmp_a" "$src"; then
      same=$((same + 1))
      continue
    fi

    if (( SHOW_DIFF )); then
      diff -u --label "$rel (repo)" --label "$rel (live)" "$src" "$tmp_a" || true
    fi

    if [[ "$FORCE" -eq 0 ]]; then
      changed+=("$rel")
      continue
    fi

    if (( DRY )); then
      would+=("$rel")
      continue
    fi

    mkdir -p "$(dirname "$src")"
    install -m "$(mode_live "$rel")" "$tmp_a" "$src"
    chown "$(id -u):$(id -g)" "$src"
    updated+=("$rel")
  done < <(find "$DEST" -type f | sort)

  if (( DRY )); then
    for r in "${would[@]}"; do echo "  → would update $r"; done
  else
    for r in "${updated[@]}"; do echo "  ✓ updated $r"; done
  fi
  for r in "${changed[@]}"; do echo "  ! differs $r (kept repo version)"; done
  for r in "${missing[@]}"; do echo "  - not on system $r"; done

  if (( DRY )); then
    echo "dry run: would update ${#would[@]}, unchanged $same, differs ${#changed[@]}, not-on-system ${#missing[@]}"
  else
    echo "updated ${#updated[@]}, unchanged $same, differs ${#changed[@]}, not-on-system ${#missing[@]}"
  fi

  if ((${#changed[@]})); then
    echo "Run with --diff to inspect, --force to overwrite the repo with the live version."
    notify "Arch-Setup: ${#changed[@]} file(s) differ (not overwritten)"
    exit 2
  fi

  if (( DRY )); then
    notify "Arch-Setup: ${#would[@]} file(s) would update"
  else
    notify "Arch-Setup updated (${#updated[@]} changed)"
  fi
}

cmd_deploy() {
  local changed_units=0 snapper_changed=0 deployed=0
  local rel src dst mode cur

  while IFS= read -r src; do
    rel="${src#"$DEST"/}"
    dst="/$rel"

    if skip_on_live "$rel"; then
      echo "  - $dst (skipped: no /boot/initramfs-linux.img)"
      continue
    fi

    to_live "$rel" "$src" "$tmp_a"
    mode="$(mode_repo "$rel" "$src")"

    if [[ -e "$dst" ]] && sudo cmp -s "$tmp_a" "$dst"; then
      # /boot is vfat: permissions are fixed, don't fight it.
      if [[ "$rel" != boot/* ]]; then
        cur="$(sudo stat -c '%a' "$dst")"
        if [[ "$cur" != "$mode" ]]; then
          echo "  chmod $mode $dst"
          deployed=$((deployed + 1))
          (( DRY )) || sudo chmod "$mode" "$dst"
        fi
      fi
      continue
    fi

    if (( SHOW_DIFF )) && [[ -e "$dst" ]]; then
      sudo diff -u --label "$dst (live)" --label "$rel (repo)" "$dst" "$tmp_a" || true
    fi

    echo "  → $dst"
    deployed=$((deployed + 1))
    (( DRY )) && continue

    sudo mkdir -p "$(dirname "$dst")"
    sudo install -m "$mode" "$tmp_a" "$dst"

    case "$rel" in
      etc/systemd/system/*) changed_units=1 ;;
      usr/local/bin/snapper-systemd-boot.sh) snapper_changed=1 ;;
    esac
  done < <(find "$DEST" -type f | sort)

  if (( DRY )); then
    echo "dry run: $deployed file(s) would change"
    exit 0
  fi

  if (( changed_units )); then
    sudo systemctl daemon-reload
    echo "  systemd daemon-reload"
  fi

  if (( snapper_changed )); then
    sudo /usr/local/bin/snapper-systemd-boot.sh
    echo "  snapper boot entries refreshed"
  fi

  echo "deployed $deployed file(s)"
  notify "Arch-Setup deployed ($deployed files)"
}

"cmd_$cmd"
