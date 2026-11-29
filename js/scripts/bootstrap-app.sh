#!/bin/bash
set -euo pipefail

# =============================================================================
# bootstrap-app.sh
#
# Generates the worklet package an app needs next to the WdkCore Swift package:
#
#   1. copies the pinned JavaScript toolchain of this directory (package.json and
#      package-lock.json) into <app root>/.wdk and installs it there. The folder holds a
#      .gitignore of its own, so git does not list it,
#   2. runs wdk-worklet-bundler on the app's wdk.config.js, which writes the Swift package
#      wdk-worklet next to the configuration: the bundle, the harness that starts it and the
#      native addons. BareKit comes with that package, through bare-kit-swift. The bundler
#      also adds what client-extension.js holds: the dependency on WdkCore and the
#      initializer `WdkCore()` that starts the worklet of the package.
#
# Nothing is written into this checkout. The app adds wdk-worklet as a local package; its
# module WdkWorklet brings WdkCore with it.
#
# It is the single entry point for a consumer app (called from the XcodeGen
# preGenCommand, see the README) and for this repository's tests (called
# by Scripts/test-with-frameworks.sh).
#
# Usage:
#   bootstrap-app.sh --app-root <dir> [options]
#
# Options:
#   --app-root <dir>         Root of the app. Relative paths below resolve against it.
#   --config <file>          Worklet configuration (default: wdk.config.js).
#   --core-ref <ref>         Branch, tag, version or commit this wdk-core-swift checkout must be
#                            at. Meant for the clone an app's build keeps for itself: the
#                            checkout is switched to <ref> before anything else runs.
#
# Environment:
#   WDK_REFRESH=1   Skip the up-to-date check and generate again.
#
# The worklet configuration:
#   - sets `transport: 'bare-rpc'` and `language: 'swift'`; the hosts and the engine come from
#     its `options` (`targets`, `engine`);
#   - must not have an `output` section: the package is written to wdk-worklet, next to it;
#   - may name wallet packages that are not in package.json: they are installed
#     on the fly (latest version) by the bundler's --install, into <app root>/.wdk.
#
# Repeat runs are instant and work offline: nothing is generated again while the
# configuration and the pinned toolchain are unchanged and the package is still in place.
#
# Exit status: 0 on success, 1 on any error (message on stderr).
# =============================================================================

JS_DIR="$(cd "$(dirname "$0")/.." && pwd)"
readonly JS_DIR
CORE_DIR="$(dirname "$JS_DIR")"
readonly CORE_DIR
readonly CORE_REF_FILE="$CORE_DIR/.wdk-core-ref"
# What this package adds to the client the bundler generates.
readonly CLIENT_EXTENSION="$JS_DIR/client-extension.js"
# Name of the folder, in the app root, that holds the installed toolchain.
readonly WORK_DIR_NAME=".wdk"
# Name of the folder the bundler writes the package to, next to the configuration.
readonly PACKAGE_DIR_NAME="wdk-worklet"

die() {
  echo "bootstrap-app: $*" >&2
  exit 1
}

usage() {
  sed -n '/^# Usage:/,/^# The worklet configuration:/p' "$0" | sed '$d' | sed 's/^# \{0,1\}//'
}

# Prints $1 as an absolute path, resolving a relative one against the app root.
resolve_path() {
  case "$1" in
    /*) printf '%s\n' "$1" ;;
    *)  printf '%s\n' "$APP_ROOT/$1" ;;
  esac
}

# Switches this checkout to --core-ref. No network access once the checkout is at that ref.
sync_core_ref() {
  local recorded=""
  [ -f "$CORE_REF_FILE" ] && recorded="$(cat "$CORE_REF_FILE")"
  if [ "$recorded" = "$CORE_REF" ] && [ "${WDK_REFRESH:-}" != 1 ]; then
    return 0
  fi
  [ -e "$CORE_DIR/.git" ] || die "--core-ref needs $CORE_DIR to be a git clone of wdk-core-swift"

  local changes
  changes="$(git -C "$CORE_DIR" status --porcelain --untracked-files=no | awk '{ print $NF }')"
  if [ -n "$changes" ]; then
    die "refusing to switch $CORE_DIR to '$CORE_REF': it has local changes to
$changes
--core-ref is for a clone the build manages. For your own checkout, omit --core-ref."
  fi

  echo "🔄 Switching wdk-core-swift to '$CORE_REF' ..."
  git -C "$CORE_DIR" fetch --quiet --tags --force origin '+refs/heads/*:refs/remotes/origin/*' \
    || die "could not fetch wdk-core-swift to reach '$CORE_REF' (offline?)"

  local target="" candidate
  for candidate in "origin/$CORE_REF" "refs/tags/$CORE_REF" "refs/tags/v$CORE_REF" "$CORE_REF"; do
    if target="$(git -C "$CORE_DIR" rev-parse --verify --quiet "$candidate^{commit}")"; then
      break
    fi
    target=""
  done
  [ -n "$target" ] || die "'$CORE_REF' is not a branch, tag, version or commit of wdk-core-swift"

  if [ "$(git -C "$CORE_DIR" rev-parse HEAD)" != "$target" ]; then
    git -C "$CORE_DIR" checkout --quiet --force --detach "$target"
    printf '%s\n' "$CORE_REF" > "$CORE_REF_FILE"
    # The scripts themselves may differ at the new revision: start over with them.
    exec "$0" "${ORIGINAL_ARGS[@]}"
  fi
  printf '%s\n' "$CORE_REF" > "$CORE_REF_FILE"
}

# Fails unless Node.js satisfies the bundler's `engines` range (mirrored in package.json).
check_node_version() {
  node -e '
    const [major, minor] = process.versions.node.split(".").map(Number)
    const supported = (major === 22 && minor >= 21) || (major === 24 && minor >= 9) || major > 24
    process.exit(supported ? 0 : 1)
  ' || die "Node.js $(node --version) cannot run @tetherto/wdk-worklet-bundler (needs ^22.21.0 or >=24.9.0)"
}

# Prints a digest of the pinned toolchain of this checkout.
pinned_fingerprint() {
  cat "$JS_DIR/package.json" "$JS_DIR/package-lock.json" | shasum -a 256 | cut -d' ' -f1
}

# Prints a digest of everything the package depends on.
fingerprint() {
  {
    printf 'package=%s\n' "$PACKAGE_DIR"
    cat "$CONFIG" "$JS_DIR/package.json" "$JS_DIR/package-lock.json" "$CLIENT_EXTENSION" \
      "$JS_DIR"/scripts/*.sh
  } | shasum -a 256 | cut -d' ' -f1
}

# Runs a command in the work folder.
#
# Only while the bundler and pear-wrk-wdk are git dependencies: npm records them in the lockfile
# as ssh URLs, and a machine without a GitHub ssh key cannot fetch those. They are public, so
# git is told to fetch them over https.
run_in_work_dir() {
  (
    cd "$WORK_DIR"
    GIT_CONFIG_COUNT=1 \
    GIT_CONFIG_KEY_0="url.https://github.com/.insteadOf" \
    GIT_CONFIG_VALUE_0="ssh://git@github.com/" \
      "$@"
  )
}

ORIGINAL_ARGS=("$@")
APP_ROOT=""
CONFIG="wdk.config.js"
CORE_REF=""

while [ $# -gt 0 ]; do
  case "$1" in
    --help|-h) usage; exit 0 ;;
    --app-root|--config|--core-ref)
      [ $# -ge 2 ] || die "$1 needs a value (see --help)"
      case "$1" in
        --app-root) APP_ROOT="$2" ;;
        --config)   CONFIG="$2" ;;
        --core-ref) CORE_REF="$2" ;;
      esac
      shift 2
      ;;
    *) die "unexpected argument '$1' (see --help)" ;;
  esac
done

[ -n "$APP_ROOT" ] || die "--app-root is required"
[ -d "$APP_ROOT" ] || die "--app-root '$APP_ROOT' is not a directory"
APP_ROOT="$(cd "$APP_ROOT" && pwd)"

if [ -n "$CORE_REF" ]; then
  sync_core_ref
fi

CONFIG="$(resolve_path "$CONFIG")"
[ -f "$CONFIG" ] || die "worklet configuration not found: $CONFIG"
WORK_DIR="$APP_ROOT/$WORK_DIR_NAME"
PACKAGE_DIR="$(cd "$(dirname "$CONFIG")" && pwd)/$PACKAGE_DIR_NAME"

for tool in node npm git shasum; do
  command -v "$tool" >/dev/null 2>&1 || die "'$tool' is required but was not found on PATH"
done
check_node_version

stamp="$WORK_DIR/.stamp"
if [ "${WDK_REFRESH:-}" != 1 ] && [ -f "$stamp" ] && [ "$(cat "$stamp")" = "$(fingerprint)" ] \
  && [ -f "$PACKAGE_DIR/Package.swift" ]; then
  echo "✓ Worklet package is up to date ($PACKAGE_DIR)"
  exit 0
fi

# The pinned files are copied again only when this checkout pins something else than at the last
# copy: the bundler's --install adds the wallet packages of the configuration to the copies.
mkdir -p "$WORK_DIR"
# The folder ignores itself, so the app's repository needs no rule for it.
[ -f "$WORK_DIR/.gitignore" ] || printf '*\n' > "$WORK_DIR/.gitignore"
pinned="$WORK_DIR/.pinned"
if [ ! -f "$WORK_DIR/package.json" ] || [ ! -f "$pinned" ] || [ "$(cat "$pinned")" != "$(pinned_fingerprint)" ]; then
  cp "$JS_DIR/package.json" "$JS_DIR/package-lock.json" "$WORK_DIR/"
  pinned_fingerprint > "$pinned"
fi
# SwiftPM makes the checkout of a dependency read-only, and cp keeps that on the copies, but
# npm and the bundler's --install write to them.
chmod u+w "$WORK_DIR/package.json" "$WORK_DIR/package-lock.json"

echo "📦 Installing the pinned JavaScript toolchain ..."
run_in_work_dir npm install --no-audit --no-fund --loglevel=error

log="$WORK_DIR/generate.log"
echo "🔧 Generating the worklet package ..."
if ! run_in_work_dir node_modules/.bin/wdk-worklet-bundler generate \
  --config "$CONFIG" --project-root "$WORK_DIR" --client-extension "$CLIENT_EXTENSION" \
  --install </dev/null >"$log" 2>&1; then
  tail -n 40 "$log" >&2
  die "the bundler failed (full log: $log)"
fi

if [ ! -f "$PACKAGE_DIR/Package.swift" ]; then
  die "the bundler did not write the package to $PACKAGE_DIR.
Check $CONFIG: it must not have an 'output' section (full log: $log)"
fi

fingerprint > "$stamp"

addon_count="$(find "$PACKAGE_DIR" -maxdepth 2 -name '*.xcframework' | wc -l | tr -d ' ')"
echo "✅ WDK worklet package ready"
echo "   package  $PACKAGE_DIR ($addon_count addons)"
echo "   add it to your project as a local package, link its product WdkWorklet,"
echo "   then: import WdkWorklet / let wdk = WdkCore()"
