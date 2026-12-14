#!/usr/bin/env bash
# shellcheck disable=SC2016,SC2088  # checks are single-quoted on purpose; the container's shell expands them
# Runs the wsl profile in a throwaway Fedora container, the closest thing to
# the Fedora WSL distro that CI can run, and checks the result.
#
#   tests/wsl-test.sh [--image docker.io/library/fedora:42]
#                     [--github-user <you>] [--dotfiles-version <ref>]
#
# 1. Starts Fedora with a user that has passwordless sudo, like a WSL user.
# 2. Runs ./bootstrap.sh --profile wsl, then the playbook again and a dry run,
#    expecting changed=0.
# 3. Checks each tool.
# Needs docker or podman.
set -uo pipefail

cd "$(dirname "$0")/.." || exit 1
IMAGE=docker.io/library/fedora:42   # keep in step with $WslDistro in windows/bootstrap.ps1
GITHUB_USER=""
DOTFILES_VERSION=HEAD
while [ $# -gt 0 ]; do
  case "$1" in
    --image) IMAGE="$2"; shift 2 ;;
    --github-user) GITHUB_USER="$2"; shift 2 ;;
    --dotfiles-version) DOTFILES_VERSION="$2"; shift 2 ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
  esac
done

ENGINE="$(command -v docker || command -v podman)" || { echo "Needs docker or podman." >&2; exit 1; }
WORK="${RUNNER_TEMP:-/tmp}/wsl-test"
mkdir -p "$WORK"
NAME="machine-setup-wsl-test-$$"

log() { printf '\n\033[1;34m==> %s\033[0m\n' "$*"; }
RESULTS=()
pass() { RESULTS+=("PASS  $1"); printf '\033[32mPASS\033[0m  %s\n' "$1"; }
fail() { RESULTS+=("FAIL  $1"); printf '\033[31mFAIL\033[0m  %s\n' "$1"; }
# Runs a command as the test user in a login shell, from the checkout.
as_user() { "$ENGINE" exec -u tester -w /home/tester/machine-setup "$NAME" bash -lc "$*"; }
check() { local name="$1"; shift; if as_user "$@" >/dev/null 2>&1; then pass "$name"; else fail "$name"; fi; }
clean_run() { grep -Eq 'localhost +: ok=[0-9]+ +changed=0 +unreachable=0 +failed=0' "$1"; }

cleanup() { "$ENGINE" rm -f "$NAME" >/dev/null 2>&1 || true; }
trap cleanup EXIT

log "Starting $IMAGE"
"$ENGINE" run -d --name "$NAME" "$IMAGE" sleep infinity >/dev/null || exit 1
# The WSL image comes with sudo and a user in wheel; the container image doesn't.
"$ENGINE" exec "$NAME" bash -c '
  set -e
  dnf install -y -q sudo shadow-utils
  useradd -m -G wheel tester
  echo "tester ALL=(ALL) NOPASSWD: ALL" > /etc/sudoers.d/tester
' || exit 1
"$ENGINE" cp . "$NAME:/home/tester/machine-setup" || exit 1
"$ENGINE" exec "$NAME" chown -R tester: /home/tester/machine-setup || exit 1

ARGS="--profile wsl"
PB_ARGS="-e profile=wsl"
if [ -n "$GITHUB_USER" ]; then
  ARGS="$ARGS -e github_user=$GITHUB_USER -e dotfiles_version=$DOTFILES_VERSION"
  PB_ARGS="$PB_ARGS -e github_user=$GITHUB_USER -e dotfiles_version=$DOTFILES_VERSION"
fi

log "Run 1: ./bootstrap.sh $ARGS"
if as_user "./bootstrap.sh $ARGS" 2>&1 | tee "$WORK/run1.log"; then
  pass "bootstrap.sh completed"
else
  fail "bootstrap.sh completed"
fi

log "Run 2: the playbook again (should change nothing)"
as_user "ansible-playbook site.yml $PB_ARGS" 2>&1 | tee "$WORK/run2.log" || true
if clean_run "$WORK/run2.log"; then
  pass "second run reports changed=0 failed=0"
else
  fail "second run reports changed=0 failed=0"
fi

log "Run 3: bootstrap.sh --dry-run (should report no changes)"
as_user "./bootstrap.sh --dry-run $ARGS" 2>&1 | tee "$WORK/run3.log" || true
if clean_run "$WORK/run3.log"; then
  pass "dry run reports changed=0 failed=0"
else
  fail "dry run reports changed=0 failed=0"
fi

log "Checking the result"
check "git, gh, vim installed"           'command -v git && command -v gh && command -v vim'
check "fzf, bat, btop, eza, delta installed" 'command -v fzf && command -v bat && command -v btop && command -v eza && command -v delta'
check "zsh is the login shell"           'getent passwd tester | grep -q "/zsh$"'
check "antidote loads in zsh"            "zsh -ic 'type antidote'"
check "Claude Code installed"            '~/.local/bin/claude --version'
check "vim-plug and plugins installed"   '[ -f ~/.vim/autoload/plug.vim ] && [ -d ~/.vim/plugged/vim-surround ]'
check "mise and uv installed"            '~/.local/bin/mise which uv'
check "git uses delta"                   '[ "$(git config --global core.pager)" = delta ]'
check "gh logs in for git"               '[ "$(git config --global credential.https://github.com.helper)" = "!gh auth git-credential" ]'
check "SSH key created"                  '[ -f ~/.ssh/id_ed25519.pub ]'
# (A Ghostty config linked from your dotfiles is fine; the ghostty role's own isn't.)
check "no Flatpak or desktop setup"      '! command -v flatpak && [ ! -e ~/.local/share/JetBrains/Toolbox ] && { [ ! -e ~/.config/ghostty/config ] || [ -L ~/.config/ghostty/config ]; }'

log "Summary"
printf '%s\n' "${RESULTS[@]}"
if printf '%s\n' "${RESULTS[@]}" | grep -q '^FAIL'; then
  exit 1
fi
