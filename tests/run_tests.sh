#!/usr/bin/env bash
# Runs the headless diagnostics tests, then the windowed screenshot smoke test when a display is available.
# Usage: tests/run_tests.sh [--no-visual]     (GODOT=/path/to/godot to override the binary)
set -u
cd "$(dirname "$0")/.."

GODOT="${GODOT:-godot}"
ROOT="${TMPDIR:-/tmp}/garden_flight_recorder_test_logs"
rm -rf "$ROOT"
mkdir -p "$ROOT"

echo "== import =="
GARDEN_DIAG_SESSION_ROOT="$ROOT/import" "$GODOT" --headless --path . --import >/dev/null 2>&1

echo "== headless acceptance tests =="
GARDEN_DIAG_SESSION_ROOT="$ROOT/headless" "$GODOT" --headless --path . res://tests/test_diagnostics.tscn
headless_code=$?

echo "== windowed screenshot smoke =="
smoke_code=0
if [ "${1:-}" = "--no-visual" ]; then
    echo "skipped (--no-visual)"
elif [ -z "${DISPLAY:-}${WAYLAND_DISPLAY:-}" ]; then
    echo "skipped (no display)"
else
    GARDEN_DIAG_SESSION_ROOT="$ROOT/visual" "$GODOT" --path . --resolution 480x270 res://tests/screenshot_smoke.tscn
    smoke_code=$?
fi

rm -rf "$ROOT"
if [ $headless_code -eq 0 ] && [ $smoke_code -eq 0 ]; then
    echo "RUN RESULT: PASS"
    exit 0
fi
echo "RUN RESULT: FAIL (headless=$headless_code visual=$smoke_code)"
exit 1
