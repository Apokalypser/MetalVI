# Microsoft's DXC (Windows build: dxc.exe, dxv.exe), fetched once into
# $STATE_ROOT/tools, pinned by version and sha256. Sourced by
# build-fixtures.sh and shader-check.sh, which set STATE_ROOT; sets `dxc`
# and `dxv` (Windows programs: run them under scripts/run-mac.sh).

DXC_VERSION=v1.9.2609
DXC_ZIP=dxc_2026_09_29.zip
DXC_SHA256=ad31b1fc8443175d204f77a611fdb3ef2ec42759bdc2f1167368de24a4a7e7f1
dxc_dir="$STATE_ROOT/tools/dxc-$DXC_VERSION"
dxc="$dxc_dir/bin/x64/dxc.exe"
dxv="$dxc_dir/bin/x64/dxv.exe"
if [[ ! -f "$dxc" ]]; then
  mkdir -p "$dxc_dir"
  url="https://github.com/microsoft/DirectXShaderCompiler/releases/download/$DXC_VERSION/$DXC_ZIP"
  echo "fetching $url" >&2
  curl -fsSL --retry 2 -o "$dxc_dir/dxc.zip" "$url"
  got="$(shasum -a 256 "$dxc_dir/dxc.zip" | cut -d' ' -f1)"
  if [[ "$got" != "$DXC_SHA256" ]]; then
    rm -f "$dxc_dir/dxc.zip"
    echo "error: $DXC_ZIP sha256 $got, expected $DXC_SHA256" >&2
    exit 1
  fi
  # unzip exits 1 for a warning (the archive uses backslashes as separators).
  (cd "$dxc_dir" && { unzip -q -o dxc.zip || [[ $? == 1 ]]; } && rm dxc.zip)
  [[ -f "$dxc" ]] || { echo "error: no $dxc after unpacking" >&2; exit 1; }
fi
