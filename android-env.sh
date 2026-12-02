#!/bin/sh
set -eu

[ $# -ge 2 ] || { echo "Usage: sh android-env.sh <project dir> <gradle task> [gradlew args]" >&2; exit 2; }
PROJECT_DIR=$(cd "$1" && pwd -P); TASK=$2; shift 2; GRADLE_EXTRA="$*"
ENV_DIR="${ANDROID_BUILD_ENV:-${HOME:-/root}/.android-build-env}"

NDK_NAME="android-ndk-r29"
NDK_REVISION="29.0.14206865"
NDK_URL="https://github.com/lzhiyong/termux-ndk/releases/download/android-ndk/android-ndk-r29-aarch64.tar.xz"
NDK_SHA256="02e10e4ddfe8deaeb0bd0cf29d04c981ed5bc8a5d6b560ebb9e7661f472d684b"
NDK_DEFAULT_ALIASES="29.0.14206865 28.2.13676358 28.1.13356709 27.2.12479018 27.0.12077973 26.3.11579264 26.1.10909125 25.1.8937393 23.1.7779620 21.4.7075529"
CMAKE_DEFAULT_VERSION="3.22.1"
SDK_REPO_XML="https://dl.google.com/android/repository/repository2-3.xml"
SDK_DL_BASE="https://dl.google.com/android/repository/"

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_B='\033[1;34m'; C_G='\033[1;32m'; C_Y='\033[1;33m'; C_R='\033[1;31m'; C_0='\033[0m'
else
  C_B=''; C_G=''; C_Y=''; C_R=''; C_0=''
fi
info() { printf "${C_B}==> %s${C_0}\n" "$*"; }
ok()   { printf "${C_G} -> %s${C_0}\n" "$*"; }
warn() { printf "${C_Y} !  %s${C_0}\n" "$*" >&2; }
die()  { printf "${C_R}!!! %s${C_0}\n" "$*" >&2; exit 1; }
has()  { command -v "$1" >/dev/null 2>&1; }
rmq()  { rm "$@" 2>&1 | grep -v '^$' >&2 || true; }
STEP_N=7; STEP=0
step() { STEP=$((STEP + 1)); info "[$STEP/$STEP_N] $*"; }

fetch() {
  url="$1"; dest="$2"; part="$dest.part"; rmq -f "$part"
  if has curl; then
    curl -fL -sS --retry 3 --retry-delay 2 --connect-timeout 20 -C - -o "$part" "$url" || die "Failed to download $url"
  elif has wget; then
    wget -q --tries=3 --timeout=20 -c -O "$part" "$url" || die "Failed to download $url"
  else
    die "curl or wget is required"
  fi
  mv -f "$part" "$dest"
}
checksum_of() { if [ "$2" = sha256 ]; then sha256sum "$1" | cut -d' ' -f1; else sha1sum "$1" | cut -d' ' -f1; fi; }
fetch_verified() {
  fv_url="$1"; fv_dest="$2"; fv_type="$3"; fv_hash="$4"
  if [ -s "$fv_dest" ] && [ "$(checksum_of "$fv_dest" "$fv_type")" = "$fv_hash" ]; then
    ok "already downloaded and verified: $(basename "$fv_dest")"; return 0
  fi
  info "Downloading $(basename "$fv_dest")"
  fetch "$fv_url" "$fv_dest"
  actual=$(checksum_of "$fv_dest" "$fv_type")
  [ "$actual" = "$fv_hash" ] || { rmq -f "$fv_dest"; die "Checksum mismatch for $fv_dest ($fv_type: $actual, expected $fv_hash)"; }
  ok "$fv_type checksum matched"
}
extract_zip() {
  if has unzip; then unzip -q -o "$1" -d "$2" || die "unzip failed to extract $1"
  elif has python3; then
    python3 - "$1" "$2" <<'PY' || die "python3 failed to extract $1"
import os, sys, zipfile
src, dst = sys.argv[1], sys.argv[2]
with zipfile.ZipFile(src) as z:
    for i in z.infolist():
        z.extract(i, dst)
        mode = (i.external_attr >> 16) & 0o7777
        if mode and not i.is_dir():
            os.chmod(os.path.join(dst, i.filename), mode)
PY
  else die "unzip or python3 is required to extract $1"; fi
}
gradle_files() {
  find "$PROJECT_DIR" -mindepth 1 -maxdepth 6 \( -name build.gradle -o -name build.gradle.kts \) \
    -not -path "*/build/*" -not -path "*/.gradle/*" -not -path "*/node_modules/*" -not -path "*/.git/*" 2>/dev/null | sort
}
grep_project() { grep -rhoE "$1" $(gradle_files) "$PROJECT_DIR"/gradle/libs.versions.toml 2>/dev/null || true; }

[ -f "$PROJECT_DIR/gradlew" ] || die "$PROJECT_DIR has no gradlew — not a Gradle project"
case "$PROJECT_DIR" in *\ *) die "Project path contains spaces — Gradle cannot handle that: $PROJECT_DIR" ;; esac
case "$ENV_DIR" in /*) ;; *) ENV_DIR="$(pwd -P)/$ENV_DIR" ;; esac
mkdir -p "$ENV_DIR"

COMPILE_SDK=$(grep_project 'compileSdk(Version)?[[:space:]]*(=|\()[[:space:]]*["'"'"']?[0-9]+' | grep -oE '[0-9]+$' | sort -n | tail -1)
[ -n "$COMPILE_SDK" ] || COMPILE_SDK=$(grep_project 'compileSdk[[:space:]]+["'"'"']?[0-9]+' | grep -oE '[0-9]+$' | sort -n | tail -1)

java_num() { case "$1" in 1_*) echo "${1#1_}";; *) echo "$1";; esac; }
MIN_JAVA=0
for v in $(grep_project 'JavaVersion\.VERSION_[0-9_]+' | sed 's/.*VERSION_//'); do
  n=$(java_num "$v"); [ "$n" -gt "$MIN_JAVA" ] 2>/dev/null && MIN_JAVA=$n
done
TOOLCHAIN_JAVA=$(grep_project 'jvmToolchain[[:space:]]*\(?[[:space:]]*[0-9]+' | grep -oE '[0-9]+$' | sort -n | tail -1)
[ -n "$TOOLCHAIN_JAVA" ] || TOOLCHAIN_JAVA=$(grep_project 'JavaLanguageVersion\.of\([[:space:]]*[0-9]+' | grep -oE '[0-9]+$' | sort -n | tail -1)
GRADLE_VERSION=$(sed -n 's/.*gradle-\([0-9][0-9.]*\)-\(bin\|all\)\.zip.*/\1/p' "$PROJECT_DIR/gradle/wrapper/gradle-wrapper.properties" 2>/dev/null | head -1)
MAX_JAVA=21
if [ -n "$GRADLE_VERSION" ]; then
  MAX_JAVA=8
  while read -r jv gv; do
    if [ "$(printf '%s\n%s\n' "$gv" "$GRADLE_VERSION" | sort -V | head -1)" = "$gv" ]; then MAX_JAVA=$jv; fi
  done <<'EOF'
8 2.0
9 4.3
10 4.7
11 5.0
12 5.4
13 6.0
14 6.3
15 6.7
16 7.0
17 7.3
18 7.5
19 7.6
20 8.3
21 8.5
22 8.8
23 8.10
24 8.14
25 9.1.0
26 9.4.0
27 9.8.0
EOF
fi
[ "$MIN_JAVA" -ge 17 ] 2>/dev/null || MIN_JAVA=17
[ "$MIN_JAVA" -le "$MAX_JAVA" ] || MIN_JAVA=$MAX_JAVA

NDK_VERSION=$(grep_project 'ndkVersion[[:space:]]*(=|\()[[:space:]]*["'"'"'][0-9.]+["'"'"']' | grep -oE '[0-9][0-9.]+' | head -1)
[ -n "$NDK_VERSION" ] || NDK_VERSION=$(grep_project 'ndkVersion[[:space:]]+["'"'"'][0-9.]+["'"'"']' | grep -oE '[0-9][0-9.]+' | head -1)
USES_CMAKE=0; USES_NDKBUILD=0; USES_NDK=0
if [ -n "$(grep_project 'externalNativeBuild')" ] || [ -n "$NDK_VERSION" ] || [ -n "$(find "$PROJECT_DIR" -mindepth 2 -maxdepth 8 -type d \( -path '*/src/main/cpp' -o -path '*/src/main/jni' \) -not -path '*/build/*' -not -path '*/.gradle/*' 2>/dev/null | head -1)" ]; then
  USES_NDK=1
  if [ -n "$(grep_project 'externalNativeBuild[[:space:]]*\{[[:space:]]*cmake|cmake[[:space:]]*\{')" ]; then USES_CMAKE=1; fi
  if [ -n "$(grep_project 'ndkBuild[[:space:]]*\{')" ]; then USES_NDKBUILD=1; fi
  [ "$USES_CMAKE" = 1 ] || [ "$USES_NDKBUILD" = 1 ] || USES_CMAKE=1
fi
CMAKE_VERSION=$(grep_project 'cmake[[:space:]]*\{[^}]*version[[:space:]]*(=|\()[[:space:]]*["'"'"'][0-9][0-9.+]*' | grep -oE '[0-9][0-9.+]*$' | tr -d '+' | head -1)
[ -n "$CMAKE_VERSION" ] || CMAKE_VERSION="$CMAKE_DEFAULT_VERSION"

info "Project: $PROJECT_DIR"
info "Task: $TASK${GRADLE_EXTRA:+ $GRADLE_EXTRA}   compileSdk=${COMPILE_SDK:-?}  Java: >=$MIN_JAVA (Gradle ${GRADLE_VERSION:-?} runs on Java <=$MAX_JAVA)${TOOLCHAIN_JAVA:+  toolchain=$TOOLCHAIN_JAVA}  NDK: $([ "$USES_NDK" = 1 ] && echo "yes (${NDK_VERSION:-AGP default}, $([ "$USES_CMAKE" = 1 ] && echo cmake || echo ndk-build))" || echo no)"

step "System packages (Alpine apk)"
need_apk=""
need_pkg() { has "$1" || need_apk="$need_apk $2"; }
need_pkg curl curl
has curl || need_pkg wget wget
need_pkg unzip unzip
need_pkg tar tar
need_pkg xz xz
[ "$USES_NDK" = 1 ] && { need_pkg bash bash; need_pkg make make; }
[ "$USES_CMAKE" = 1 ] && { need_pkg cmake cmake; need_pkg ninja ninja; }
if [ -n "$need_apk" ]; then
  has apk || die "Missing packages:$need_apk — install them manually (apk add ...)"
  info "Installing:$need_apk"
  apk add --no-cache $need_apk >/dev/null || die "Failed to install:$need_apk"
  ok "installed:$need_apk"
else
  ok "all required tools are already present"
fi

step "JDK (need Java $MIN_JAVA–$MAX_JAVA${TOOLCHAIN_JAVA:+, toolchain $TOOLCHAIN_JAVA})"
java_major_of() { "$1" -version 2>&1 | awk -F'"' '/version/ { split($2, v, "."); print (v[1] == "1" ? v[2] : v[1]); exit }'; }
list_jdks() {
  for d in "$ENV_DIR/jdk" "${JAVA_HOME:-}" /usr/lib/jvm/*/; do
    [ -n "$d" ] || continue
    d=${d%/}
    [ -x "$d/bin/javac" ] || continue
    rp=$(readlink -f "$d" 2>/dev/null) || continue
    v=$(java_major_of "$rp/bin/java" 2>/dev/null) || continue
    [ -n "$v" ] && echo "$v $rp"
  done | sort -rn | awk '!seen[$2]++'
}
pick_jdk() {
  found=""
  if [ -n "$TOOLCHAIN_JAVA" ]; then
    found=$(list_jdks | awk -v t="$TOOLCHAIN_JAVA" -v m="$MIN_JAVA" -v M="$MAX_JAVA" '$1 == t && $1 + 0 >= m + 0 && $1 + 0 <= M + 0 { print $2; exit }')
  fi
  [ -n "$found" ] || found=$(list_jdks | awk -v m="$MIN_JAVA" -v M="$MAX_JAVA" '$1 + 0 >= m + 0 && $1 + 0 <= M + 0 { print $2; exit }')
  [ -n "$found" ] && echo "$found"
}
install_jdk() {
  has apk || return 1
  apk add --no-cache "openjdk$1" >/dev/null 2>&1
}
available_jdks() {
  has apk || return 0
  apk search -q 'openjdk*' 2>/dev/null | grep -oE '^openjdk[0-9]+' | grep -oE '[0-9]+' | sort -rn | uniq
}
JAVA_HOME_CAND=$(pick_jdk || true)
if [ -z "$JAVA_HOME_CAND" ]; then
  for n in $(available_jdks); do
    [ "$n" -ge "$MIN_JAVA" ] && [ "$n" -le "$MAX_JAVA" ] || continue
    info "No suitable JDK found — installing openjdk$n"
    install_jdk "$n" && break
  done
  JAVA_HOME_CAND=$(pick_jdk || true)
fi
[ -n "$JAVA_HOME_CAND" ] || die "JDK $MIN_JAVA–$MAX_JAVA not found and could not be installed. Install it with: apk add openjdk17 (or openjdk21), or put a JDK into $ENV_DIR/jdk"
if [ -n "$TOOLCHAIN_JAVA" ] && ! list_jdks | grep -q "^$TOOLCHAIN_JAVA "; then
  install_jdk "$TOOLCHAIN_JAVA" || warn "Failed to install JDK $TOOLCHAIN_JAVA (project jvmToolchain) — Gradle may not find the toolchain"
fi
JAVA_HOME="$JAVA_HOME_CAND"; JAVA_MAJOR=$(java_major_of "$JAVA_HOME/bin/java")
ok "JAVA_HOME=$JAVA_HOME (Java $JAVA_MAJOR)${TOOLCHAIN_JAVA:+; toolchain Java $TOOLCHAIN_JAVA: $(list_jdks | grep "^$TOOLCHAIN_JAVA " | cut -d' ' -f2 | head -1 || echo 'none')}"
export JAVA_HOME

step "Android SDK"
SDK="$ENV_DIR/android-sdk"; DL="$ENV_DIR/downloads"; PLATFORM_DIR=""
mkdir -p "$SDK/licenses" "$SDK/platforms" "$SDK/build-tools" "$SDK/ndk" "$DL" "$ENV_DIR/bin"
write_license() { f="$SDK/licenses/$1"; tmp="$f.tmp"; : > "$tmp"; for h in $2; do printf '%s\n' "$h" >> "$tmp"; done; if ! cmp -s "$tmp" "$f" 2>/dev/null; then mv -f "$tmp" "$f"; else rmq -f "$tmp"; fi; }
write_license android-sdk-license       "d56f5187479451eabf01fb78af6dfcb131a6481e 24333f8a63b6825ea9c5514f83c2829b004d1fee 8933bad161af4178b1185d1a37fbf41ea5269c60"
write_license android-sdk-preview-license "84831b9409646a918e30573bab4c9c91346d8abd 504667f4c0de7af1a06de9f142b749329c75a1d7"
write_license google-gdk-license          "24333f8a63b6825ea9c5514f83c2829b004d1fee"
write_license intel-android-extra-license "d975f751698a77b662f1254ddbeed3901e976f5a"
archive_block() {
  awk -v p="$2" -v hos="$3" '
    index($0, "<remotePackage path=\"" p "\"") { inpkg = 1 }
    inpkg && /<archive>/ { inarc = 1; buf = "" }
    inarc { buf = buf $0 "\n" }
    inarc && /<\/archive>/ { inarc = 0; if ((hos == "" && buf !~ /<host-os>/) || (hos != "" && index(buf, "<host-os>" hos "</host-os>") > 0)) { printf "%s", buf; exit } }
    inpkg && /<\/remotePackage>/ { exit }
  ' "$1"
}
xml_field() { printf '%s\n' "$1" | grep -oE "<$2[^>]*>[^<]+</$2>" | head -1 | sed 's/<[^>]*>//g'; }
ensure_repo_xml() { [ -s "$DL/repository2-3.xml" ] || fetch "$SDK_REPO_XML" "$DL/repository2-3.xml"; }
platform_dir() {
  for d in "$SDK/platforms/android-$1" "$SDK"/platforms/"android-$1".[0-9]*; do
    [ -f "$d/android.jar" ] && { echo "$d"; return 0; }
  done
  return 1
}
if [ -n "$COMPILE_SDK" ] && ! platform_dir "$COMPILE_SDK" >/dev/null; then
  info "Installing platform for compileSdk $COMPILE_SDK"
  ensure_repo_xml
  arc=""
  for pkg in "platforms;android-$COMPILE_SDK" "platforms;android-$COMPILE_SDK.0"; do
    arc=$(archive_block "$DL/repository2-3.xml" "$pkg" "")
    [ -n "$arc" ] && { info "Package: $pkg"; break; }
  done
  [ -n "$arc" ] || die "Platform for compileSdk $COMPILE_SDK not found in the Google index ($SDK_REPO_XML)"
  url=$(xml_field "$arc" url); sha1=$(printf '%s\n' "$arc" | grep -oE '<checksum type="sha1">[0-9a-f]+' | sed 's/.*>//')
  [ -n "$url" ] && [ -n "$sha1" ] || die "Failed to read url/checksum for platform $COMPILE_SDK"
  zip="$DL/$(basename "$url")"
  fetch_verified "$SDK_DL_BASE$url" "$zip" sha1 "$sha1"
  tmp="$SDK/platforms/.tmp-$COMPILE_SDK"; rmq -rf "$tmp"; mkdir -p "$tmp"
  extract_zip "$zip" "$tmp"
  src=$(find "$tmp" -maxdepth 3 -name android.jar -exec dirname {} \; | head -1)
  [ -n "$src" ] || { rmq -rf "$tmp"; die "$zip does not contain android.jar"; }
  dest="$SDK/platforms/$(basename "$src")"; rmq -rf "$dest"; mv "$src" "$dest"; rmq -rf "$tmp"
fi
STALE_SDK_DIRS=""
for d in "$SDK"/platforms/*.old.*; do
  if [ -d "$d" ]; then STALE_SDK_DIRS="$STALE_SDK_DIRS $d"; fi
done
for d in "$SDK"/platforms/"android-$COMPILE_SDK".[0-9]*-[0-9]*; do
  [ -d "$d" ] || continue
  base="${d%-*}"
  if [ ! -d "$base" ]; then mv "$d" "$base"
  elif [ -f "$d/package.xml" ] && [ ! -f "$base/package.xml" ]; then mv "$base" "$base.old.$$"; mv "$d" "$base"; STALE_SDK_DIRS="$STALE_SDK_DIRS $base.old.$$"
  elif [ -f "$base/android.jar" ]; then STALE_SDK_DIRS="$STALE_SDK_DIRS $d"
  fi
done
if [ -n "$COMPILE_SDK" ]; then
  PLATFORM_DIR=$(platform_dir "$COMPILE_SDK")
  ok "compileSdk $COMPILE_SDK platform is ready ($PLATFORM_DIR/android.jar)"
  case "$(basename "$PLATFORM_DIR")" in
    android-*.*) alias_dir="$SDK/platforms/${PLATFORM_DIR##*/}"; alias_dir="${alias_dir%.*}"; ln -sfn "$(basename "$PLATFORM_DIR")" "$alias_dir" ;;
  esac
fi
ok "ANDROID_HOME=$SDK"

step "Native build-tools for ARM64"
bt_source() {
  case "$1" in
    lzhiyong-aarch64) echo "Lzhiyong android-sdk-tools 37.0.0 (static)|https://github.com/Lzhiyong/android-sdk-tools/releases/download/37.0.0/android-sdk-tools-static-aarch64.zip|sha256|f6a4783f86e4edb164df6e5444681f817039f5a75f626299e55904e82795e234|zip" ;;
    androidide-arm64)  echo "AndroidIDE-Dev platform-tools v35.0.2|https://github.com/AndroidIDE-Dev/platform-tools/releases/download/v35.0.2/aapt2-arm64-v8a|sha256|db737b3bbee99dd8a9e56108cc05d032597874d3f8ac557a69f3c5de5efaf57f|bin" ;;
    androidide-armv7)  echo "AndroidIDE-Dev platform-tools v35.0.2|https://github.com/AndroidIDE-Dev/platform-tools/releases/download/v35.0.2/aapt2-armeabi-v7a|sha256|ab227d776134dc4837c8dc03f3a6e7f69d856b9518e0d404d159005f21e2b904|bin" ;;
    lzhiyong-arm)      echo "Lzhiyong android-sdk-tools 37.0.0 (static, arm)|https://github.com/Lzhiyong/android-sdk-tools/releases/download/37.0.0/android-sdk-tools-static-arm.zip|sha256|2457193a5544107d8abbe2286bad2bf8a9ebc7e5aa1464598a827462fd1ca3d6|zip" ;;
  esac
}
aapt2_selftest() {
  [ -x "$1" ] || return 1
  "$1" version >/dev/null 2>&1 || return 1
  if [ -n "$PLATFORM_DIR" ] && [ -f "$PLATFORM_DIR/android.jar" ]; then
    "$1" convert -o "$ENV_DIR/.aapt2-selftest.apk" "$PLATFORM_DIR/android.jar" >/dev/null 2>&1 || { rmq -f "$ENV_DIR/.aapt2-selftest.apk"; return 1; }
    rmq -f "$ENV_DIR/.aapt2-selftest.apk"
  fi
  return 0
}
ARCH=$(uname -m); AAPT2_BIN="${AAPT2_BIN:-}"
case "$ARCH" in
  x86_64|amd64) [ -n "$AAPT2_BIN" ] || ok "x86_64: official tools run natively, no replacement needed"; BT_SOURCES="" ;;
  aarch64|arm64|armv8b) BT_SOURCES="lzhiyong-aarch64 androidide-arm64" ;;
  armv7l|armv8l|armv6l) BT_SOURCES="androidide-armv7 lzhiyong-arm" ;;
  *) warn "Architecture $ARCH is not supported — keeping the official aapt2"; BT_SOURCES="" ;;
esac
if [ -n "$BT_SOURCES" ]; then
  if [ -z "$AAPT2_BIN" ]; then
    AAPT2_BIN="$ENV_DIR/bin/aapt2"
    if aapt2_selftest "$AAPT2_BIN"; then
      ok "already installed: $("$AAPT2_BIN" version 2>&1)"
    elif [ -n "${AAPT2_URL:-}" ]; then
      [ -n "${AAPT2_SHA256:-}" ] || die "AAPT2_URL is set but AAPT2_SHA256 is not"
      fetch_verified "$AAPT2_URL" "$AAPT2_BIN" sha256 "$AAPT2_SHA256"; chmod +x "$AAPT2_BIN"
      aapt2_selftest "$AAPT2_BIN" || die "aapt2 from $AAPT2_URL failed the self-test"
    else
      for src in $BT_SOURCES; do
        line=$(bt_source "$src")
        name=${line%%|*}; rest=${line#*|}; url=${rest%%|*}; rest=${rest#*|}; sum_type=${rest%%|*}; rest=${rest#*|}; sum=${rest%%|*}; kind=${rest#*|}
        info "Installing native build-tools: $name"
        if [ "$kind" = zip ]; then
          zipf="$DL/$(basename "$url")"
          fetch_verified "$url" "$zipf" "$sum_type" "$sum" || continue
          tmp="$ENV_DIR/.bt-tmp"; rmq -rf "$tmp"; mkdir -p "$tmp"
          extract_zip "$zipf" "$tmp" || { rmq -rf "$tmp"; continue; }
          for b in aapt2 aidl aapt zipalign dexdump split-select; do
            [ -f "$tmp/build-tools/$b" ] && cp -f "$tmp/build-tools/$b" "$ENV_DIR/bin/$b" && chmod +x "$ENV_DIR/bin/$b"
          done
          rmq -rf "$tmp"
        else
          fetch_verified "$url" "$AAPT2_BIN" "$sum_type" "$sum" || continue
          chmod +x "$AAPT2_BIN"
        fi
        aapt2_selftest "$AAPT2_BIN" && break
        warn "$name: self-test failed, trying the next source"
      done
    fi
  fi
  aapt2_selftest "$AAPT2_BIN" || die "aapt2 ($AAPT2_BIN) does not run or cannot read android.jar for API ${COMPILE_SDK:-?}. Provide a working aapt2 via AAPT2_BIN or AAPT2_URL+AAPT2_SHA256"
  AAPT2_VER=$("$AAPT2_BIN" version 2>&1)
  ok "aapt2: $AAPT2_VER — verified on API ${COMPILE_SDK:-?}"
  ok "tools: $(ls -1 "$ENV_DIR/bin" | tr '\n' ' ')"
fi
elf_machine() { od -An -tu1 -j18 -N1 "$1" 2>/dev/null | tr -d ' '; }
patch_build_tools() {
  for bt in "$SDK"/build-tools/*/; do
    [ -d "$bt" ] || continue
    for b in aidl aapt zipalign dexdump split-select; do
      [ -x "$ENV_DIR/bin/$b" ] || continue
      [ -f "$bt$b" ] && [ ! -L "$bt$b" ] && [ "$(elf_machine "$bt$b")" = 62 ] && ln -sf "$ENV_DIR/bin/$b" "$bt$b"
    done
  done
  return 0
}
patch_build_tools

if [ "$USES_NDK" = 1 ]; then
  step "NDK (native code: $([ "$USES_CMAKE" = 1 ] && echo CMake || echo ndk-build))"
  NDK="$ENV_DIR/ndk/$NDK_NAME"
  if [ ! -x "$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/clang" ]; then
    info "Downloading NDK r29 (aarch64)"
    fetch_verified "$NDK_URL" "$DL/$NDK_NAME-aarch64.tar.xz" sha256 "$NDK_SHA256"
    info "Extracting NDK"
    rmq -rf "$NDK"; tar -xJf "$DL/$NDK_NAME-aarch64.tar.xz" -C "$ENV_DIR/ndk" || die "Failed to extract NDK"
    [ -x "$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/clang" ] || die "The extracted NDK has no clang"
  else
    ok "NDK r29 is already installed"
  fi
  "$NDK/toolchains/llvm/prebuilt/linux-x86_64/bin/clang" --version | head -1 | sed 's/^/ -> clang: /'
  ndk_alias() {
    v="$1"; A="$SDK/ndk/$v"
    if [ -e "$A" ] && [ ! -L "$A/toolchains" ]; then
      warn "SDK/ndk/$v exists and is not a symlink — skipping"
      return 0
    fi
    mkdir -p "$A"
    for e in toolchains prebuilt build sources sysroot shader-tools simpleperf ndk-build ndk-gdb ndk-which python-packages wrap.sh meta; do
      [ -e "$NDK/$e" ] && ln -sfn "$NDK/$e" "$A/$e"
    done
    if ! grep -q "Pkg.Revision = $v\$" "$A/source.properties" 2>/dev/null; then
      printf 'Pkg.Desc = Android NDK\nPkg.Revision = %s\nPkg.BaseRevision = %s\n' "$v" "$NDK_REVISION" > "$A/source.properties"
    fi
    return 0
  }
  for v in $NDK_DEFAULT_ALIASES ${NDK_VERSION:-}; do ndk_alias "$v"; done
  ok "SDK/ndk/: $(ls -1 "$SDK/ndk" | tr '\n' ' ')"
else
  step "NDK not required"
fi

if [ "$USES_CMAKE" = 1 ]; then
  step "CMake $CMAKE_VERSION and Ninja"
  cmake_alias() {
    v="$1"; B="$SDK/cmake/$v/bin"; mkdir -p "$B"
    printf '%s\n' "Pkg.Desc = CMake" "Pkg.Revision = $v" > "$SDK/cmake/$v/source.properties"
    printf '#!/bin/sh\nif [ "$1" = "--version" ]; then echo "cmake version %s"; exit 0; fi\nexec %s "$@"\n' "$v" "$(command -v cmake)" > "$B/cmake"
    printf '#!/bin/sh\nexec %s "$@"\n' "$(command -v ninja)" > "$B/ninja"
    chmod +x "$B/cmake" "$B/ninja"
  }
  cmake_alias "$CMAKE_VERSION"
  [ "$CMAKE_VERSION" = "$CMAKE_DEFAULT_VERSION" ] || cmake_alias "$CMAKE_DEFAULT_VERSION"
  ok "SDK/cmake/: $(ls -1 "$SDK/cmake" | tr '\n' ' ') (cmake $(cmake --version | head -1 | cut -d' ' -f3), ninja $(ninja --version))"
else
  step "CMake not required"
fi

step "Gradle: $TASK${GRADLE_EXTRA:+ $GRADLE_EXTRA}"
GUH="${GRADLE_USER_HOME:-${HOME:-/root}/.gradle}"
if ! (mkdir -p "$GUH" 2>/dev/null && [ -w "$GUH" ]); then GUH="$ENV_DIR/gradle-home"; mkdir -p "$GUH"; fi
export ANDROID_HOME="$SDK" ANDROID_SDK_ROOT="$SDK" GRADLE_USER_HOME="$GUH"
export PATH="$JAVA_HOME/bin:$PATH"
{
  printf '%s\n' "# Android build environment ($(date '+%Y-%m-%d %H:%M')). Source it with: . $ENV_DIR/env.sh"
  printf 'export JAVA_HOME=%s\n' "$JAVA_HOME"
  printf 'export ANDROID_HOME=%s\nexport ANDROID_SDK_ROOT=%s\n' "$SDK" "$SDK"
  printf 'export GRADLE_USER_HOME=%s\n' "$GUH"
  printf 'export PATH="$JAVA_HOME/bin:$PATH"\n'
  [ -n "$AAPT2_BIN" ] && { printf 'export AAPT2=%s\n' "$AAPT2_BIN"; printf '%s\n' 'agradlew() { sh ./gradlew -Pandroid.aapt2FromMavenOverride="$AAPT2" -Pandroid.suppressUnsupportedOptionWarnings=android.aapt2FromMavenOverride "$@"; }'; }
} > "$ENV_DIR/env.sh"

cd "$PROJECT_DIR"
set -- $TASK
[ -n "$AAPT2_BIN" ] && set -- -Pandroid.aapt2FromMavenOverride="$AAPT2_BIN" -Pandroid.suppressUnsupportedOptionWarnings=android.aapt2FromMavenOverride "$@"
set -- "$@" --console=plain
[ -n "$GRADLE_EXTRA" ] && set -- "$@" $GRADLE_EXTRA
printf '%s\n' "JAVA_HOME=$JAVA_HOME" "ANDROID_HOME=$ANDROID_HOME" "command: sh ./gradlew $*"
RC=0
sh ./gradlew "$@" || RC=$?
patch_build_tools
if [ "$RC" -eq 0 ]; then
  mkdir -p "$PROJECT_DIR/.gradle"
  TF="$PROJECT_DIR/.gradle/gradle-android-builder.tasks"
  if sh ./gradlew tasks --all --console=plain -q 2>/dev/null | grep -E '^[A-Za-z:][A-Za-z0-9:_-]* - ' > "$TF.tmp" && [ -s "$TF.tmp" ]; then mv -f "$TF.tmp" "$TF"; else rm -f "$TF.tmp"; fi
fi
if [ "$RC" -ne 0 ]; then
  die "Build failed (exit code $RC). Daemon logs: $GUH/daemon/*/daemon-*.out.log"
fi
if [ -n "$STALE_SDK_DIRS" ]; then
  info "Removing duplicate SDK platform directories in the background"
  for d in $STALE_SDK_DIRS; do nohup rm -rf "$d" >/dev/null 2>&1 & done
fi
info "Done"
