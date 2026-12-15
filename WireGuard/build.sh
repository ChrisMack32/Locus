#!/bin/sh
# Xcode run script. Build for the same physical-device SDK as libidevice_ffi.
set -eu
export PATH="$PATH:/opt/homebrew/bin:/usr/local/bin:/usr/local/go/bin"
if ! command -v go >/dev/null; then
    echo 'error: Install Go 1.26+ to build the Locus WireGuard peer.' >&2
    exit 1
fi
if [ "${PLATFORM_NAME:-}" != iphoneos ]; then
    echo 'error: Select a physical iOS device or Any iOS Device (arm64), not Simulator.' >&2
    exit 1
fi
cd "$SRCROOT/WireGuard"
export GOOS=ios GOARCH=arm64 CGO_ENABLED=1 GOWORK=off GOTOOLCHAIN=local
export CC="$(xcrun --sdk iphoneos --find clang)"
export CGO_CFLAGS="-arch arm64 -isysroot \"$SDKROOT\" -miphoneos-version-min=$IPHONEOS_DEPLOYMENT_TARGET"
export CGO_LDFLAGS="$CGO_CFLAGS"
out="$TARGET_TEMP_DIR/LocusWireGuard"
mkdir -p "$out" "$BUILT_PRODUCTS_DIR"
go build -mod=readonly -tags netgo -trimpath -buildvcs=false -buildmode=c-archive \
    -o "$out/libLocusWireGuard.a" .
cp "$out/libLocusWireGuard.a" "$BUILT_PRODUCTS_DIR/libLocusWireGuard.a"
