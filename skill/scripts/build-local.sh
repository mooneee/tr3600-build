#!/usr/bin/env bash
# Ubuntu 24.04 container: /work = read-only repository, /build = Linux volume,
# /output = writable host output. Run as root with --cap-add MKNOD.
set -Eeuo pipefail
export DEBIAN_FRONTEND=noninteractive FORCE_UNSAFE_CONFIGURE=1
export GOPROXY="${GOPROXY:-https://goproxy.cn,direct}"
export GIT_TERMINAL_PROMPT=0 LC_ALL=C.UTF-8

WORK=/work
BUILD=/build/openwrt
OUTPUT=/output
JOBS="${JOBS:-6}"
OPENWRT_COMMIT=1ae48a30b49e7bce0b4df7b0b3982ab5b2adbe11
GO_VERSION=1.27.4
MIHOMO_VERSION=v1.19.34
MIHOMO_SHA256=daaf78a6240a282cdfd75bcbf98fe321f6bd52765cc29e79f344191198f0b50f
GEODATA_TAG=202612012205
mkdir -p "$OUTPUT" /build/downloads
exec > >(tee -a "$OUTPUT/build.log") 2>&1

finish() {
  local status=$?
  trap - EXIT
  set +e
  if [[ -f "$BUILD/.config" ]]; then
    cp "$BUILD/.config" "$OUTPUT/config.full"
    (cd "$BUILD" && ./scripts/diffconfig.sh) > "$OUTPUT/config.diff"
  fi
  printf '%s\n' "$status" > "$OUTPUT/build.exitcode"
  if (( status == 0 )); then
    echo BUILD_ALL_DONE
  else
    echo "BUILD_FAILED: exit $status; see /output/build.log"
  fi
  exit "$status"
}
trap finish EXIT
trap 'echo "Error at line $LINENO: $BASH_COMMAND"' ERR

echo '[1/9] Install Ubuntu build dependencies'
apt-get update -o Acquire::Retries=3
apt-get install -y --no-install-recommends \
  build-essential clang flex bison g++ gawk gettext git libncurses-dev \
  libssl-dev python3 python3-dev python3-setuptools python3-pyelftools \
  rsync unzip zlib1g-dev file wget qemu-utils libelf-dev dwarves zstd swig \
  curl ca-certificates xz-utils bzip2 perl patch diffutils time \
  autoconf automake libtool pkgconf cmake cpio

echo '[2/9] Install verified native Go bootstrap'
case "$(uname -m)" in
  aarch64|arm64)
    GO_ARCH=arm64
    GO_SHA256=3392582988a273a87ab5043ee1b2c9c17a2c3c00580bf9326c47a2e0aaaeac92
    ;;
  x86_64)
    GO_ARCH=amd64
    GO_SHA256=7226736c2339719cda28fbf3a54d71aa63bcefe376e98cef00034268dab24840
    apt-get install -y --no-install-recommends gcc-multilib g++-multilib
    ;;
  *) echo 'Unsupported container architecture' >&2; exit 1 ;;
esac
GO_ARCHIVE="/build/downloads/go${GO_VERSION}.linux-${GO_ARCH}.tar.gz"
if ! printf '%s  %s\n' "$GO_SHA256" "$GO_ARCHIVE" | sha256sum -c --status; then
  curl -fL --retry 5 --retry-delay 3 --connect-timeout 30 \
    "https://go.dev/dl/go${GO_VERSION}.linux-${GO_ARCH}.tar.gz" -o "$GO_ARCHIVE"
fi
printf '%s  %s\n' "$GO_SHA256" "$GO_ARCHIVE" | sha256sum -c -
if [[ ! -x /usr/local/go/bin/go ]] || \
   [[ "$(/usr/local/go/bin/go version)" != "go version go${GO_VERSION} linux/${GO_ARCH}" ]]; then
  rm -rf /usr/local/go
  tar -C /usr/local -xzf "$GO_ARCHIVE"
fi
/usr/local/go/bin/go version

echo '[3/9] Prepare pinned OpenWrt source and device patches'
if [[ ! -d "$BUILD/.git" ]]; then
  if [[ -d "$WORK/.build/openwrt-review/.git" ]] && \
     [[ "$(git -c safe.directory="$WORK/.build/openwrt-review" -C "$WORK/.build/openwrt-review" rev-parse HEAD)" == "$OPENWRT_COMMIT" ]] && \
     [[ -z "$(git -c safe.directory="$WORK/.build/openwrt-review" -C "$WORK/.build/openwrt-review" status --porcelain)" ]]; then
    mkdir -p "$BUILD"
    cp -a "$WORK/.build/openwrt-review/." "$BUILD/"
    chown -R "$(id -u):$(id -g)" "$BUILD"
  else
    git init "$BUILD"
    git -C "$BUILD" remote add origin https://github.com/openwrt/openwrt.git
    git -C "$BUILD" fetch --depth=1 origin "$OPENWRT_COMMIT"
    git -C "$BUILD" checkout --detach FETCH_HEAD
  fi
fi
cd "$BUILD"
[[ "$(git rev-parse HEAD)" == "$OPENWRT_COMMIT" ]] || {
  echo 'Existing /build/openwrt is a different revision; use another Docker volume.' >&2
  exit 1
}
PATCH_STAMP=/build/tr3600-applied-patches.sha256
sha256sum "$WORK"/patches/*.patch > /build/tr3600-requested-patches.sha256
if [[ -f "$PATCH_STAMP" ]] && cmp -s /build/tr3600-requested-patches.sha256 "$PATCH_STAMP"; then
  echo 'Previously applied device patches match the requested checksums.'
else
  for patchfile in "$WORK"/patches/*.patch; do
    git apply --check "$patchfile"
    git apply "$patchfile"
  done
  cp /build/tr3600-requested-patches.sha256 "$PATCH_STAMP"
fi
grep -q 'eee-broken-100tx' target/linux/mediatek/dts/mt7987b-cudy-tr3600-v1.dts
grep -q 'eee-broken-1000t' target/linux/mediatek/dts/mt7987b-cudy-tr3600-v1.dts

echo '[4/9] Install pinned official and plugin feeds'
cat > feeds.conf <<'FEEDS'
src-git packages https://github.com/openwrt/packages.git^a127207d35bbc03d43ece1a9e6fcba22065c9f53
src-git luci https://github.com/openwrt/luci.git^a3a5e96149f527eebdb40e7ef50d7f78ce27e2f2
src-git routing https://github.com/openwrt/routing.git^bfe1c696846e6c5bf69df97d155f639879cf9729
src-git telephony https://github.com/openwrt/telephony.git^c58ec5a6703966dcccb53d0919698c8aba3a9ef5
src-git video https://github.com/openwrt/video.git^094bf58da6682f895255a35a84349a79dab4bf95
src-git passwall_packages https://github.com/Openwrt-Passwall/openwrt-passwall-packages.git^f28b775478a55e041d4316f9298707988fdfe6d7
src-git passwall https://github.com/Openwrt-Passwall/openwrt-passwall.git^7b42a315d8cf94790cc2f6cac0db530f2ad6e453
src-git openclash https://github.com/vernesong/OpenClash.git^e553e82e01c697aefbe1555261a503f425e00ccd
FEEDS
./scripts/feeds update -a
./scripts/feeds install -a
# Prefer the PassWall versions of overlapping proxy packages.
./scripts/feeds install -a -p passwall_packages -f
./scripts/feeds install -a -p passwall -f
./scripts/feeds install -a -p openclash -f
cp feeds.conf "$OUTPUT/feeds.conf"
{
  printf 'openwrt %s\n' "$(git rev-parse HEAD)"
  for feed in feeds/*; do
    if [[ -d "$feed/.git" ]]; then
      printf '%s %s\n' "${feed##*/}" "$(git -C "$feed" rev-parse HEAD)"
    fi
  done
} > "$OUTPUT/source-commits.txt"
sha256sum "$WORK"/patches/*.patch > "$OUTPUT/patches.sha256"

echo '[5/9] Assemble network defaults, geodata, and verified Mihomo core'
mkdir -p files
cp -a "$WORK/files/." files/
mkdir -p files/usr/share/v2ray files/etc/openclash/core files/etc/uci-defaults
# Fixed release and GitHub asset SHA256 values avoid unauthenticated API limits.
GEODATA=/build/downloads/geodata
mkdir -p "$GEODATA"
cat > "$GEODATA/release.json" <<JSON
{"tag_name":"$GEODATA_TAG","html_url":"https://github.com/Loyalsoldier/v2ray-rules-dat/releases/tag/$GEODATA_TAG","verification":"Pinned SHA256 values from the official GitHub release assets"}
JSON
for name in geosite.dat geoip.dat; do
  base="https://github.com/Loyalsoldier/v2ray-rules-dat/releases/download/$GEODATA_TAG"
  case "$name" in
    geosite.dat) digest=080c7d6bc0244218f978c0cf9f09f170f583ef4929c1b5a35b771b18255e20be ;;
    geoip.dat) digest=9dc8e7de8db8300ce27b606f4a30632265713d2f33bcc568c0d2c44c825c8687 ;;
  esac
  printf '%s  %s\n' "$digest" "$name" > "$GEODATA/$name.sha256sum"
  if ! (cd "$GEODATA" && sha256sum -c "$name.sha256sum" --status); then
    curl -fL --retry 5 "$base/$name" -o "$GEODATA/$name"
  fi
  (cd "$GEODATA" && sha256sum -c "$name.sha256sum")
  install -m 0644 "$GEODATA/$name" "files/usr/share/v2ray/$name"
done
cp "$GEODATA/release.json" "$OUTPUT/geodata-release.json"
sha256sum "$GEODATA/geosite.dat" "$GEODATA/geoip.dat" > "$OUTPUT/geodata.sha256"
MIHOMO_ARCHIVE="/build/downloads/mihomo-linux-arm64-${MIHOMO_VERSION}.gz"
if [[ ! -f "$MIHOMO_ARCHIVE" && -f "$WORK/.build/${MIHOMO_ARCHIVE##*/}" ]]; then
  cp "$WORK/.build/${MIHOMO_ARCHIVE##*/}" "$MIHOMO_ARCHIVE"
fi
if ! printf '%s  %s\n' "$MIHOMO_SHA256" "$MIHOMO_ARCHIVE" | sha256sum -c --status; then
  curl -fL --retry 5 \
    "https://github.com/MetaCubeX/mihomo/releases/download/$MIHOMO_VERSION/mihomo-linux-arm64-${MIHOMO_VERSION}.gz" \
    -o "$MIHOMO_ARCHIVE"
fi
printf '%s  %s\n' "$MIHOMO_SHA256" "$MIHOMO_ARCHIVE" | sha256sum -c -
gzip -dc "$MIHOMO_ARCHIVE" > files/etc/openclash/core/clash_meta
chmod 0755 files/etc/openclash/core/clash_meta
file files/etc/openclash/core/clash_meta | tee "$OUTPUT/mihomo.file.txt"
file files/etc/openclash/core/clash_meta | grep -q 'ARM aarch64'
printf '%s  %s\n' "$MIHOMO_SHA256" "mihomo-linux-arm64-${MIHOMO_VERSION}.gz" > "$OUTPUT/mihomo.sha256"
cat > files/etc/uci-defaults/99-tr3600-local-defaults <<'DEFAULTS'
#!/bin/sh
uci -q set openclash.config.enable='0'
uci -q set passwall.@global[0].enabled='0'
uci -q set system.@system[0].timezone='CST-8'
uci -q set system.@system[0].zonename='Asia/Shanghai'
uci -q commit openclash
uci -q commit passwall
uci -q commit system
/etc/init.d/openclash disable
/etc/init.d/passwall disable
exit 0
DEFAULTS
chmod 0755 files/etc/uci-defaults/99-tr3600-local-defaults

echo '[6/9] Generate and verify complete requested configuration'
cp "$WORK/config.seed" .config
if [[ -f "$WORK/config.local.seed" ]]; then
  cat "$WORK/config.local.seed" >> .config
fi
cat >> .config <<'CONFIG'
CONFIG_PACKAGE_luci-app-openclash=y
CONFIG_PACKAGE_dnsmasq-full=y
# CONFIG_PACKAGE_dnsmasq is not set
CONFIG_PACKAGE_geoview=y
# CONFIG_GOLANG_BUILD_BOOTSTRAP is not set
CONFIG_GOLANG_EXTERNAL_BOOTSTRAP_ROOT="/usr/local/go"
# CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Shadowsocks_Rust_Client is not set
# CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Shadowsocks_Rust_Server is not set
# CONFIG_PACKAGE_luci-app-passwall_INCLUDE_Shadow_TLS is not set
# CONFIG_PACKAGE_luci-app-passwall_INCLUDE_NaiveProxy is not set
# CONFIG_PACKAGE_shadowsocks-rust-sslocal is not set
# CONFIG_PACKAGE_shadowsocks-rust-ssserver is not set
CONFIG
cp .config "$OUTPUT/config.requested"
make defconfig
python3 - "$OUTPUT/config.requested" .config <<'PY'
import pathlib, re, sys
requested, actual = (pathlib.Path(p).read_text() for p in sys.argv[1:])
selected = set(re.findall(r'^(CONFIG_[^=]+)=y$', actual, re.M))
required = set(re.findall(r'^(CONFIG_(?:PACKAGE_|TARGET_)[^=]+)=y$', requested, re.M))
missing = sorted(required - selected)
if missing:
    sys.exit('Requested target/packages disappeared after defconfig:\n' + '\n'.join(missing))
for forbidden in ['CONFIG_PACKAGE_dnsmasq', 'CONFIG_PACKAGE_shadowsocks-rust-sslocal',
                  'CONFIG_PACKAGE_shadowsocks-rust-ssserver']:
    if forbidden in selected:
        sys.exit('Unexpected conflicting or Rust package selected: ' + forbidden)
print('Verified requested target and', len(required), 'selected settings.')
PY
cp .config "$OUTPUT/config.full"
./scripts/diffconfig.sh > "$OUTPUT/config.diff"

echo '[7/9] Download source archives'
make download -j"$JOBS" || make download -j1 V=s

echo '[8/9] Compile firmware'
make -j"$JOBS" || make -j1 V=s

echo '[9/9] Verify and export artifacts'
TARGET=bin/targets/mediatek/filogic
FIRMWARE="$(find "$TARGET" -maxdepth 1 -type f -name '*cudy_tr3600-v1*sysupgrade.bin' -print)"
[[ -n "$FIRMWARE" && "$(printf '%s\n' "$FIRMWARE" | wc -l)" -eq 1 ]]
[[ -s "$FIRMWARE" && -s "$TARGET/profiles.json" && -s "$TARGET/sha256sums" ]]
(cd "$TARGET" && sha256sum -c sha256sums --ignore-missing)
python3 - "$FIRMWARE" "$TARGET/sha256sums" <<'PY'
import hashlib, pathlib, sys
image, sums = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2])
matches = [row.split()[0] for row in sums.read_text().splitlines()
           if len(row.split()) == 2 and row.split()[1].lstrip('*') == image.name]
assert len(matches) == 1, 'Firmware must have exactly one SHA256 entry'
digest = hashlib.sha256()
with image.open('rb') as stream:
    for chunk in iter(lambda: stream.read(1024 * 1024), b''):
        digest.update(chunk)
assert digest.hexdigest() == matches[0], 'Firmware SHA256 mismatch'
print('Verified exact firmware checksum:', digest.hexdigest(), image.name)
PY
python3 - "$TARGET/profiles.json" <<'PY'
import json, sys
data = json.load(open(sys.argv[1]))
assert 'cudy_tr3600-v1' in data['profiles'], 'TR3600 profile missing'
assert data['target'] == 'mediatek/filogic', 'Unexpected firmware target'
print('Verified TR3600 v1 profile and target.')
PY
python3 - "$TARGET" "$OUTPUT/config.requested" <<'PY'
import pathlib, re, sys
target, requested = pathlib.Path(sys.argv[1]), pathlib.Path(sys.argv[2]).read_text()
manifests = list(target.glob('*cudy_tr3600-v1*.manifest'))
assert len(manifests) == 1, 'Expected one TR3600 package manifest'
installed = {line.split()[0] for line in manifests[0].read_text().splitlines() if line.strip()}
required = set(re.findall(r'^CONFIG_PACKAGE_([^=]+)=y$', requested, re.M))
missing = sorted(required - installed)
if missing:
    sys.exit('Requested packages missing from firmware manifest: ' + ', '.join(missing))
print('Verified all', len(required), 'requested packages in the firmware manifest.')
PY
mkdir -p "$OUTPUT/firmware"
cp -a "$TARGET/." "$OUTPUT/firmware/"
find files -type f -print0 | sort -z | xargs -0 sha256sum > "$OUTPUT/overlay.sha256"
{
  date -u '+finished_utc=%Y-%m-%dT%H:%M:%SZ'
  uname -a
  /usr/local/go/bin/go version
  printf 'mihomo=%s\ngeodata=%s\n' "$MIHOMO_VERSION" "$GEODATA_TAG"
  printf 'firmware=%s\n' "${FIRMWARE##*/}"
} > "$OUTPUT/build-info.txt"
