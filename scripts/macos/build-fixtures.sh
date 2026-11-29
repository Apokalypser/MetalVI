#!/bin/bash
# Builds the GPU test fixtures from our own HLSL (tests/fixtures/shaders),
# outside the repository: F85 (compute and draw probes), F37 (the rectangle
# stage) and F59 (descriptor coverage). Uses Microsoft's DXC (Windows build,
# fetched once, pinned by version and sha256) under the Wine run-mac.sh uses,
# and victory-shader's rect_gs example for the rectangle stage.
#
# usage: scripts/macos/build-fixtures.sh
#   WINE_ROOT / GPTK_ROOT as for scripts/run-mac.sh (default: GameHub's)
#   METALVI_STATE_DIR   where DXC and the fixtures go
#                       (default ~/.local/state/metalvi)
# Prints the variables the tests read (F85_DXIL_DIR, F37_DXIL_DIR, F59_DXIL);
# scripts/macos/gpu-tests.sh sets them itself when the fixtures are there.
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
REPO_ROOT="$(cd "$SCRIPT_DIR/../.." && pwd)"
STATE_ROOT="${METALVI_STATE_DIR:-${XDG_STATE_HOME:-$HOME/.local/state}/metalvi}"
case "$STATE_ROOT/" in
  "$REPO_ROOT"/*) echo "error: $STATE_ROOT must be outside the repository" >&2; exit 1 ;;
esac
export PATH="$HOME/.cargo/bin:/opt/homebrew/opt/rustup/bin:$PATH"

# shellcheck source=dxc.sh
source "$SCRIPT_DIR/dxc.sh"

fixtures="$STATE_ROOT/fixtures"
shaders="$REPO_ROOT/tests/fixtures/shaders"
mkdir -p "$fixtures/F85" "$fixtures/F37" "$fixtures/F59"

# Paths as Wine sees them (drive Z: is the Mac's root).
wine_path() { printf 'Z:%s' "${1//\//\\}"; }

compile() {
  local source="$1" entry="$2" profile="$3" out="$4" log
  rm -f "$out"
  # Through a pipe: under Wine, `>` into a file drops the console output.
  log=$("$SCRIPT_DIR/../run-mac.sh" "$dxc" -nologo -E "$entry" -T "$profile" \
    -Fo "$(wine_path "$out")" "$(wine_path "$shaders/$source")" 2>&1 | cat)
  if [[ ! -s "$out" ]]; then
    printf '%s\n' "$log" | grep -iE 'error|warning' >&2 || printf '%s\n' "$log" | tail -5 >&2
    echo "error: $source:$entry did not compile" >&2
    exit 1
  fi
  printf '  %s\n' "${out#"$fixtures"/}" >&2
}

echo "compiling with DXC $DXC_VERSION" >&2
for spec in cs_order:cs_6_6 cs_slow:cs_6_6 cs_static:cs_6_6 cs_heap_sampler:cs_6_6 vs_main:vs_6_6 ps_static:ps_6_6; do
  compile f85.hlsl "${spec%%:*}" "${spec#*:}" "$fixtures/F85/${spec%%:*}.dxil"
done
compile f37.hlsl vs_a vs_6_6 "$fixtures/F37/vs_a.dxil"
compile f37.hlsl ps_a ps_6_6 "$fixtures/F37/ps_a.dxil"
compile f59.hlsl main cs_6_6 "$fixtures/F59/descriptor_coverage.dxil"

echo "making the rectangle stage" >&2
(cd "$REPO_ROOT" && cargo run -q --locked -p victory-shader --example rect_gs -- \
  "$fixtures/F37/vs_a.dxil" "$fixtures/F37/ps_a.dxil" -o "$fixtures/F37/rect_gs_a.dxil")
printf '  %s\n' "F37/rect_gs_a.dxil" >&2

cat <<EOF
export F85_DXIL_DIR='$(wine_path "$fixtures/F85")'
export F37_DXIL_DIR='$(wine_path "$fixtures/F37")'
export F59_DXIL='$(wine_path "$fixtures/F59/descriptor_coverage.dxil")'
EOF
