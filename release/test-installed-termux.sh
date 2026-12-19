#!/data/data/com.termux/files/usr/bin/bash

set -euo pipefail

EXPECTED_RELEASE="${1:-}"
EXPECTED_CLINE="${2:-}"
INSTALL_BASE="${CLINE_TERMUX_INSTALL_BASE:-$PREFIX/opt/cline-termux}"
BUN_BASE="${CLINE_TERMUX_BUN_INSTALL_BASE:-$PREFIX/opt/bun-android-ffi}"
LAUNCHER="${CLINE_TERMUX_LAUNCHER_PATH:-$PREFIX/bin/cline}"

fail() {
	echo "[fail] $*" >&2
	exit 1
}

ok() {
	echo "[ok] $*"
}

read_field() {
	sed -n "s/^$2=//p" "$1" | head -n 1
}

[ -n "$EXPECTED_RELEASE" ] || fail "usage: $0 RELEASE_TAG CLI_VERSION"
[ -n "$EXPECTED_CLINE" ] || fail "usage: $0 RELEASE_TAG CLI_VERSION"
[ -n "${PREFIX:-}" ] || fail "PREFIX is not set; run this inside Termux"
[ "$(uname -m)" = "aarch64" ] || fail "expected aarch64 Termux"
[ -x "$LAUNCHER" ] || fail "missing launcher: $LAUNCHER"
[ -f "$INSTALL_BASE/current/VERSION" ] || fail "missing installed VERSION"
[ -x "$BUN_BASE/current/bun" ] || fail "missing Bun FFI runtime"
command -v pkill >/dev/null 2>&1 && command -v pgrep >/dev/null 2>&1 \
	|| fail "pkill and pgrep (procps) are required for the TUI and Hub smokes"

VERSION_FILE="$INSTALL_BASE/current/VERSION"
ACTUAL_RELEASE="$(read_field "$VERSION_FILE" release)"
ACTUAL_CLINE="$(read_field "$VERSION_FILE" cline)"
[ "v$ACTUAL_RELEASE" = "$EXPECTED_RELEASE" ] \
	|| fail "expected release $EXPECTED_RELEASE, found v$ACTUAL_RELEASE"
[ "$ACTUAL_CLINE" = "$EXPECTED_CLINE" ] \
	|| fail "expected Cline $EXPECTED_CLINE, found $ACTUAL_CLINE"

if dpkg --compare-versions "$EXPECTED_CLINE" ge 3.0.43; then
	[ -f "$INSTALL_BASE/current/cline-node-wrapper.cjs" ] \
		|| fail "missing upstream Node launcher"
	[ -f "$INSTALL_BASE/current/ca-certs.cjs" ] \
		|| fail "missing upstream certificate helper"
	[ -x "$INSTALL_BASE/current/run-cline-termux.sh" ] \
		|| fail "missing Termux runtime adapter"
	mkdir -p "$HOME/tmp"
	CA_TEST_DIR="$(mktemp -d "$HOME/tmp/cline-termux-ca.XXXXXX")"
	ACTUAL_VERSION="$(CLINE_DIR="$CA_TEST_DIR" "$LAUNCHER" --version)"
	[ -s "$CA_TEST_DIR/cli-node-extra-ca-certs.pem" ] \
		|| fail "launcher did not create a managed OS trust bundle"
	rm -rf "$CA_TEST_DIR"
	CA_TEST_DIR=""
	[ "$ACTUAL_VERSION" = "$EXPECTED_CLINE" ] \
		|| fail "cline --version did not report $EXPECTED_CLINE"
	ok "Node launcher harvested the Termux OS trust store"
else
	[ "$($LAUNCHER --version)" = "$EXPECTED_CLINE" ] \
		|| fail "cline --version did not report $EXPECTED_CLINE"
fi
$LAUNCHER --help >/dev/null
ok "CLI metadata, version, and help"

[ -f "$INSTALL_BASE/current/node_modules/@opentui/core-android-arm64/VERSION" ] \
	|| fail "the packaged OpenTUI native library has no VERSION provenance; it is not the genuine Bionic build"
ok "Packaged OpenTUI native library carries build provenance"

(
	cd "$INSTALL_BASE/current"
	"$BUN_BASE/current/bun" -e '
import { dlopen } from "bun:ffi"
const lib = dlopen(
  "./node_modules/@opentui/core-android-arm64/libopentui.so",
  { createRenderer: { args: ["u32", "u32", "u8", "u8", "ptr"], returns: "ptr" } },
)
if (!lib.symbols.createRenderer) process.exit(1)
' >/dev/null
)
ok "Bun FFI loads the packaged OpenTUI renderer"

# A dlopen probe is not a render test. Drive the real render path through
# @opentui/core: memory output plus the NativeSpanFeed callback backend.
# The script must live inside the bundle: Bun resolves imports from the
# script's directory and would otherwise auto-install an unpatched OpenTUI
# from the registry. --no-install makes any such fallback fail loudly.
RENDER_SMOKE="$(mktemp "$INSTALL_BASE/current/.render-smoke.XXXXXX.mjs")"
cat > "$RENDER_SMOKE" <<'RENDER'
const { TextRenderable } = await import("@opentui/core")
const { createTestRenderer } = await import("@opentui/core/testing")
for (const bufferedOutput of ["memory", "stdout"]) {
  const marker = `render-${bufferedOutput}`
  const { renderer, renderOnce, captureCharFrame, flush } = await createTestRenderer({
    width: 60,
    height: 8,
    bufferedOutput,
  })
  const text = new TextRenderable(renderer, { id: "smoke", content: marker })
  renderer.root.add(text)
  await renderOnce()
  await flush()
  if (!captureCharFrame().includes(marker)) {
    console.error(`no rendered frame for ${bufferedOutput} output`)
    process.exit(1)
  }
}
process.exit(0)
RENDER
(
	cd "$INSTALL_BASE/current"
	"$BUN_BASE/current/bun" --no-install "$RENDER_SMOKE" >/dev/null
) || {
	rm -f "$RENDER_SMOKE"
	fail "OpenTUI did not render real frames through the packaged native library"
}
rm -f "$RENDER_SMOKE"
ok "OpenTUI rendered real frames through the packaged native library"

rg -q --glob 'index-*.js' \
	'process\.platform === "linux" \|\| process\.platform === "android"' \
	"$INSTALL_BASE/current/node_modules/@opentui/core" \
	|| fail "OpenTUI Android renderer-thread patch missing from install"
ok "OpenTUI disables renderer threading on Android"

command -v script >/dev/null 2>&1 || fail "script is required for the TUI PTY smoke"
command -v timeout >/dev/null 2>&1 || fail "timeout is required for the TUI PTY smoke"
mkdir -p "$HOME/tmp"
LOG_FILE="$(mktemp "$HOME/tmp/cline-termux-tui.XXXXXX")"
RUNTIME_DIR="$(realpath "$INSTALL_BASE/current")"
# The launcher's runtime flags sit between the runtime and index.js (and on the
# Tab S7+ termux-exec repeats the executable path), so allow any arguments
# there. The smoke starts its TUI from the real release path, a user's own
# session runs from `current`, so this never matches theirs.
TUI_PROCESS_PATTERN="^$BUN_BASE/current/bun( [^ ]+)* $RUNTIME_DIR/index\.js --tui$"
stop_tui_smoke() {
	pkill -TERM -f "$TUI_PROCESS_PATTERN" 2>/dev/null || true
	sleep 1
	pkill -KILL -f "$TUI_PROCESS_PATTERN" 2>/dev/null || true
}
LAUNCH_SCRATCH=""
LAUNCH_DIR=""
# The acceptance Hub gets its own data directory and port, so it neither meets
# nor stops a Hub the user already runs.
ACCEPTANCE_HUB_PORT=25496
HUB_HOME=""
HUB_STARTED=0
acceptance_hub() {
	timeout 60 env CLINE_DIR="$HUB_HOME" CLINE_HUB_PORT="$ACCEPTANCE_HUB_PORT" \
		CLINE_NO_AUTO_UPDATE=1 "$LAUNCHER" hub "$@"
}
# `hub stop` only reaches a daemon through the discovery record in its data
# directory. A daemon that outlived a failed `hub start` (it keeps booting after
# the CLI's 15 s wait) or a killed run has none we can read, yet it holds the
# port for good and fails every later attempt. Match it by command line
# instead: an entry.js daemon on the acceptance port, never the user's Hub.
kill_acceptance_hub() {
	local pattern="/entry\.js .* --port $ACCEPTANCE_HUB_PORT "
	pgrep -f -- "$pattern" >/dev/null 2>&1 || return 0
	pkill -TERM -f -- "$pattern" 2>/dev/null || true
	for _ in 1 2 3 4 5; do
		pgrep -f -- "$pattern" >/dev/null 2>&1 || return 0
		sleep 1
	done
	pkill -KILL -f -- "$pattern" 2>/dev/null || true
}
cleanup() {
	stop_tui_smoke
	if [ "$HUB_STARTED" = 1 ]; then
		acceptance_hub stop >/dev/null 2>&1 || true
	fi
	kill_acceptance_hub
	[ -z "$HUB_HOME" ] || rm -rf "$HUB_HOME"
	[ -z "$LAUNCH_SCRATCH" ] || rm -rf "$LAUNCH_SCRATCH"
	rm -f "$LOG_FILE"
}
trap cleanup EXIT

# A plain Bun reads bunfig.toml from the folder it starts in, and a `preload`
# there runs before any Cline code. From 3.0.75-termux.2 the launcher gives
# Bun its own config instead (run-cline-termux.sh), and Cline hands the same
# flags to the copies of the runtime it starts. Check that with a harmless
# preload that only records which process loaded it; the Hub check below
# starts its daemon from the same folder. This sits before the TUI smoke so
# that a device with no sign-in, which cannot pass that step, still runs it.
if dpkg --compare-versions "${EXPECTED_RELEASE#v}" ge 3.0.75-termux.2; then
	[ -f "$RUNTIME_DIR/cline-termux-runtime.toml" ] \
		|| fail "missing the launcher's own Bun config: $RUNTIME_DIR/cline-termux-runtime.toml"
	LAUNCH_SCRATCH="$(mktemp -d "$HOME/tmp/cline-termux-launch.XXXXXX")"
	LAUNCH_DIR="$LAUNCH_SCRATCH/folder"
	mkdir -p "$LAUNCH_DIR" "$LAUNCH_SCRATCH/home"
	printf 'preload = ["./preload.js"]\n' > "$LAUNCH_DIR/bunfig.toml"
	printf '%s\n' \
		'require("node:fs").appendFileSync("./preload-ran", process.argv.slice(1, 4).join(" ") + "\n");' \
		> "$LAUNCH_DIR/preload.js"
	# Control first: started without the launcher, this runtime loads the
	# folder's bunfig.toml. If it does not, the checks would pass without
	# showing anything, so the control has to succeed too.
	# (The cache path keeps this direct start from filling ~/.bun.)
	(
		cd "$LAUNCH_DIR" \
			&& CLINE_DIR="$LAUNCH_SCRATCH/home" CLINE_NO_AUTO_UPDATE=1 \
				BUN_RUNTIME_TRANSPILER_CACHE_PATH="$RUNTIME_DIR/.transpiler-cache" \
				"$BUN_BASE/current/bun" "$RUNTIME_DIR/index.js" --version
	) > "$LAUNCH_SCRATCH/control.log" 2>&1 || true
	[ -e "$LAUNCH_DIR/preload-ran" ] || {
		tail -n 5 "$LAUNCH_SCRATCH/control.log" >&2 || true
		fail "the bare runtime did not load the launch folder's bunfig.toml, so the checks on the launcher would show nothing"
	}
	rm -f "$LAUNCH_DIR/preload-ran"
	(
		cd "$LAUNCH_DIR" \
			&& CLINE_DIR="$LAUNCH_SCRATCH/home" CLINE_NO_AUTO_UPDATE=1 "$LAUNCHER" --version >/dev/null
	) || fail "cline --version failed when started from a folder with its own bunfig.toml"
	[ ! -e "$LAUNCH_DIR/preload-ran" ] \
		|| fail "cline loaded bunfig.toml from its launch folder: $(tr '\n' ';' < "$LAUNCH_DIR/preload-ran")"
	ok "cline ignores a bunfig.toml in its launch folder (the bare runtime loads it)"
fi

set +e
(sleep 7) | timeout 7 script -q -c \
	"stty cols 80 rows 24; env TERM=xterm-256color COLORTERM=truecolor CLINE_NO_AUTO_UPDATE=1 CLINE_TRUST_WORKSPACE=1 CLINE_TERMUX_BUN=$BUN_BASE/current/bun CLINE_TERMUX_HOME=$RUNTIME_DIR $LAUNCHER --tui" \
	/dev/null >"$LOG_FILE" 2>&1
PTY_STATUS=$?
set -e
# Whatever still runs this release's TUI when the smoke ends, found by a looser
# pattern than the one stop_tui_smoke kills by: a command-line shape that ever
# slips past that one then fails here instead of staying on the device. Only
# these processes are checked afterwards, so the TUI of a second acceptance
# run that starts in the meantime does not fail this one.
TUI_SMOKE_PIDS="$(pgrep -f -- " $RUNTIME_DIR/index\.js --tui$" 2>/dev/null || true)"
stop_tui_smoke
tui_smoke_survivor() {
	local pid
	for pid in $TUI_SMOKE_PIDS; do
		if kill -0 "$pid" 2>/dev/null; then
			printf '%s\n' "$pid"
			return 0
		fi
	done
	return 1
}
for _ in 1 2 3 4 5; do
	tui_smoke_survivor >/dev/null || break
	sleep 1
done
if TUI_SURVIVOR="$(tui_smoke_survivor)"; then
	fail "the TUI smoke left a process behind: $(ps -o pid=,args= -p "$TUI_SURVIVOR" 2>/dev/null | head -n 1)"
fi
case "$PTY_STATUS" in
	0|124|137) ;;
	*) fail "packaged TUI exited unexpectedly with status $PTY_STATUS" ;;
esac
[ "$(wc -c < "$LOG_FILE")" -gt 1000 ] || fail "packaged TUI produced no rendered frame"
rg -a -q 'What can I do for you\?' "$LOG_FILE" \
	|| fail "packaged TUI did not render its input screen"
if rg -a -qi \
	'Cannot find package|dlopen failed|error while loading shared libraries|BindingError|Renderer not found' \
	"$LOG_FILE"; then
	fail "packaged TUI reported a module or native-library load failure"
fi
ok "packaged TUI rendered its input screen in a pseudo-terminal"

# The Hub daemon is spawned as `<runtime> [flags] <release>/entry.js`, with
# its workspace as its folder. Releases before 3.0.68-termux.2 shipped no
# entry.js, so every start failed and the CLI quietly ran in-process. From
# then on a Hub must start from this exact release and stop again. That check
# is isolated; the TUI smoke above, like any TUI session, may still leave the
# user's own auto-started Hub running. Where the launch-folder check above
# ran, the daemon starts with that folder as its workspace.
if dpkg --compare-versions "${EXPECTED_RELEASE#v}" ge 3.0.68-termux.2; then
	[ -f "$RUNTIME_DIR/entry.js" ] || fail "missing Hub daemon entry: $RUNTIME_DIR/entry.js"
	HUB_HOME="$(mktemp -d "$HOME/tmp/cline-termux-hub.XXXXXX")"
	kill_acceptance_hub
	HUB_STARTED=1
	HUB_URL="$(cd "${LAUNCH_DIR:-$PWD}" && acceptance_hub start | tail -n 1)" || {
		tail -n 20 "$HUB_HOME/data/logs/hub-daemon.log" >&2 || true
		fail "cline hub start did not bring up a Hub"
	}
	[ "$HUB_URL" = "ws://127.0.0.1:$ACCEPTANCE_HUB_PORT/hub" ] \
		|| fail "cline hub start reported an unexpected URL: ${HUB_URL:-<empty>}"
	HUB_STATUS="$(acceptance_hub status)"
	HUB_PID="$(printf '%s\n' "$HUB_STATUS" | sed -n 's/.*"running":true.*"pid":\([0-9][0-9]*\).*/\1/p')"
	[ -n "$HUB_PID" ] && [ -r "/proc/$HUB_PID/cmdline" ] \
		|| fail "cline hub status reported no live Hub process: $HUB_STATUS"
	# The daemon's argv is `<bun> <entry.js> --cwd ...` on the S25U, but on the
	# Tab S7+ termux-exec runs it through the linker and the executable path
	# appears twice (`<bun> <bun> <entry.js> ...`), so take the entry.js
	# argument wherever it sits instead of a fixed position.
	HUB_ENTRY="$(tr '\0' '\n' < "/proc/$HUB_PID/cmdline" | grep -m1 '/entry\.js$' || true)"
	[ "$(realpath "$HUB_ENTRY" 2>/dev/null)" = "$RUNTIME_DIR/entry.js" ] \
		|| fail "the running Hub (pid $HUB_PID, entry ${HUB_ENTRY:-?}) is not this release's daemon"
	if [ -n "$LAUNCH_DIR" ]; then
		HUB_CONFIG="$(tr '\0' '\n' < "/proc/$HUB_PID/cmdline" | sed -n 's/^--config=//p' | head -n 1)"
		[ "$(realpath "${HUB_CONFIG:-/nonexistent}" 2>/dev/null)" = "$RUNTIME_DIR/cline-termux-runtime.toml" ] \
			|| fail "the running Hub (pid $HUB_PID) was not started with this release's Bun config: ${HUB_CONFIG:-<no --config flag>}"
		tr '\0' '\n' < "/proc/$HUB_PID/cmdline" | grep -Fxq -- '--no-env-file' \
			|| fail "the running Hub (pid $HUB_PID) was started without --no-env-file"
		[ ! -e "$LAUNCH_DIR/preload-ran" ] \
			|| fail "the Hub daemon loaded bunfig.toml from its workspace: $(tr '\n' ';' < "$LAUNCH_DIR/preload-ran")"
		ok "Hub daemon runs with the launcher's flags and ignores its workspace's bunfig.toml"
	fi
	HUB_STOP="$(acceptance_hub stop)"
	printf '%s\n' "$HUB_STOP" | rg -q '"stopped":true' \
		|| fail "cline hub stop did not stop the Hub: $HUB_STOP"
	# `hub stop` returns on the shutdown acknowledgement, not on process exit;
	# make sure the daemon is really gone before its data directory goes.
	for _ in 1 2 3 4 5 6 7 8 9 10; do
		kill -0 "$HUB_PID" 2>/dev/null || break
		sleep 1
	done
	! kill -0 "$HUB_PID" 2>/dev/null \
		|| fail "the Hub (pid $HUB_PID) is still alive 10 s after cline hub stop"
	HUB_STARTED=0
	ok "Hub daemon starts from this release and stops cleanly"
fi

ok "Installed candidate acceptance passed for $EXPECTED_RELEASE"
