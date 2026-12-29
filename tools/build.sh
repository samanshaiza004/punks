#!/bin/sh
set -eu
ROOT=$(CDPATH='' cd -- "$(dirname -- "$0")/.." && pwd -P)
cd "$ROOT"
PROFILE=debug
CARGO_PROFILE=
# Keep Odin's main executable compatible with the declared application floor.
MACOS_DEPLOYMENT_TARGET=13.0
if [ "${1-}" = "--release" ]; then PROFILE=release; CARGO_PROFILE=--release; fi
mkdir -p target
cargo build -p punks-caliber $CARGO_PROFILE
ALICORN=vendor/alicorn/tools
OUT="$ROOT/target/$PROFILE"
set -- --odin "${ODIN:-odin}" --webgpu "-collection:alikit=$ROOT/vendor/alicorn-kit"
case "$(uname -s)" in
 Darwin)
  # Alicorn finds SDL3 through pkg-config.
  if [ -n "${SDL3_PREFIX:-}" ]; then
   [ -f "$SDL3_PREFIX/lib/pkgconfig/sdl3.pc" ] || { echo "SDL3 was not found under SDL3_PREFIX: $SDL3_PREFIX" >&2; exit 1; }
   export PKG_CONFIG_PATH="$SDL3_PREFIX/lib/pkgconfig${PKG_CONFIG_PATH:+:$PKG_CONFIG_PATH}"
  fi
  install_name_tool -id @rpath/libpunks_caliber.dylib "$OUT/libpunks_caliber.dylib"
  set -- "$@" "-minimum-os-version:$MACOS_DEPLOYMENT_TARGET" "-extra-linker-flags:-L\"$OUT\" -Wl,-rpath,@executable_path"
  ;;
 *) set -- "$@" "-extra-linker-flags:-L\"$OUT\"" ;;
esac
"$ALICORN/build.sh" punks-standalone/odin "$@" --output "$OUT/punks"
if [ "$(uname -s)" = 'Darwin' ]; then
 EXECUTABLE_MINIMUM=$(xcrun vtool -show-build "$OUT/punks" | awk '/^[[:space:]]+minos / {print $2; exit}')
 if [ "$EXECUTABLE_MINIMUM" != "$MACOS_DEPLOYMENT_TARGET" ]; then
  echo "Odin executable minimum is $EXECUTABLE_MINIMUM; expected $MACOS_DEPLOYMENT_TARGET" >&2
  exit 1
 fi
 "$ALICORN/build.sh" --print-config "$@" > "$OUT/alicorn.json"
 # Bundled dynamic libraries can require a newer OS than the application code.
 BUNDLE_MINIMUM=$(python3 - "$MACOS_DEPLOYMENT_TARGET" "$OUT/alicorn.json" "$OUT/punks" "$OUT/libpunks_caliber.dylib" <<'PY'
import json
import re
import subprocess
import sys

version = lambda value: tuple(int(part) for part in value.split("."))
minimum = version(sys.argv[1])
bundled = [item["source"] for item in json.load(open(sys.argv[2]))["runtimeFiles"]]
for image in sys.argv[3:] + bundled:
    output = subprocess.check_output(["xcrun", "vtool", "-show-build", image], text=True)
    versions = re.findall(r"(?m)^\s*minos\s+([0-9]+(?:\.[0-9]+){0,2})\s*$", output)
    if not versions:
        raise SystemExit(f"No LC_BUILD_VERSION minimum found in {image}")
    minimum = max(minimum, *(version(item) for item in versions))
print(".".join(str(part) for part in minimum))
PY
 )
 PACKAGE_OUT="$OUT/punks-package"
 cat > "$OUT/punks-package.json" <<EOF
{
  "name": "Punks",
  "version": "0.3.0",
  "bundleIdentifier": "com.punks.foundation",
  "executableName": "punks",
  "minimumMacOSVersion": "$BUNDLE_MINIMUM",
  "privateLibraries": ["libpunks_caliber.dylib"]
}
EOF
 rm -rf "$PACKAGE_OUT"
 python3 "$ALICORN/package_macos.py" --build-config "$OUT/alicorn.json" --linkage shared \
  --executable "$OUT/punks" --metadata "$OUT/punks-package.json" --output "$PACKAGE_OUT"
 printf 'Built %s\n' "$PACKAGE_OUT/Punks.app"
 printf 'Minimum macOS version: %s\n' "$BUNDLE_MINIMUM"
fi
