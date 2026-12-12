#!/bin/bash
# Downloads Spindle's source, builds it on this Mac and installs it:
#   curl -fsSL https://raw.githubusercontent.com/alexandre2004costa/Spindle/main/install.sh | bash
# Options (environment): SPINDLE_DIR = install folder, SPINDLE_NO_OPEN=1 = don't open it afterwards.
set -euo pipefail

main() {
  local url="${SPINDLE_URL:-https://github.com/alexandre2004costa/Spindle/archive/refs/heads/main.tar.gz}"
  fail() { echo; echo "✗ $*" >&2; exit 1; }

  [ "$(uname -s)" = Darwin ] || fail "Spindle only runs on a Mac."
  local os; os=$(sw_vers -productVersion)
  [ "${os%%.*}" -ge 14 ] || fail "Spindle needs macOS 14 or newer; this Mac has $os."

  if ! xcode-select -p >/dev/null 2>&1; then
    xcode-select --install >/dev/null 2>&1 || true
    fail "Apple's free command line tools are needed. Click Install in the window that just
  opened, wait for it to finish, then run this same command again."
  fi
  xcrun --find swift >/dev/null 2>&1 || fail "Swift wasn't found. Run: xcode-select --install"

  local dir="${SPINDLE_DIR:-/Applications}"
  if [ ! -w "$dir" ]; then dir="$HOME/Applications"; mkdir -p "$dir"; fi
  local app="$dir/Spindle.app"

  TMP=$(mktemp -d)
  trap 'rm -rf "$TMP"' EXIT

  echo "→ Downloading Spindle (about 45 MB)…"
  curl -fL --progress-bar "$url" -o "$TMP/spindle.tar.gz" || fail "Download failed. Check the internet connection."
  mkdir "$TMP/src"
  tar -xzf "$TMP/spindle.tar.gz" -C "$TMP/src" --strip-components 1

  echo "→ Building it for this Mac (a few minutes)…"
  if ! (cd "$TMP/src" && ./build.sh) >"$TMP/build.log" 2>&1 </dev/null; then
    cp "$TMP/build.log" "$HOME/spindle-build.log"
    grep -E "error:" "$TMP/build.log" | head -10 >&2 || true
    fail "The build failed on macOS $os. Please send the file $HOME/spindle-build.log"
  fi

  echo "→ Installing to ${dir}…"
  pkill -f "^$app/Contents/MacOS/Spindle" 2>/dev/null || true
  rm -rf "$app"
  cp -R "$TMP/src/build/Spindle.app" "$app"

  echo "✓ Installed. Look for the record icon in the menu bar."
  [ -n "${SPINDLE_NO_OPEN:-}" ] || open "$app"
}

main "$@"
