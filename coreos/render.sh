#!/usr/bin/env bash
# Turn coreos/machine.bu into the Ignition file for one Fedora CoreOS machine.
#   coreos/render.sh --hostname nas                  # writes coreos/nas.ign
#   coreos/render.sh --hostname nas --github-user <you> --keys ~/.ssh/id_ed25519.pub
#   coreos/render.sh --hostname nas --image ghcr.io/<you>/machine-setup-coreos:stable
#   coreos/render.sh --check                         # only check machine.bu is valid
# Then install with it, e.g. from the CoreOS live ISO:
#   sudo coreos-installer install /dev/nvme0n1 --ignition-file nas.ign
#
# The SSH keys come from https://github.com/<github user>.keys (or --keys).
# The image is private, so the machine needs a GitHub token with only the
# read:packages scope to download it: MACHINE_SETUP_GHCR_TOKEN, or it asks.
# The .ign file holds that token: it's gitignored; keep it off shared drives
# and delete it once the machine is installed.
# Needs butane, or podman or docker to run it from quay.io/coreos/butane.
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
HOST="" GITHUB_USER="${GITHUB_USER:-}" KEYS="" IMAGE="${MACHINE_SETUP_IMAGE:-}" OUT="" CHECK=""
while [ $# -gt 0 ]; do
  case "$1" in
    --hostname) HOST="$2"; shift 2 ;;
    --github-user) GITHUB_USER="$2"; shift 2 ;;
    --keys) KEYS="$2"; shift 2 ;;
    --image) IMAGE="$2"; shift 2 ;;
    -o|--output) OUT="$2"; shift 2 ;;
    --check) CHECK=1; shift ;;
    -h|--help) sed -n '2,16p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

butane() {
  # type -P: the butane binary, not this function.
  if type -P butane >/dev/null; then command butane "$@"; return; fi
  # BUTANE_ENGINE overrides the container engine, e.g. "sudo podman".
  local engine
  read -ra engine <<< "${BUTANE_ENGINE:-$(command -v podman || command -v docker || true)}"
  [ ${#engine[@]} -gt 0 ] || { echo "Install butane (or podman) first." >&2; exit 1; }
  # The files dir is mounted at the same path inside the container.
  local mounts=()
  [ -n "${FILES:-}" ] && mounts=(-v "$FILES:$FILES:ro,z")
  "${engine[@]}" run --rm -i ${mounts[@]+"${mounts[@]}"} quay.io/coreos/butane:release "$@"
}

FILES="$(mktemp -d)"
trap 'rm -rf "$FILES"' EXIT
chmod 700 "$FILES"

if [ -n "$CHECK" ]; then
  # Placeholder values, to check the Butane file transpiles cleanly.
  echo "ssh-ed25519 AAAAC3NzaC1lZDI1NTE5AAAAIExampleExampleExampleExampleExampleExample check" > "$FILES/authorized_keys"
  echo check > "$FILES/hostname"
  echo '{"auths":{}}' > "$FILES/auth.json"
  echo ghcr.io/example/machine-setup-coreos:stable > "$FILES/image"
  butane --strict --files-dir "$FILES" < "$HERE/machine.bu" > /dev/null
  echo "coreos/machine.bu is valid."
  exit 0
fi

[ -n "$HOST" ] || { echo "--hostname is required" >&2; exit 2; }
owner="$(git -C "$HERE" remote get-url origin 2>/dev/null | sed -nE 's#.*github\.com[:/]([^/]+)/.*#\1#p' | tr '[:upper:]' '[:lower:]' || true)"
IMAGE="${IMAGE:-ghcr.io/$owner/machine-setup-coreos:stable}"
[[ "$IMAGE" != ghcr.io//* ]] || { echo "Pass --image ghcr.io/<you>/machine-setup-coreos:stable" >&2; exit 2; }
GITHUB_USER="${GITHUB_USER:-$owner}"
OUT="${OUT:-$HERE/$HOST.ign}"

# SSH keys: the file given, or everything GitHub publishes for the user.
if [ -n "$KEYS" ]; then
  cp "$KEYS" "$FILES/authorized_keys"
else
  [ -n "$GITHUB_USER" ] || { echo "Pass --github-user or --keys" >&2; exit 2; }
  curl -fsSL "https://github.com/$GITHUB_USER.keys" > "$FILES/authorized_keys"
fi
grep -qE '^(ssh|ecdsa|sk)-' "$FILES/authorized_keys" \
  || { echo "No SSH keys found; you couldn't log in. Add one to GitHub or use --keys." >&2; exit 1; }

printf '%s\n' "$HOST" > "$FILES/hostname"
printf '%s\n' "$IMAGE" > "$FILES/image"

# Registry login for the private image (skipped for a public one).
token="${MACHINE_SETUP_GHCR_TOKEN:-}"
if [ -z "$token" ] && [[ "$IMAGE" == ghcr.io/* ]] && (exec </dev/tty) 2>/dev/null; then
  echo "The image is private, so the machine needs a GitHub token to download it."
  echo "Create a classic token with only the read:packages scope at"
  echo "https://github.com/settings/tokens/new?scopes=read:packages&description=$HOST"
  read -rsp "Paste it here (Enter if the image is public): " token </dev/tty; echo
fi
if [ -n "$token" ]; then
  auth="$(printf '%s:%s' "${MACHINE_SETUP_GHCR_USER:-${owner:-token}}" "$token" | base64 | tr -d '\n')"
  printf '{"auths":{"ghcr.io":{"auth":"%s"}}}\n' "$auth" > "$FILES/auth.json"
else
  echo '{"auths":{}}' > "$FILES/auth.json"
fi
unset token auth

umask 077
butane --strict --files-dir "$FILES" < "$HERE/machine.bu" > "$OUT"
echo "Wrote $OUT ($HOST, image $IMAGE, $(grep -cE '^(ssh|ecdsa|sk)-' "$FILES/authorized_keys") SSH key(s))."
