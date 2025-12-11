#!/usr/bin/env bash
#
#    DJ STOMP 2025
# "No Rights Reserved"
#
set -euo pipefail

SCRIPT_NAME="$(basename "$0")"
JSON_FILE="env-packages.json"

SUDO=""
if [[ "${EUID:-$(id -u)}" -ne 0 ]]; then
  SUDO="sudo"
fi

usage() {
  cat <<EOF
Usage:
  $SCRIPT_NAME export [--file PATH]
  $SCRIPT_NAME import [--file PATH] [--strict]

Description:
  Export or import user-installed APT and Snap packages using one JSON file.
  Import will normalize common versioned/ABI package names across releases.

Examples:
  $SCRIPT_NAME export
  $SCRIPT_NAME import
  $SCRIPT_NAME export --file my-env.json
  $SCRIPT_NAME import --file my-env.json
EOF
  exit 1
}

ACTION=""
STRICT=0

parse_args() {
  if [[ $# -lt 1 ]]; then usage; fi
  ACTION="$1"; shift || true
  case "$ACTION" in
    export|import) ;;
    -h|--help) usage ;;
    *) echo "[-] Unknown action: $ACTION" >&2; usage ;;
  esac

  while [[ $# -gt 0 ]]; do
    case "$1" in
      --file)
        shift
        [[ $# -gt 0 ]] || { echo "[-] --file requires a value" >&2; exit 1; }
        JSON_FILE="$1"
        ;;
      --strict)
        STRICT=1
        ;;
      -h|--help)
        usage
        ;;
      *)
        echo "[-] Unknown argument: $1" >&2
        usage
        ;;
    esac
    shift || true
  done
}

ensure_jq() {
  if command -v jq >/dev/null 2>&1; then
    return 0
  fi
  echo "[*] jq not found"
  if ! command -v apt >/dev/null 2>&1; then
    echo "[-] Cannot auto-install jq (apt not available). Install jq manually and retry." >&2
    exit 1
  fi
  echo "[+] Installing jq via apt"
  $SUDO apt update
  $SUDO apt install -y jq
}

# ---------- EXPORT (APT) ----------

export_apt_candidates() {
  apt-mark showmanual | sort -u
}

is_lib_section() {
  local pkg="$1"
  local sec
  sec="$(apt-cache show "$pkg" 2>/dev/null | awk -F': ' 'tolower($1)=="section"{print tolower($2); exit}' || true)"
  [[ -n "$sec" && "$sec" == libs* ]]
}

export_apt_filtered() {
  if ! command -v apt >/dev/null 2>&1; then
    echo "[*] apt not found; skipping APT export"
    return
  fi

  export_apt_candidates | awk '
    /^linux-(image|headers)/ {next}
    /^lib.*[0-9]$/ {next}
    /^lib.*t64(-.*)?$/ {next}
    /^perl-modules-/ {next}
    /^python3\.[0-9]/ {next}
    /^gcc-[0-9]+-base$/ {next}
    /^libapt-pkg[0-9.]+(t64)?$/ {next}
    {print}
  ' | while read -r p; do
      if is_lib_section "$p"; then
        continue
      fi
      echo "$p"
    done
}

export_snap_json() {
  if ! command -v snap >/dev/null 2>&1; then
    echo "[*] snap not found; skipping Snap export"
    echo '[]'
    return
  fi

  ensure_jq

  # snap list --json gives: [{name, confinement, ...}, ...]
  # We only keep what we care about.
  snap list --json 2>/dev/null | jq '[ .[] | {name, confinement} ]'
}

export_json() {
  echo "[*] Exporting environment to JSON: $JSON_FILE"
  ensure_jq

  mapfile -t apt_pkgs < <(export_apt_filtered || true)
  local apt_json snap_json snap_count

  if [[ "${#apt_pkgs[@]}" -gt 0 ]]; then
    apt_json=$(printf '%s\n' "${apt_pkgs[@]}" | jq -R . | jq -s .)
  else
    apt_json='[]'
  fi

  snap_json="$(export_snap_json)"
  snap_count="$(echo "$snap_json" | jq 'length')"

  jq -n \
    --argjson apt "$apt_json" \
    --argjson snap "$snap_json" \
    '{
       meta: {
         exported_at: (now | todate),
         host: (env.HOSTNAME // "unknown")
       },
       apt: $apt,
       snap: $snap
     }' >"$JSON_FILE"

  echo "[+] Export complete"
  echo "    APT packages:  ${#apt_pkgs[@]}"
  echo "    Snap packages: ${snap_count}"
}

has_candidate() {
  local pkg="$1"
  apt-cache policy "$pkg" 2>/dev/null | awk '/Candidate:/ {print $2}' | grep -vq '(none)'
}

normalize_pkg_name() {
  local in="$1" out="$1"

  out="${out%t64}"

  if [[ "$out" =~ ^python3\.[0-9]+-minimal$ ]]; then
    out="python3-minimal"
  elif [[ "$out" =~ ^python3\.[0-9]+$ ]]; then
    out="python3"
  elif [[ "$out" =~ ^python3\.[0-9]+-stdlib$ ]]; then
    out="python3"
  fi

  if [[ "$out" =~ ^perl-modules- ]]; then
    out="perl"
  fi

  if [[ "$out" =~ ^gcc-[0-9]+-base$ ]]; then
    out="gcc"
  fi

  if [[ "$out" == "libxmlsec1-openssl" ]]; then
    out="libxmlsec1-openssl1"
  fi
  if [[ "$out" == "libxmlsec1" ]]; then
    out="libxmlsec1-1"
  fi

  if [[ "$out" =~ ^libicu[0-9]+$ ]]; then
    echo ""
    return 0
  fi
  if [[ "$out" =~ ^libapt-pkg[0-9.]+$ ]]; then
    echo ""
    return 0
  fi
  if [[ "$out" =~ ^libsgutils2-[0-9.]+$ ]]; then
    echo ""
    return 0
  fi

  echo "$out"
}

install_apt_list() {
  local failed_log="env-import-skipped.txt"
  : > "$failed_log"

  echo "[+] Updating APT package lists"
  $SUDO apt update

  echo "[+] Importing APT packages from JSON"
  local pkgs
  pkgs="$(jq -r '.apt[]?' "$JSON_FILE" | grep -Ev '^\s*$' || true)"
  [[ -z "$pkgs" ]] && { echo "[*] No APT packages listed."; return; }

  while read -r p; do
    [[ -z "$p" ]] && continue

    if has_candidate "$p"; then
      echo "    apt → $p"
      $SUDO apt install -y "$p" && continue || true
    fi

    local alt
    alt="$(normalize_pkg_name "$p")"
    if [[ -n "$alt" ]] && has_candidate "$alt"; then
      echo "    apt(norm) → $p => $alt"
      $SUDO apt install -y "$alt" && continue || true
    fi

    if [[ "$STRICT" -eq 1 ]]; then
      echo "[-] No candidate for '$p' and strict mode enabled. Aborting." >&2
      exit 2
    else
      echo "[-] Skipping '$p' (no candidate on this release)" | tee -a "$failed_log" >&2
    fi
  done <<<"$pkgs"

  if [[ -s "$failed_log" ]]; then
    echo "[!] Some packages were skipped. See $failed_log"
  else
    rm -f "$failed_log"
  fi

  echo "[+] APT import complete"
}

# ---------- IMPORT (SNAP) ----------

import_snap_from_json() {
  if ! command -v snap >/dev/null 2>&1; then
    echo "[*] snap not found; skipping Snap import"
    return
  fi

  ensure_jq

  if [[ ! -f "$JSON_FILE" ]]; then
    echo "[-] JSON file '$JSON_FILE' not found; cannot import Snap" >&2
    return
  fi

  echo "[+] Importing Snap packages from JSON"

  jq -r '.snap[]? | "\(.name) \(.confinement)"' "$JSON_FILE" | while read -r name confinement; do
    [[ -z "${name:-}" ]] && continue

    if snap list "$name" >/dev/null 2>&1; then
      echo "    snap ✓ $name (already installed)"
      continue
    fi

    case "$confinement" in
      classic)
        echo "    snap → $name (classic)"
        $SUDO snap install "$name" --classic || echo "[-] Snap failed: $name" >&2
        ;;
      strict|devmode|"")
        echo "    snap → $name ($confinement)"
        $SUDO snap install "$name" || echo "[-] Snap failed: $name" >&2
        ;;
      *)
        echo "    snap → $name (unknown confinement '$confinement', treating as strict)"
        $SUDO snap install "$name" || echo "[-] Snap failed: $name" >&2
        ;;
    esac
  done

  echo "[+] Snap import complete"
}

main() {
  parse_args "$@"

  case "$ACTION" in
    export)
      echo "[*] Running export"
      export_json
      ;;
    import)
      echo "[*] Running import from JSON: $JSON_FILE"
      ensure_jq
      if command -v apt >/dev/null 2>&1; then
        install_apt_list
      else
        echo "[*] apt not present; skipping APT import"
      fi
      import_snap_from_json
      echo "[✓] Import complete"
      ;;
  esac
}

main "$@"
