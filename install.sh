#!/bin/sh
# install.sh — put open-computer-use on this Mac for coding agents. Idempotent.
#
#   1. `open-computer-use`, one Swift executable compiled from this checkout
#   2. on PATH as ~/.local/bin/open-computer-use, which runs this checkout's build
#   3. the skill, into every agent skill directory that exists
#
# Re-run after moving this repository: the command lives in it.
#
# Piped from curl there is no checkout beside the script: it puts the latest release (or
# the tag given with `sh -s -- vX.Y.Z`) in ~/.local/share/open-computer-use/repo and runs
# that release's install.sh. Rerunning it is the update.
#
#   curl -fsSL https://raw.githubusercontent.com/max1874/open-computer-use/main/install.sh | sh
set -eu

case $0 in
*install.sh) ;;
*)
  url=https://github.com/max1874/open-computer-use
  tag=${1:-$(curl -fsSLI -o /dev/null -w '%{url_effective}' "$url/releases/latest")}
  tag=${tag##*/}
  case $tag in v*) ;; *) echo "install.sh: no release found" >&2; exit 1 ;; esac
  home="$HOME/.local/share/open-computer-use/repo"
  [ -d "$home/.git" ] || git clone -q "$url.git" "$home"
  git -C "$home" fetch -q --tags origin
  git -C "$home" -c advice.detachedHead=false checkout -q "$tag"
  exec "$home/install.sh"
  ;;
esac

REPO="$(cd "$(dirname "$0")" && pwd -P)"

# The launcher rebuilds when a source is newer than the binary: a `git pull` here is the update.
# Build before removing anything, so a failed build leaves the old command in place.
"$REPO/bin/open-computer-use" --version >/dev/null
if [ -f "$REPO/device-helper/Cargo.toml" ] && command -v cargo >/dev/null 2>&1; then
  cargo build --quiet --release --manifest-path "$REPO/device-helper/Cargo.toml" || \
    echo "warning: could not pre-build device-helper (physical iOS device control requires Rust with edition 2024 and crates.io access)" >&2
fi

# Versions before 0.2 were a Python package installed as a uv tool.
if command -v uv >/dev/null 2>&1 && uv tool list 2>/dev/null | grep -q '^open-computer-use '; then
  uv tool uninstall --quiet open-computer-use
fi
mkdir -p "$HOME/.local/bin"
rm -f "$HOME/.local/bin/open-computer-use"  # never write through an old link
printf '#!/bin/sh\nexec "%s/bin/open-computer-use" "$@"\n' "$REPO" > "$HOME/.local/bin/open-computer-use"
chmod +x "$HOME/.local/bin/open-computer-use"
echo "command: $HOME/.local/bin/open-computer-use ($("$REPO/bin/open-computer-use" --version))"
command -v open-computer-use >/dev/null || echo "  add ~/.local/bin to PATH"

# SKILL.md is copied, never linked: Claude Code and Codex both skip a skill whose
# SKILL.md is a symlink, silently. The skill directory itself may be a link to this
# checkout; then it is already current.
for dir in ${OCU_SKILL_DIRS:-"$HOME/.claude/skills" "$HOME/.agents/skills"}; do
  [ -d "$dir" ] || continue
  if [ ! "$dir/open-computer-use" -ef "$REPO/skills/open-computer-use" ]; then
    mkdir -p "$dir/open-computer-use"
    cp "$REPO/skills/open-computer-use/SKILL.md" "$dir/open-computer-use/SKILL.md"
  fi
  echo "skill: $dir/open-computer-use"
done

echo
echo "Once: System Settings > Privacy & Security > Accessibility, enable each app agents run in"
echo "(the terminal, Codex), then restart it. Check with: open-computer-use status"
