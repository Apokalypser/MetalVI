#!/bin/bash
# Checks the translator against the title's own shaders, offline and outside
# the repository: every console container (*.cdxil) translated natively with
# the Metal settings (victory-shader's survey example, with debug assertions,
# so the bitcode writer's own checks run), each translation through DXIL's
# validator (dxv), and with --msc through Metal Shader Converter, one
# program a process (it crashes on some). Never launches the game.
#
# usage: scripts/macos/shader-check.sh [--msc] [--jobs N] [containers dir]
#   containers dir   *.cdxil (default $METALVI_STATE_DIR/shader-check/containers).
#                    Fill it once from your dump with a warm that saves them:
#                      VICTORY_SHADER_SAVE='Z:\<that dir>' scripts/run-mac.sh \
#                        target/.../victory.exe warm --metal --no-pipelines 'Z:\<game dir>'
#   --msc            also convert each translation with metal-shaderconverter
#                    (/usr/local/bin, Apple's installer), 30 s a program
#   --jobs N         parallel checks (default: logical cores)
#   WINE_ROOT / GPTK_ROOT as for scripts/run-mac.sh (default: GameHub's)
#   METALVI_STATE_DIR   where DXC, the build and the reports go
#                       (default ~/.local/state/metalvi)
# Writes <state>/shader-check/<time>/report.tsv (program, step, result,
# message) and prints a summary; exit 1 if anything failed that is not
# known to be expected. Mesh programs over 32 KiB of outputs on their own
# are expected: pipeline::host trims them against their pixel program.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
STATE_ROOT="${METALVI_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/metalvi}"
case "$STATE_ROOT/" in
  "$REPO_ROOT"/*) echo "error: $STATE_ROOT must be outside the repository" >&2; exit 1 ;;
esac
wine_path() { printf 'Z:%s' "${1//\//\\}"; }

# One program a process (xargs calls back): `--dxv-one FILE`, `--msc-one FILE`.
if [[ "${1:-}" == "--dxv-one" ]]; then
  f="$2" name="$(basename "$2" .dxil)"
  for _ in 1 2; do # a second try: a Wine start under load now and then prints nothing
    out="$("$SCRIPT_DIR/../run-mac.sh" "$DXV" "$(wine_path "$f")" 2>&1 | tr -d '\r' || true)"
    if grep -q 'Validation succeeded' <<<"$out"; then printf '%s\tdxv\tok\t\n' "$name"; exit 0; fi
    why="$(grep -m1 'error:' <<<"$out" | cut -c1-200 || true)"
    [[ -n "$why" ]] && break
  done
  printf '%s\tdxv\tFAIL\t%s\n' "$name" "${why:-no output}"
  exit 0
fi
if [[ "${1:-}" == "--msc-one" ]]; then
  f="$2" name="$(basename "$2" .dxil)"
  out="$(perl -e 'alarm shift; exec @ARGV' 30 metal-shaderconverter "$f" -o "$MSC_OUT/$name.metallib" 2>&1)" && code=0 || code=$?
  rm -f "$MSC_OUT/$name.metallib" "$MSC_OUT/$name.json"
  case "$code" in
    0) printf '%s\tmsc\tok\t\n' "$name" ;;
    142) printf '%s\tmsc\tFAIL\ttimeout (30 s)\n' "$name" ;;
    *) if ((code > 128)); then why="crash (signal $((code - 128)))"; else why="$(tail -2 <<<"$out" | head -1 | cut -c1-200)"; fi
       printf '%s\tmsc\tFAIL\t%s\n' "$name" "$why" ;;
  esac
  exit 0
fi

msc=0
jobs="$(sysctl -n hw.logicalcpu)"
containers="$STATE_ROOT/shader-check/containers"
while (($#)); do
  case "$1" in
    --msc) msc=1 ;;
    --jobs) jobs="$2"; shift ;;
    -h|--help) sed -n '2,23p' "$0"; exit 0 ;;
    *) containers="$1" ;;
  esac
  shift
done
n="$(find "$containers" -maxdepth 1 -name '*.cdxil' 2>/dev/null | wc -l | tr -d ' ')"
if ((n == 0)); then
  echo "error: no *.cdxil in $containers; see --help for how to save them from your dump" >&2
  exit 1
fi
if ((msc)) && ! command -v metal-shaderconverter >/dev/null; then
  echo "error: --msc needs metal-shaderconverter (Apple's Metal Shader Converter installer)" >&2
  exit 1
fi

# shellcheck source=dxc.sh
source "$SCRIPT_DIR/dxc.sh"
export DXV="$dxv"

out="$STATE_ROOT/shader-check/$(date +%Y%m%d-%H%M%S)"
mkdir -p "$out/dxil" "$out/msc"
export MSC_OUT="$out/msc"
report="$out/report.tsv"

echo "building the translation survey (natively, debug assertions on)" >&2
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:$PATH"
(cd "$REPO_ROOT" && CARGO_TARGET_DIR="$STATE_ROOT/shader-check/target" CARGO_PROFILE_RELEASE_DEBUG_ASSERTIONS=true \
  cargo build -q --release --locked -p victory-shader --features diagnostics --example survey)
survey="$STATE_ROOT/shader-check/target/release/examples/survey"

echo "translating $n programs" >&2
SURVEY_METAL=1 SURVEY_OUT="$out/dxil" "$survey" "$containers" >"$out/translate.tsv" 2>"$out/translate.log" || true
awk -F'\t' -v OFS='\t' '{ sub(/\.cdxil$/, "", $1); print $1, "translate", ($2 == "ok" ? "ok" : "FAIL"), ($2 == "ok" ? "" : $3) }' \
  "$out/translate.tsv" >"$report"

echo "validating with dxv ($jobs at a time)" >&2
find "$out/dxil" -name '*.dxil' -print0 | xargs -0 -P "$jobs" -n 1 "$0" --dxv-one >>"$report"
if ((msc)); then
  echo "converting with metal-shaderconverter ($jobs at a time)" >&2
  find "$out/dxil" -name '*.dxil' -print0 | xargs -0 -P "$jobs" -n 1 "$0" --msc-one >>"$report"
fi

# Expected: a mesh program's outputs alone over 32 KiB (trimmed in pipeline::host).
expected() { awk -F'\t' -v want="$1" '{ e = $1 ~ /\.mesh$/ && $2 == "dxv" && $4 ~ /vertex plus primitive output size is greater than/
  if ($3 == "FAIL" && e == want) print }' "$report"; }
known="$(expected 1 | wc -l | tr -d ' ')"
echo
for step in translate dxv msc; do
  total="$(awk -F'\t' -v s="$step" '$2 == s' "$report" | wc -l | tr -d ' ')"
  ((total)) || continue
  fails="$(awk -F'\t' -v s="$step" '$2 == s && $3 == "FAIL"' "$report" | wc -l | tr -d ' ')"
  printf '%-10s %6d programs, %d failed' "$step" "$total" "$fails"
  [[ "$step" == dxv ]] && ((known)) && printf ' (%d expected: mesh outputs over 32 KiB alone)' "$known"
  echo
done
unexpected="$(expected 0)"
if [[ -n "$unexpected" ]]; then
  echo
  echo "failed (program, step, why):"
  cut -f1,2,4 <<<"$unexpected" | sort | head -50
  echo
  echo "report: $report"
  exit 1
fi
echo "report: $report"
