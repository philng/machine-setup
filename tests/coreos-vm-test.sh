#!/usr/bin/env bash
# shellcheck disable=SC2016  # check commands are single-quoted on purpose: they expand inside the VM
# Test the Fedora CoreOS option end to end in a throwaway VM.
#
#   tests/coreos-vm-test.sh                 # build the image from this tree
#   tests/coreos-vm-test.sh --pull-image ghcr.io/<you>/machine-setup-coreos:stable
#                                           # test a published image instead
#                                           # (builds if the pull fails)
#   tests/coreos-vm-test.sh --keep          # leave the VM running afterwards
#   tests/coreos-vm-test.sh --github-user <you> --dotfiles-version <ref>
#
# What it does, the way a real machine is set up:
#   1. Builds this repo's CoreOS image (bootc/Containerfile.coreos) and serves
#      it from a registry on this host (the VM reaches it at 10.0.2.2:5000).
#   2. Renders coreos/machine.bu with coreos/render.sh (a throwaway SSH key,
#      that registry as the image) and boots stock Fedora CoreOS with it. The
#      only test addition: the VM may use that registry without TLS.
#   3. Waits for the first boot to switch to the image and restart.
#   4. Copies THIS working tree in and runs ./bootstrap.sh --profile coreos
#      (with one test container), restarts, runs the playbook again and
#      expects changed=0, then a --dry-run.
#   5. Checks the results and prints PASS/FAIL.
#
# Needs: Linux x86_64 with KVM, podman (run with sudo), qemu, ssh, xz.
set -euo pipefail

KEEP=0
PULL_IMAGE=""
SSH_PORT="${SSH_PORT:-2226}"
REGISTRY_PORT="${REGISTRY_PORT:-5000}"
MEM_MB="${MEM_MB:-4096}"
CPUS="${CPUS:-2}"
STREAM="${STREAM:-stable}"

while [ $# -gt 0 ]; do
  case "$1" in
    --keep) KEEP=1; shift ;;
    --pull-image) PULL_IMAGE="$2"; shift 2 ;;
    --github-user) GITHUB_USER="$2"; shift 2 ;;
    --dotfiles-version) DOTFILES_VERSION="$2"; shift 2 ;;
    -h|--help) sed -n '3,25p' "$0"; exit 0 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

REPO_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
CACHE="${XDG_CACHE_HOME:-$HOME/.cache}/machine-setup-vm"
WORK="$(mktemp -d "${TMPDIR:-/tmp}/machine-setup-coreos.XXXXXX")"
PIDFILE="$WORK/qemu.pid"
REGISTRY=machine-setup-test-registry
IMAGE="localhost/machine-setup-coreos:stable"
VM_IMAGE="10.0.2.2:$REGISTRY_PORT/machine-setup-coreos:stable"
mkdir -p "$CACHE"

log()  { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
die()  { printf '\033[1;31mERROR: %s\033[0m\n' "$*" >&2; exit 1; }

# ------------------------------------------------------------ preflight
[ "$(uname -s)" = Linux ] && [ "$(uname -m)" = x86_64 ] || die "Needs a Linux x86_64 host."
[ -w /dev/kvm ] || die "/dev/kvm is not usable. Enable virtualization, or add yourself to the 'kvm' group."
for cmd in podman qemu-system-x86_64 qemu-img ssh ssh-keygen python3; do
  command -v "$cmd" >/dev/null || die "Missing '$cmd'."
done
for port in "$SSH_PORT" "$REGISTRY_PORT"; do
  if (exec 3<>/dev/tcp/127.0.0.1/"$port") 2>/dev/null; then
    die "Port $port is in use. Use SSH_PORT=... / REGISTRY_PORT=... $0"
  fi
done

cleanup() {
  if [ "$KEEP" = 1 ] && [ -f "$PIDFILE" ]; then
    log "VM left running (--keep)"
    echo "  ssh:  ssh -i $KEY -p $SSH_PORT -o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null core@127.0.0.1"
    echo "  stop: kill \$(cat $PIDFILE); sudo podman rm -f $REGISTRY; rm -rf $WORK"
    return
  fi
  [ -f "$PIDFILE" ] && kill "$(cat "$PIDFILE")" 2>/dev/null || true
  sudo podman rm -f "$REGISTRY" >/dev/null 2>&1 || true
  rm -rf "$WORK"
}
trap cleanup EXIT

# ------------------------------------------------------------ image + registry
KEY="$CACHE/coreos_id_ed25519"
[ -f "$KEY" ] || ssh-keygen -q -t ed25519 -N '' -f "$KEY"

pulled=0
if [ -n "$PULL_IMAGE" ]; then
  log "Pulling $PULL_IMAGE (instead of building it)"
  if sudo podman pull "$PULL_IMAGE" && sudo podman tag "$PULL_IMAGE" "$IMAGE"; then
    pulled=1
  else
    echo "Couldn't pull $PULL_IMAGE; building the image instead."
  fi
fi
if [ "$pulled" = 0 ]; then
  log "Building this repo's CoreOS image"
  sudo podman build --pull=newer --layers=false -f "$REPO_DIR/bootc/Containerfile.coreos" \
    -t "$IMAGE" "$REPO_DIR"
fi

log "Serving it from a registry on port $REGISTRY_PORT"
sudo podman run -d --rm --name "$REGISTRY" -p "$REGISTRY_PORT:5000" docker.io/library/registry:2 >/dev/null
for _ in $(seq 1 30); do
  curl -fs "http://127.0.0.1:$REGISTRY_PORT/v2/" >/dev/null && break
  sleep 1
done
sudo podman push --tls-verify=false "$IMAGE" "127.0.0.1:$REGISTRY_PORT/machine-setup-coreos:stable"
sudo podman rmi -f "$IMAGE" ${PULL_IMAGE:+"$PULL_IMAGE"} >/dev/null 2>&1 || true

# ------------------------------------------------------------ CoreOS disk
BASE="$CACHE/fedora-coreos-$STREAM.qcow2"
if [ ! -f "$BASE" ] || [ -n "$(find "$BASE" -mtime +7)" ]; then
  log "Downloading Fedora CoreOS ($STREAM, QEMU image)"
  rm -f "$CACHE"/fedora-coreos-*-qemu.x86_64.qcow2
  # (sudo: rootless podman can't start containers on GitHub's runners.)
  sudo podman run --rm -v "$CACHE:/data:z" -w /data quay.io/coreos/coreos-installer:release \
    download -s "$STREAM" -p qemu -f qcow2.xz --decompress
  downloaded=("$CACHE"/fedora-coreos-*-qemu.x86_64.qcow2)
  sudo chown "$(id -u):$(id -g)" "${downloaded[0]}"
  mv "${downloaded[0]}" "$BASE"
fi
# Room for the image switch; CoreOS grows its root partition on first boot.
qemu-img create -q -f qcow2 -F qcow2 -b "$BASE" "$WORK/disk.qcow2" 30G

log "Rendering coreos/machine.bu"
MACHINE_SETUP_GHCR_TOKEN="" BUTANE_ENGINE="sudo podman" "$REPO_DIR/coreos/render.sh" --hostname coreos-test \
  --keys "$KEY.pub" --image "$VM_IMAGE" -o "$WORK/machine.ign" </dev/null
# Test only: let the VM pull from the plain-HTTP registry on this host.
python3 - "$WORK/machine.ign" "10.0.2.2:$REGISTRY_PORT" <<'PY'
import json, sys, urllib.parse
path, registry = sys.argv[1:]
conf = f'[[registry]]\nlocation = "{registry}"\ninsecure = true\n'
ign = json.load(open(path))
ign.setdefault("storage", {}).setdefault("files", []).append({
    "path": "/etc/containers/registries.conf.d/99-machine-setup-test.conf",
    "mode": 0o644,
    "contents": {"source": "data:," + urllib.parse.quote(conf)},
})
json.dump(ign, open(path, "w"))
PY

# ------------------------------------------------------------ VM
SSH_OPTS=(-i "$KEY" -p "$SSH_PORT" -o StrictHostKeyChecking=no
          -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5)
# shellcheck disable=SC2029  # commands are meant to run in the VM
vm() { ssh "${SSH_OPTS[@]}" core@127.0.0.1 "$@"; }

boot_id() { vm cat /proc/sys/kernel/random/boot_id 2>/dev/null || true; }
on_image() {
  vm 'rpm-ostree status --booted --json' 2>/dev/null | python3 -c \
    'import json,sys; d=json.load(sys.stdin)["deployments"][0]; sys.exit(0 if "machine-setup-coreos" in d.get("container-image-reference","") else 1)' \
    2>/dev/null
}

log "Booting stock Fedora CoreOS (console log: $WORK/console.log)"
qemu-system-x86_64 \
  -enable-kvm -cpu host -m "$MEM_MB" -smp "$CPUS" \
  -drive "file=$WORK/disk.qcow2,if=virtio" \
  -fw_cfg "name=opt/com.coreos/config,file=$WORK/machine.ign" \
  -netdev "user,id=n0,hostfwd=tcp:127.0.0.1:$SSH_PORT-:22" -device virtio-net-pci,netdev=n0 \
  -display none -serial "file:$WORK/console.log" \
  -daemonize -pidfile "$PIDFILE"

log "Waiting for the first boot to switch to the image and restart (up to 20 minutes)"
for _ in $(seq 1 240); do
  if on_image; then break; fi
  printf '.'; sleep 5
done
echo
on_image || { tail -40 "$WORK/console.log"; vm 'journalctl -b -u machine-setup-rebase --no-pager | tail -40' || true
              die "The VM didn't switch to the image. See $WORK/console.log (run with --keep to inspect)."; }
vm 'rpm-ostree status'

reboot_vm() {
  log "Restarting the VM"
  local before now
  before="$(boot_id)"
  vm 'sudo systemctl reboot' || true
  for _ in $(seq 1 90); do
    sleep 2
    now="$(boot_id)"
    [ -n "$now" ] && [ "$now" != "$before" ] && return 0
  done
  die "VM didn't come back after restarting. See $WORK/console.log."
}

log "Copying this working tree into the VM"
tar -C "$REPO_DIR" --exclude=./.git --exclude=./collections --exclude=./.ansible -czf - . \
  | vm 'rm -rf ~/machine-setup && mkdir ~/machine-setup && tar -xzf - -C ~/machine-setup'

# ------------------------------------------------------------ run
RESULTS=()
pass() { RESULTS+=("PASS  $1"); printf '\033[32mPASS\033[0m  %s\n' "$1"; }
fail() { RESULTS+=("FAIL  $1"); printf '\033[31mFAIL\033[0m  %s\n' "$1"; }
# A failed check shows the end of its output.
# (sshd -T prints PermitRootLogin, not permitrootlogin, from OpenSSH 10: grep -i.)
check() {
  local name="$1" out; shift
  if out="$(vm "$@" 2>&1)"; then pass "$name"; else fail "$name"; printf '%s\n' "$out" | tail -5 | sed 's/^/      /'; fi
}
clean_run() { grep -Eq 'localhost +: ok=[0-9]+ +changed=0 +unreachable=0 +failed=0' "$1"; }

ARGS="--profile coreos -e @tests/vm-coreos-vars.yml"
PB_ARGS="-e profile=coreos -e machine_gui=false -e @tests/vm-coreos-vars.yml"
if [ -n "${GITHUB_USER:-}" ]; then
  extra="-e github_user=$GITHUB_USER -e dotfiles_version=${DOTFILES_VERSION:-HEAD}"
  ARGS="$ARGS $extra"
  PB_ARGS="$PB_ARGS $extra"
fi

log "Run 1: ./bootstrap.sh $ARGS"
if vm "cd ~/machine-setup && ./bootstrap.sh $ARGS" 2>&1 | tee "$WORK/run1.log"; then
  pass "bootstrap.sh completed"
else
  fail "bootstrap.sh completed"
fi
if grep -q 'Switching this machine' "$WORK/run1.log"; then
  fail "bootstrap.sh saw the machine is already on the image"
fi

reboot_vm

log "Run 2: the playbook again after the restart (should change nothing)"
vm "cd ~/machine-setup && ansible-playbook site.yml $PB_ARGS" 2>&1 | tee "$WORK/run2.log" || true
if clean_run "$WORK/run2.log"; then pass "second run reports changed=0 failed=0"
else fail "second run reports changed=0 failed=0"; fi

log "Run 3: bootstrap.sh --dry-run (should report no changes)"
vm "cd ~/machine-setup && ./bootstrap.sh $ARGS --dry-run" 2>&1 | tee "$WORK/run3.log" || true
if clean_run "$WORK/run3.log"; then pass "dry run reports changed=0 failed=0"
else fail "dry run reports changed=0 failed=0"; fi

log "Checking the result"
check "on the machine-setup CoreOS image" 'rpm-ostree status --booted --json | grep -q machine-setup-coreos'
check "is Fedora CoreOS"                 'grep -qx VARIANT_ID=coreos /etc/os-release'
check "hostname from Ignition"           '[ "$(hostname)" = coreos-test ]'
check "packages come with the image (nothing layered)" 'rpm -q git ansible-core zsh gh tailscale tmux fail2ban firewalld && rpm-ostree status --json | python3 -c "import json,sys; d=json.load(sys.stdin)[\"deployments\"][0]; sys.exit(1 if d.get(\"requested-packages\") else 0)"'
check "no desktop packages"              '! rpm -q code ghostty wayvnc sway'
check "Zincati off, rpm-ostree updates on" '[ "$(systemctl is-enabled zincati.service)" = masked ] && systemctl is-enabled --quiet rpm-ostreed-automatic.timer && grep -qx "AutomaticUpdatePolicy=stage" /etc/rpm-ostreed.conf'
check "restarts into downloaded updates" 'systemctl is-enabled --quiet rpm-ostree-reboot.timer'
sshd_why='{ sudo sshd -T 2>&1 | grep -iE "permitrootlogin|passwordauthentication|error"; sudo ls /etc/ssh/sshd_config.d; false; }'
check "SSH: root login off"              "sudo sshd -T | grep -qix 'permitrootlogin no' || $sshd_why"
check "SSH: password login off"          "sudo sshd -T | grep -qix 'passwordauthentication no' || $sshd_why"
check "firewall only allows SSH"         '[ "$(sudo firewall-cmd --get-default-zone)" = server ] && [ "$(sudo firewall-cmd --list-services | tr " " "\n" | sort | xargs)" = "dhcpv6-client ssh" ]'
check "SSH open to Tailscale"            'sudo firewall-cmd --zone=tailscale --list-sources | grep -q 100.64.0.0/10'
check "fail2ban guards SSH"              'sudo fail2ban-client status sshd || { sudo grep -E "ERROR|CRITICAL|WARNING" /var/log/fail2ban.log | tail -n 5; false; }'
check "Tailscale running"                'systemctl is-active --quiet tailscaled'
check "zsh is the login shell"           'getent passwd core | grep -q "/zsh$"'
check "antidote loads in zsh"            'zsh -ic "type antidote"'
check "Claude Code installed"            'test -x .local/bin/claude && .local/bin/claude --version'
check "mise and uv installed"            '.local/bin/mise --version && .local/bin/mise exec -- uv --version'
check "git uses delta"                   '[ "$(git config --global core.pager)" = delta ] && command -v delta'
check "no Flatpaks"                      '! command -v flatpak || [ -z "$(flatpak list --app --columns=application)" ]'
check "repo pull timer enabled"          'systemctl is-enabled --quiet machine-setup-pull.timer'
check "pull service runs (skips: the test copy isn't a git checkout)" 'sudo systemctl start machine-setup-pull.service && sudo journalctl -u machine-setup-pull --no-pager | grep -q "nothing to pull"'
check "container runs as a quadlet"      'systemctl is-active --quiet sleeper.service && sudo podman inspect sleeper --format "{{.Config.Env}}" | grep -q MACHINE_SETUP_TEST=1'
check "container's folder created"       'test -d /var/srv/sleeper'
check "container auto-updates enabled"   'systemctl is-enabled --quiet podman-auto-update.timer'

# ------------------------------------------------------------ summary
log "Summary (Fedora CoreOS $STREAM)"
printf '%s\n' "${RESULTS[@]}"
if printf '%s\n' "${RESULTS[@]}" | grep -q '^FAIL'; then
  mkdir -p "$CACHE/logs"
  cp "$WORK"/run*.log "$WORK/console.log" "$CACHE/logs/" 2>/dev/null || true
  echo "Logs saved in $CACHE/logs/"
  exit 1
fi
echo "All checks passed."
