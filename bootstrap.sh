#!/usr/bin/env bash
# Fresh-machine setup for Fedora Sway Atomic, Fedora CoreOS, macOS or the
# Fedora WSL distro on Windows.
#   ./bootstrap.sh                 # from a checkout of this repo
#   REPO_URL=https://github.com/<you>/machine-setup.git bash <(curl -fsSL <raw URL of this file>)
#   ./bootstrap.sh --profile server [--headless]   # server profile
#   ./bootstrap.sh --profile coreos                # Fedora CoreOS server (coreos/)
#   ./bootstrap.sh --profile wsl                   # Fedora WSL (picked automatically there)
#   ./bootstrap.sh --dry-run       # show what would change, change nothing
# Extra args go to ansible-playbook, e.g.  ./bootstrap.sh --tags packages
set -euo pipefail

# Our own options; everything else is passed through to ansible-playbook.
PROFILE=""
GUI=""
DRY_RUN=""
ARGS=()
while [ $# -gt 0 ]; do
  case "$1" in
    --profile) PROFILE="${2:?--profile needs desktop, server, coreos or wsl}"; shift 2 ;;
    --profile=*) PROFILE="${1#*=}"; shift ;;
    --server) PROFILE=server; shift ;;
    --gui) GUI=true; shift ;;
    --headless) GUI=false; shift ;;
    --dry-run|--check) DRY_RUN=1; shift ;;
    *) ARGS+=("$1"); shift ;;
  esac
done
# Inside WSL the wsl profile is the only one that fits.
if [ -z "$PROFILE" ]; then
  if grep -qiE 'microsoft|wsl' /proc/sys/kernel/osrelease 2>/dev/null; then PROFILE=wsl; else PROFILE=desktop; fi
fi
case "$PROFILE" in desktop|server|coreos|wsl) ;; *) echo "--profile must be desktop, server, coreos or wsl" >&2; exit 2 ;; esac
# CoreOS machines and WSL are always headless (WSL's GUI apps are Windows').
case "$PROFILE" in coreos|wsl) GUI=false ;; esac
ARGS=(-e "profile=$PROFILE" ${GUI:+-e "machine_gui=$GUI"} ${DRY_RUN:+--check --diff} ${ARGS[@]+"${ARGS[@]}"})
set -- "${ARGS[@]}"

# True when there is a terminal to ask questions on (not in CI or ssh with no tty).
have_tty() { (exec </dev/tty) 2>/dev/null; }

REPO_URL="${REPO_URL:-}"   # only needed when not run from a checkout
DEST="${DEST:-$HOME/machine-setup}"

if [ "$(id -u)" -eq 0 ]; then
  echo "Run this as your normal user, not root. You'll be asked for your password." >&2
  exit 1
fi

OS="$(uname -s)"
echo "==> Installing git and Ansible"
if [ "$OS" = "Darwin" ]; then
  if ! command -v brew >/dev/null 2>&1; then
    # Official installer; also installs the Xcode Command Line Tools.
    /bin/bash -c "$(curl -fsSL https://raw.githubusercontent.com/Homebrew/install/HEAD/install.sh)"
  fi
  for b in /opt/homebrew/bin/brew /usr/local/bin/brew; do
    [ -x "$b" ] && eval "$("$b" shellenv)" && break
  done
  brew install git ansible
elif [ "$PROFILE" = wsl ]; then
  # Plain Fedora (the WSL distro): no image, so packages come from dnf, once
  # the checkout (and wsl/packages.txt) is in place below.
  [ -f /etc/fedora-release ] || { echo "The wsl profile is for the Fedora WSL distro." >&2; exit 1; }
  command -v git >/dev/null 2>&1 || sudo dnf install -y git
elif [ -e /run/ostree-booted ]; then
  # Fedora Sway Atomic or CoreOS: Ansible comes with this repo's image (switched to below).
  command -v git >/dev/null 2>&1 || { echo "git is missing; is this Fedora Sway Atomic or CoreOS?" >&2; exit 1; }
else
  echo "On Linux this setup is for Fedora Sway Atomic (https://fedoraproject.org/atomic-desktops/sway/)" >&2
  echo "or Fedora CoreOS (see coreos/machine.bu), or Fedora in WSL (--profile wsl)." >&2
  echo "Install it, then run this again." >&2
  exit 1
fi

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" 2>/dev/null && pwd || true)"
if [ -n "$SCRIPT_DIR" ] && [ -f "$SCRIPT_DIR/site.yml" ]; then
  DEST="$SCRIPT_DIR"   # already running from a checkout
  echo "==> Using the checkout in $DEST"
elif [ -d "$DEST/.git" ]; then
  echo "==> Updating $DEST"
  git -C "$DEST" pull --ff-only
else
  if [ -z "$REPO_URL" ]; then
    echo "Run this from a clone of the repo, or set REPO_URL=https://github.com/<you>/machine-setup.git" >&2
    exit 1
  fi
  echo "==> Cloning into $DEST"
  git clone "$REPO_URL" "$DEST"
fi
cd "$DEST"

# --- Fedora WSL: packages from dnf -------------------------------------------
if [ "$PROFILE" = wsl ]; then
  mapfile -t wsl_packages < <(sed -e 's/#.*//' -e 's/[[:space:]]//g' -e '/^$/d' wsl/packages.txt)
  if [ -n "$DRY_RUN" ]; then
    echo "==> Dry run: would install with dnf: ${wsl_packages[*]}"
  elif ! rpm -q "${wsl_packages[@]}" >/dev/null 2>&1; then
    echo "==> Installing packages with dnf"
    sudo dnf install -y "${wsl_packages[@]}"
  fi
fi

# --- Fedora Sway Atomic / CoreOS: switch to this repo's image ------------------
# The image (bootc/) brings the packages and system settings. Its address
# comes from this checkout's GitHub owner, or MACHINE_SETUP_IMAGE.
# (A CoreOS machine set up from coreos/machine.bu is on it already.)
if [ "$OS" != Darwin ] && [ "$PROFILE" != wsl ]; then
  owner="$(git remote get-url origin 2>/dev/null | sed -nE 's#.*github\.com[:/]([^/]+)/.*#\1#p' | tr "[:upper:]" "[:lower:]" || true)"
  if [ "$PROFILE" = coreos ]; then IMAGE_NAME=machine-setup-coreos; else IMAGE_NAME=machine-setup-sway; fi
  IMAGE="${MACHINE_SETUP_IMAGE:-ghcr.io/$owner/$IMAGE_NAME}"
  # NVIDIA graphics (PCI vendor 10de, display class 03xx) get the image with
  # NVIDIA's driver built in.
  nvidia=""
  for dev in /sys/bus/pci/devices/*; do
    if [ "$(cat "$dev/vendor" 2>/dev/null)" = 0x10de ] && grep -q '^0x03' "$dev/class" 2>/dev/null; then nvidia=1; fi
  done
  if [ "$PROFILE" = coreos ]; then TAG=stable
  elif [ "$PROFILE" = server ]; then TAG=server
  elif [ -n "$nvidia" ]; then TAG=desktop-nvidia
  else TAG=desktop; fi
  current="$(rpm-ostree status --booted --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["deployments"][0].get("container-image-reference", ""))')"
  if ! command -v ansible-playbook >/dev/null 2>&1 || [[ "$current" != *"$IMAGE_NAME"* ]]; then
    if [ -n "$DRY_RUN" ]; then
      echo "==> Dry run: would switch this machine to $IMAGE:$TAG"
      exit 0
    fi
    [ -n "$owner" ] || [ -n "${MACHINE_SETUP_IMAGE:-}" ] || { echo "Set MACHINE_SETUP_IMAGE=ghcr.io/<you>/$IMAGE_NAME" >&2; exit 1; }
    # The images are private on GHCR, so the machine needs a token to download
    # them, now and for every update. It's saved in /etc/ostree/auth.json
    # (root only), where rpm-ostree and bootc look for registry logins.
    if [[ "$IMAGE" == ghcr.io/* ]] && ! sudo grep -qs '"ghcr.io"' /etc/ostree/auth.json \
       && ! skopeo inspect --no-creds "docker://$IMAGE:$TAG" >/dev/null 2>&1; then
      token="${MACHINE_SETUP_GHCR_TOKEN:-}"
      if [ -z "$token" ]; then
        if ! have_tty; then
          echo "The image is private: set MACHINE_SETUP_GHCR_TOKEN to a GitHub token with read:packages." >&2
          exit 1
        fi
        echo "==> The image is private, so this machine needs a GitHub token to download it."
        echo "    Create a classic token with only the read:packages scope at"
        echo "    https://github.com/settings/tokens/new?scopes=read:packages&description=$(hostname)"
        read -rsp "    Paste it here: " token </dev/tty; echo
      fi
      printf '%s' "$token" | sudo podman login --authfile /etc/ostree/auth.json \
        --username "${MACHINE_SETUP_GHCR_USER:-${owner:-token}}" --password-stdin ghcr.io
      sudo chmod 600 /etc/ostree/auth.json
      unset token
    fi
    echo "==> Switching this machine to $IMAGE:$TAG (downloads a few GB)"
    # Stock CoreOS leaves updates to Zincati; the image turns it off.
    bypass=()
    [ "$PROFILE" = coreos ] && bypass=(--bypass-driver)
    sudo rpm-ostree rebase ${bypass[@]+"${bypass[@]}"} "ostree-unverified-registry:$IMAGE:$TAG"
    echo
    echo "==> Restart (systemctl reboot), then run ./bootstrap.sh again to finish."
    exit 0
  fi

  # Signed images (bootc/cosign.pub, see the README): the first switch above
  # can't check signatures, because the rule that says which key to trust
  # comes with the image. Once the machine runs an image that has the rule
  # for the image it tracks, track it as signed, so every update from then on
  # must carry a valid signature. Takes effect from the next restart.
  # (deployments[0] is the deployment the next restart boots.)
  next="$(rpm-ostree status --json | python3 -c 'import json,sys; print(json.load(sys.stdin)["deployments"][0].get("container-image-reference", ""))')"
  if [[ "$next" == ostree-unverified-registry:* ]]; then
    ref="${next#ostree-unverified-registry:}"
    if python3 - "${ref%:*}" <<'PY'
import json, sys
try:
    policy = json.load(open("/etc/containers/policy.json"))
except FileNotFoundError:   # no local policy, so no rule for this image
    sys.exit(1)
rule = policy.get("transports", {}).get("docker", {}).get(sys.argv[1], [])
sys.exit(0 if any(r.get("type") == "sigstoreSigned" for r in rule) else 1)
PY
    then
      if [ -n "$DRY_RUN" ]; then
        echo "==> Dry run: would switch this machine to signature-checked updates of $ref"
      else
        echo "==> Switching to signature-checked updates of $ref"
        if sudo rpm-ostree rebase "ostree-image-signed:docker://$ref"; then
          echo "    (used from the next restart)"
        else
          echo "WARNING: $ref failed its signature check, so this machine still takes" >&2
          echo "         unchecked updates. Check the Image workflow's Sign step." >&2
        fi
      fi
    fi
  fi
fi

echo "==> Installing Ansible collections"
ansible-galaxy collection install -r requirements.yml

# Read prompts from the terminal even when this script's stdin is a pipe.
# Without a terminal (CI, ssh with no tty) every question below is skipped.
run() { if have_tty; then "$@" </dev/tty; else "$@"; fi; }
ask() { local reply; read -rp "$1" reply </dev/tty; printf '%s' "$reply"; }
yaml_str() { printf "'%s'" "${1//\'/\'\'}"; }

# --- First run: personal settings -------------------------------------------
# Kept in vars/local.yml (not committed), which overrides vars/apps.yml and
# vars/server.yml. Edit it to change these, or to override anything else.
LOCAL_VARS="$DEST/vars/local.yml"
# Your git name and email can also come from MACHINE_SETUP_GIT_NAME and
# MACHINE_SETUP_GIT_EMAIL (windows/bootstrap.ps1 passes them into WSL).
if [ -z "$DRY_RUN" ] && [ ! -f "$LOCAL_VARS" ] && have_tty; then
  echo "==> First run: a few personal settings (saved in vars/local.yml)"
  # Guess the GitHub user from gh, or from the owner of this checkout's remote.
  gh_guess="$(gh api user -q .login 2>/dev/null || true)"
  if [ -z "$gh_guess" ]; then
    gh_guess="$(git remote get-url origin 2>/dev/null | sed -nE 's#.*github\.com[:/]([^/]+)/.*#\1#p')"
  fi
  if [ "$PROFILE" != desktop ] && [ "$PROFILE" != wsl ]; then
    why="its public SSH keys will be allowed to log in"
  else
    why="used for your dotfiles repo"
  fi
  github_user="$(ask "    GitHub username ($why)${gh_guess:+ [$gh_guess]}: ")"
  github_user="${github_user:-$gh_guess}"
  git_name="${MACHINE_SETUP_GIT_NAME:-}" git_email="${MACHINE_SETUP_GIT_EMAIL:-}"
  if { [ "$PROFILE" = desktop ] || [ "$PROFILE" = wsl ]; } && [ -z "$git_name$git_email" ] \
     && [ -z "$(git config --global user.name 2>/dev/null || true)" ]; then
    git_name="$(ask "    Name for git commits (Enter to skip): ")"
    git_email="$(ask "    Email for git commits (Enter to skip): ")"
  fi
  {
    echo "# Personal settings for this machine (not committed)."
    echo "# Anything from vars/apps.yml or vars/server.yml can be overridden here too."
    echo "github_user: $(yaml_str "$github_user")"
    [ -n "$git_name" ] && echo "git_user_name: $(yaml_str "$git_name")"
    [ -n "$git_email" ] && echo "git_user_email: $(yaml_str "$git_email")"
    true
  } > "$LOCAL_VARS"
fi

if [ -n "$DRY_RUN" ]; then
  echo "==> Dry run: showing what would change (nothing is changed)"
  echo "    Most useful on a machine that's already set up; on a fresh one, steps"
  echo "    that depend on earlier installs can't be previewed."
else
  echo "==> Running the playbook"
fi

if [ "$OS" = "Darwin" ]; then
  # Homebrew runs as you, but some cask installers need sudo.
  # (Skipped when sudo needs no password, e.g. a CI runner.)
  if [ -z "${MACHINE_SETUP_SUDO_PASS:-}" ] && ! { sudo -k && sudo -n true 2>/dev/null; }; then
    read -rsp "Password for sudo (used by cask installers): " MACHINE_SETUP_SUDO_PASS </dev/tty
    echo
  fi
  MACHINE_SETUP_SUDO_PASS="${MACHINE_SETUP_SUDO_PASS:-}" run ansible-playbook site.yml "$@"
elif sudo -k && sudo -n true 2>/dev/null; then
  # Passwordless sudo (e.g. a test VM): don't ask for a password.
  # (sudo -k drops the cached login from above so this tests for NOPASSWD.)
  run ansible-playbook site.yml "$@"
else
  echo "    (enter your sudo password at the BECOME password prompt)"
  run ansible-playbook site.yml -K "$@"
fi

# --- After the playbook ---------------------------------------------------------
if [ -n "$DRY_RUN" ]; then
  echo
  echo "==> Dry run finished. Lines marked 'changed' are what a real run would do."
  exit 0
fi

# Sign in to GitHub and add this machine's SSH key, so cloning and pushing
# work straight away. Adding a key needs an extra gh permission, which is
# asked for only while the key is uploaded and dropped again afterwards, so
# the saved token can't change your SSH keys.
if { [ "$PROFILE" = desktop ] || [ "$PROFILE" = wsl ]; } && have_tty && command -v gh >/dev/null 2>&1; then
  if ! gh auth status >/dev/null 2>&1; then
    echo "==> Signing in to GitHub (choose SSH)"
    run gh auth login --hostname github.com --git-protocol ssh --web || true
  fi
  KEY="$HOME/.ssh/id_ed25519.pub"
  # GitHub publishes every account's public keys at github.com/<user>.keys,
  # so check there first: if the key is already on GitHub, nothing to ask.
  key_on_github() {
    local user
    user="$(gh api user --jq .login 2>/dev/null)" || return 1
    curl -fsSL "https://github.com/$user.keys" 2>/dev/null | grep -qF "$(cut -d' ' -f2 "$KEY")"
  }
  if gh auth status >/dev/null 2>&1 && [ -f "$KEY" ] && key_on_github; then
    echo "==> This machine's SSH key is already on GitHub"
  elif gh auth status >/dev/null 2>&1 && [ -f "$KEY" ]; then
    key_scope() { gh auth status 2>&1 | grep -qE "'(admin|write):public_key'"; }
    if ! key_scope; then
      echo "==> Allowing gh to add your SSH key for a moment (approve in the browser)"
      run gh auth refresh --hostname github.com -s write:public_key || true
    fi
    if ! gh ssh-key list 2>/dev/null | grep -qF "$(cut -d' ' -f2 "$KEY")"; then
      echo "==> Adding this machine's SSH key to GitHub"
      run gh ssh-key add "$KEY" --title "$(hostname -s 2>/dev/null || hostname)" \
        || echo "    Couldn't add it; run: gh auth refresh -s write:public_key && gh ssh-key add $KEY"
    fi
    if key_scope; then
      echo "==> Removing gh's SSH key permission again (approve in the browser)"
      run gh auth refresh --hostname github.com -r write:public_key -r admin:public_key || true
    fi
  fi
fi

if [ "$PROFILE" = wsl ]; then
  cat <<'DONE'

==> Done. What's left to do by hand:
  - Close this window and open Fedora again (zsh becomes your shell).
  - Run `claude` once to sign in to Claude Code.
  - Windows apps (VS Code, IntelliJ, Tailscale...) stay on Windows: in VS Code,
    open a folder here with the WSL extension (`code .` from this shell).
DONE
elif [ "$PROFILE" = coreos ]; then
  cat <<'DONE'

==> Done. What's left to do by hand:
  - Log out and back in (zsh becomes your shell).
  - Run `claude` once to sign in to Claude Code.
  - Run `sudo tailscale up` and open the link it prints to add this machine to
    your tailnet (skip if you set tailscale_authkey).
  - Containers: list them under `containers` in vars/coreos.yml (or
    vars/local.yml) and re-run; they run as Podman quadlets.
DONE
elif [ "$PROFILE" = server ]; then
  cat <<'DONE'

==> Done. What's left to do by hand:
  - Log out and back in (zsh becomes your shell).
  - Check you can still SSH in from your laptop with your key before closing
    this session: password logins are now off, so only keys work.
  - Run `claude` once to sign in to Claude Code.
  - Run `sudo tailscale up` and open the link it prints to add this machine to
    your tailnet (skip if you set tailscale_authkey).
  - With a GUI: it logs in to Sway automatically at boot with the screen
    locked. Connect TigerVNC Viewer to this machine's Tailscale name, port
    5900, and unlock with your Linux user name and password. Open JetBrains
    Toolbox and click Install next to IntelliJ IDEA.
DONE
else
  cat <<'DONE'

==> Done. What's left to do by hand:
  - Log out and back in (zsh becomes your shell).
  - Sign in to Chrome and Spotify (and on macOS the Claude app and Google Drive).
  - Open JetBrains Toolbox and click Install next to IntelliJ IDEA.
  - Run `claude` once in a terminal to sign in to Claude Code.
  - Sign in to Tailscale: `sudo tailscale up` on Linux, or open the Tailscale app.
  - NVIDIA with Secure Boot (once): sudo mokutil --import /etc/pki/akmods/certs/public_key.der
    then restart and confirm the key in the blue MOK screen.
DONE
  if [ -f "$HOME/.config/wayvnc/config" ]; then
    cat <<'DONE'
  - Remote desktop (Sway): while you're logged in here, connect TigerVNC
    Viewer to this machine's Tailscale name, port 5900, and log in with your
    Linux user name and password.
DONE
  fi
fi
