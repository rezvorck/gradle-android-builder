#!/bin/sh
# Gradle Android Builder — one script for everything. Runs inside Acode's Alpine terminal.
#
#   sh android-env.sh <project dir> <gradle task | lsp> [gradlew args]   (the plugin's normal call)
#       Installs/updates the environment (apk packages, JDK, SDK platform, build-tools, NDK/cmake when needed), runs the
#       Gradle task, and prepares the project for the language servers. Pseudo-task "lsp" = environment + servers only.
#   sh android-env.sh lsp-install [-r] [java kotlin xml | all]            servers into ~/.android-build-env/lsp (-r removes)
#   sh android-env.sh lsp-project [all|classpath|classpath-only|eclipse|kls|cxx|schemas|gitignore] [projectDir]
#                                                                       .project/.classpath, kls-classpath.sh, compile_commands.json
#   sh android-env.sh xsd-gen <platform-dir> <output-dir>                 Android XML schemas for LemMinX (sh + awk)
#
# Environment: ANDROID_BUILD_ENV (default ~/.android-build-env), ANDROID_LSP="java kotlin xml" (servers to install on every
# build), ANDROID_LSP_REMOVE=1 (remove them), ANDROID_LSP_STAMP=<ts> (readiness marker .gradle/lsp-prepared-<ts>).
# C/C++ is served by Acode's built-in clangd; the build only generates compile_commands.json for it.
set -eu

SELF_DIR=$(cd "$(dirname "$0")" && pwd -P); SELF_PATH="$SELF_DIR/$(basename "$0")"
ENV_DIR="${ANDROID_BUILD_ENV:-${HOME:-/root}/.android-build-env}"

if [ -t 1 ] && [ -z "${NO_COLOR:-}" ]; then
  C_B='\033[1;34m'; C_G='\033[1;32m'; C_Y='\033[1;33m'; C_R='\033[1;31m'; C_0='\033[0m'
else
  C_B=''; C_G=''; C_Y=''; C_R=''; C_0=''
fi
info() { printf "${C_B}==> %s${C_0}\n" "$*"; }
ok()   { printf "${C_G} -> %s${C_0}\n" "$*"; }
warn() { printf "${C_Y} !  %s${C_0}\n" "$*" >&2; }
die()  { printf "${C_R}!!! %s${C_0}\n" "$*" >&2; build_marker || true; exit 1; }
# Readiness marker of the plugin (ANDROID_LSP_STAMP=<ts>): .gradle/lsp-prepared-<ts> tells the plugin that the project
# files are ready (it then refreshes the servers). Also written by die(), so the servers the plugin stopped for the
# build are re-attached even when the build fails.
build_marker() { [ -n "${ANDROID_LSP_STAMP:-}" ] && [ -n "${PROJECT_DIR:-}" ] && { mkdir -p "$PROJECT_DIR/.gradle"; : > "$PROJECT_DIR/.gradle/lsp-prepared-$ANDROID_LSP_STAMP"; }; return 0; }
has()  { command -v "$1" >/dev/null 2>&1; }
# All deletions go through busybox rm explicitly: /bin/rm on this system is a wrapper that recurses through directory
# symlinks (unlinking the TARGET's files) and ignores the flags — fatal for `rm -rf` on a tree containing such links.
rmq()  { busybox rm "$@" 2>&1 | grep -v '^$' >&2 || true; }
# Newest real SDK platform directory with android.jar: android-NN or android-NN.M (the NN alias is a symlink, .old.* are
# duplicates being removed in the background after a build) — the one place that picks a platform for the LSP files.
sdk_platform_dir() {
  for d in "$SDK"/platforms/android-[0-9]*; do
    [ -d "$d" ] && [ ! -L "$d" ] && [ -f "$d/android.jar" ] || continue
    case "$d" in *.old.*) continue ;; esac
    echo "$d"
  done | sort -V | tail -1
}
STEP_N=8; STEP=0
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
  # unzip: Info-ZIP or the busybox applet, installed on demand
  has unzip || apk add --no-cache unzip >/dev/null 2>&1 || die "unzip is required to extract $1"
  unzip -q -o "$1" -d "$2" || die "unzip failed to extract $1"
}

lsp_enabled() {
  [ -d "$ENV_DIR/lsp/bin" ] || return 1
  { [ -x "$ENV_DIR/lsp/bin/jdtls" ] || [ -x "$ENV_DIR/lsp/bin/kotlin-language-server" ] || [ -x "$ENV_DIR/lsp/bin/lemminx" ]; } || return 1
  [ -z "$LSP_SEL" ] && [ -n "${ANDROID_LSP+x}" ] && return 1   # every language switched off in the plugin settings
  return 0
}
# Language selection of the plugin settings: ANDROID_LSP="java kotlin xml" (set, possibly empty = all off);
# unset (a manual run) = every installed server.
lang_wanted() {
  [ -z "${ANDROID_LSP+x}" ] && return 0
  case " $ANDROID_LSP " in *" $1 "*) return 0 ;; *) return 1 ;; esac
}

usage() {
  sed -n '/^#   sh android-env.sh/,/^# C\/C++/p' "$SELF_PATH" | sed 's/^# \{0,1\}//'
}

# ========================================================================================================== language servers
# Installers for Eclipse JDT LS, kotlin-language-server and LemMinX (+ the server wrappers in $ENV_DIR/lsp/bin), the
# project files for them and the Android XML schema generator. Subshell functions: `set -e` and `exit` stay local.
lsp_install() (
set -e   # any failure aborts the installation
ENV_DIR="${ANDROID_BUILD_ENV:-${HOME:-/root}/.android-build-env}"
LSP="$ENV_DIR/lsp"; BIN="$LSP/bin"; DL="$ENV_DIR/downloads"; mkdir -p "$LSP" "$BIN" "$DL" "$LSP/kls-db"   # kls-db: kotlin-language-server symbol index (storagePath)
JDTLS_URL="https://download.eclipse.org/jdtls/snapshots/jdt-language-server-1.61.0-202609031315.tar.gz"
JDTLS_SHA256="338e7e73d61836651ba2453919a0d34fa763eb4e7c03342092309bffb8934c64"
KLS_URL="https://github.com/fwcd/kotlin-language-server/releases/download/1.3.13/server.zip"
KLS_SHA256="4fe7d71d087b307c7869036171bd9d8c6a4284cd7c25b89098b0a24eb2d9b6d2"
LEMMINX_URL="https://repo.eclipse.org/content/repositories/lemminx-releases/org/eclipse/lemminx/org.eclipse.lemminx/0.40.0/org.eclipse.lemminx-0.40.0-uber.jar"
LEMMINX_SHA256="f6a38e11f0b1b2e210bec34be0786d10c431ed8276d0c4ddfa359ff88bf6949b"

REMOVE=0; [ "${1:-}" = "-r" ] && { REMOVE=1; shift; }
SEL="${*:-}"; [ -z "$SEL" ] || [ "$SEL" = all ] && SEL="java kotlin xml"
want() { case " $SEL " in *" $1 "*) return 0 ;; *) return 1 ;; esac; }
installed_java()   { [ -x "$BIN/jdtls" ] && [ -d "$LSP/jdtls/plugins" ]; }
installed_kotlin() { [ -x "$BIN/kotlin-language-server" ] && [ -d "$LSP/kotlin-language-server/server/lib" ]; }
installed_xml()    { [ -x "$BIN/lemminx" ] && [ -f "$LSP/lemminx/org.eclipse.lemminx-0.40.0-uber.jar" ] && [ -f "$LSP/schemas/android-layout.xsd" ]; }

# ----------------------------------------------------------------------------- remove
if [ "$REMOVE" = 1 ]; then
  info "Removing language servers from $LSP"
  rmq -rf "$LSP"; [ -L /usr/local/bin/clangd ] && rmq -f /usr/local/bin/clangd
  rmq -f "${HOME:-/public}/.config/kotlin-language-server/classpath.sh"; rmdir "${HOME:-/public}/.config/kotlin-language-server" 2>/dev/null || true
  ok "removed (apk packages such as clang19-extra-tools and openjdk are left in place)"; exit 0
fi

# ----------------------------------------------------------------------------- individual servers
if want java && ! installed_java; then
  info "Eclipse JDT Language Server 1.61.0"
  fetch_verified "$JDTLS_URL" "$DL/jdt-language-server-1.61.0.tar.gz" sha256 "$JDTLS_SHA256"
  rmq -rf "$LSP/jdtls"; mkdir -p "$LSP/jdtls"; tar -xzf "$DL/jdt-language-server-1.61.0.tar.gz" -C "$LSP/jdtls" || die "Failed to extract jdt.ls"
fi
if want kotlin && ! installed_kotlin; then
  info "kotlin-language-server 1.3.13"
  fetch_verified "$KLS_URL" "$DL/kotlin-language-server-1.3.13-server.zip" sha256 "$KLS_SHA256"
  rmq -rf "$LSP/kotlin-language-server"; extract_zip "$DL/kotlin-language-server-1.3.13-server.zip" "$LSP/kotlin-language-server"
fi
if want xml && [ ! -f "$LSP/lemminx/org.eclipse.lemminx-0.40.0-uber.jar" ]; then
  info "LemMinX 0.40.0"
  mkdir -p "$LSP/lemminx"; fetch_verified "$LEMMINX_URL" "$LSP/lemminx/org.eclipse.lemminx-0.40.0-uber.jar" sha256 "$LEMMINX_SHA256"
fi
# ----------------------------------------------------------------------------- helper scripts and wrappers
# this script is the only tool file: keep a copy next to the server wrappers (kls-classpath.sh in the projects calls it)
if [ "$SELF_PATH" != "$BIN/android-env.sh" ]; then cp -f "$SELF_PATH" "$BIN/android-env.sh"; chmod +x "$BIN/android-env.sh"; fi
rmq -f "$BIN/lsp-install.sh" "$BIN/android-xsd-gen.py" "$BIN/android-xsd-gen.java" "$BIN/android-xsd-gen.sh" "$BIN/android-classpath.init.gradle" "$BIN/root-proxy.py" "$BIN/android-classpath.sh" "$BIN/android-eclipse-project.sh" "$BIN/android-compile-commands.sh" "$BIN/kls-classpath.sh"   # retired: everything lives in android-env.sh
printf '#!/bin/sh\n# compatibility for kls-classpath.sh files written by older versions\nexec sh "$(dirname "$0")/android-env.sh" lsp-project "$@"\n' > "$BIN/lsp-project.sh"; chmod +x "$BIN/lsp-project.sh"

cat > "$BIN/lsp-env.sh" <<'EOS'
# Shared settings for the language servers (sourced by bin/jdtls, bin/kotlin-language-server, bin/lemminx).
# JDK: whatever Gradle Android Builder installed (17–21): JAVA_HOME if set, then env.sh of the plugin, then apk layouts.
lsp_java_home() {
  if [ -n "${JAVA_HOME:-}" ] && [ -x "$JAVA_HOME/bin/java" ]; then return 0; fi
  if [ -f "${HOME:-/public}/.android-build-env/env.sh" ]; then
    JAVA_HOME=$( . "${HOME:-/public}/.android-build-env/env.sh" 2>/dev/null; echo "$JAVA_HOME" )
    [ -x "${JAVA_HOME:-}/bin/java" ] && return 0
  fi
  for c in /usr/lib/jvm/java-21-openjdk /usr/lib/jvm/java-17-openjdk /usr/lib/jvm/default-jvm; do
    [ -x "$c/bin/java" ] && { JAVA_HOME="$c"; return 0; }
  done
  unset JAVA_HOME
  command -v java >/dev/null 2>&1
}
# Light JVM: SerialGC (no GC threads), capped metaspace/code cache, small thread stacks — keeps resident memory low.
LSP_JVM_LIGHT="-XX:+UseSerialGC -XX:MaxMetaspaceSize=192m -Xss512k -XX:ReservedCodeCacheSize=48m -XX:-UsePerfData"
EOS
if installed_java || [ -d "$LSP/jdtls/plugins" ]; then cat > "$BIN/jdtls" <<'EOS'
#!/bin/sh
# Eclipse JDT Language Server (Java) for Acode — needs JDK 17–21 (installed by Gradle Android Builder). Heap capped at 1 GB.
# Plain sh: starts the Equinox launcher jar directly, no Python (the upstream bin/jdtls launcher is a Python script).
# Acode runs ONE instance for all open folders: projects arrive as workspace folders and are imported on the fly. The
# Eclipse workspace is per process (-data), otherwise instances would share project metadata. Old workspaces go after a day.
LSP="${ANDROID_BUILD_ENV:-${HOME:-/public}/.android-build-env}/lsp"
. "$LSP/bin/lsp-env.sh"
lsp_java_home || { echo "jdt.ls: JDK 17–21 not found (build the project once with Gradle Android Builder)" >&2; exit 1; }
[ -n "${JAVA_HOME:-}" ] && export PATH="$JAVA_HOME/bin:$PATH"
export JAVA_HOME
JDTLS_DATA="${JDTLS_DATA:-${HOME:-/public}/.cache/jdtls/$$}"
mkdir -p "$JDTLS_DATA" && find "${JDTLS_DATA%/*}" -mindepth 1 -maxdepth 1 -type d -mtime +1 -exec busybox rm -rf {} + 2>/dev/null
# Same command line as the upstream launcher (bin/jdtls, a Python script): the Equinox launcher jar with the jdt.ls product.
LAUNCHER=$(ls "$LSP"/jdtls/plugins/org.eclipse.equinox.launcher_*.jar 2>/dev/null | head -1)
[ -n "$LAUNCHER" ] || { echo "jdt.ls: equinox launcher jar not found in $LSP/jdtls/plugins" >&2; exit 1; }
JVM="${JAVA_HOME:+$JAVA_HOME/bin/java}"; JVM="${JVM:-java}"
# shellcheck disable=SC2086
exec "$JVM" -Declipse.application=org.eclipse.jdt.ls.core.id1 -Dosgi.bundles.defaultStartLevel=4 -Declipse.product=org.eclipse.jdt.ls.core.product \
  -Dosgi.checkConfiguration=true -Dosgi.sharedConfiguration.area="$LSP/jdtls/config_linux" -Dosgi.sharedConfiguration.area.readOnly=true -Dosgi.configuration.cascaded=true \
  --add-modules=ALL-SYSTEM --add-opens java.base/java.util=ALL-UNNAMED --add-opens java.base/java.lang=ALL-UNNAMED \
  -Xms64m -Xmx1024m $LSP_JVM_LIGHT -jar "$LAUNCHER" -data "$JDTLS_DATA" "$@"
EOS
fi
if installed_kotlin || [ -d "$LSP/kotlin-language-server/server/lib" ]; then cat > "$BIN/kotlin-language-server" <<'EOS'
#!/bin/sh
# fwcd kotlin-language-server for Acode — needs JDK 17–21. Heap capped at 1 GB. One instance for all open folders: the
# classpath comes from ~/.config/kotlin-language-server/classpath.sh (the union over the plugin's projects) or, without
# it, from each folder's kls-classpath.sh (which must be executable); its symbol index lives in $LSP/kls-db (storagePath).
LSP="${ANDROID_BUILD_ENV:-${HOME:-/public}/.android-build-env}/lsp"
. "$LSP/bin/lsp-env.sh"
lsp_java_home || { echo "kotlin-language-server: JDK 17–21 not found" >&2; exit 1; }
[ -n "${JAVA_HOME:-}" ] && export PATH="$JAVA_HOME/bin:$PATH"
export JAVA_HOME
JAVA_OPTS="-Xms64m -Xmx1024m $LSP_JVM_LIGHT ${JAVA_OPTS:-}"
export JAVA_OPTS
exec "$LSP/kotlin-language-server/server/bin/kotlin-language-server" "$@"
EOS
fi
if [ -f "$LSP/lemminx/org.eclipse.lemminx-0.40.0-uber.jar" ]; then cat > "$BIN/lemminx" <<'EOS'
#!/bin/sh
# Eclipse LemMinX (XML) for Acode — needs JDK 17–21. Heap capped at 384 MB, C1-only JIT: XML support stays light.
LSP="${ANDROID_BUILD_ENV:-${HOME:-/public}/.android-build-env}/lsp"
. "$LSP/bin/lsp-env.sh"
lsp_java_home || { echo "lemminx: JDK 17–21 not found" >&2; exit 1; }
[ -n "${JAVA_HOME:-}" ] && export PATH="$JAVA_HOME/bin:$PATH"
JVM="${JAVA_HOME:+$JAVA_HOME/bin/java}"; JVM="${JVM:-java}"
# shellcheck disable=SC2086
exec "$JVM" -Xms32m -Xmx384m $LSP_JVM_LIGHT -XX:TieredStopAtLevel=1 -jar "$LSP/lemminx/org.eclipse.lemminx-0.40.0-uber.jar" "$@"
EOS
fi
chmod +x "$BIN"/jdtls "$BIN"/kotlin-language-server "$BIN"/lemminx 2>/dev/null || true

# kotlin-language-server's GLOBAL classpath script (~/.config/kotlin-language-server/classpath.sh, run by the server with the
# first workspace root as the working directory): prints the union of the classpaths of the projects the plugin lists in
# lsp/kls-roots.txt. A fresh project's own kls-classpath.sh is not executable until its first build, and KLS ignores
# non-executable scripts (ShellClassPathResolver) — without the global script the Kotlin server starts without a classpath.
KLS_CFG="${HOME:-/public}/.config/kotlin-language-server"; mkdir -p "$KLS_CFG"
cat > "$KLS_CFG/classpath.sh" <<'EOS'
#!/bin/sh
# kotlin-language-server runs this (its global classpath script) with the first workspace root as the working directory
# and expects ONE line of ':'-joined jar paths: the union over the Gradle Android Builder projects in lsp/kls-roots.txt.
ENV="${ANDROID_BUILD_ENV:-${HOME:-/public}/.android-build-env}"
ROOTS=$(cat "$ENV/lsp/kls-roots.txt" 2>/dev/null); [ -n "$ROOTS" ] || ROOTS="$PWD"
for r in $ROOTS; do [ -f "$r/gradlew" ] && sh "$ENV/lsp/bin/android-env.sh" lsp-project classpath-only "$r" 2>/dev/null; done | tr ':' '\n' | awk 'NF && !seen[$0]++' | paste -sd: -
EOS
chmod +x "$KLS_CFG/classpath.sh"

# ----------------------------------------------------------------------------- Android XML schemas (from the installed SDK platform)
# schemas: xsd_gen (plain sh + awk, busybox or GNU awk; unzip); no Python, no JDK needed.
if [ -f "$LSP/lemminx/org.eclipse.lemminx-0.40.0-uber.jar" ] && command -v awk >/dev/null 2>&1 && command -v unzip >/dev/null 2>&1; then
  SDK="${ANDROID_HOME:-}"; [ -d "$SDK/platforms" ] || SDK="$ENV_DIR/android-sdk"; [ -d "$SDK/platforms" ] || SDK="${HOME:-/public}/.android-build-env/android-sdk"
  PLATFORM=$(sdk_platform_dir)
  STAMP="$LSP/schemas/.platform"
  if [ -n "$PLATFORM" ] && [ -d "$PLATFORM/data/res/values" ] && [ "$(cat "$STAMP" 2>/dev/null || true)" != "$PLATFORM" ]; then
    info "Generating Android XML schemas from $(basename "$PLATFORM")"
    xsd_gen "$PLATFORM" "$LSP/schemas" >/dev/null || die "Schema generation failed"
    echo "$PLATFORM" > "$STAMP"; ok "schemas: $(ls -1 "$LSP/schemas" | grep -c xsd) files"
  fi
fi

# ----------------------------------------------------------------------------- summary
info "Language servers in $LSP"
want java   && { installed_java   && ok "java:   JDT LS 1.61.0  -> $BIN/jdtls"                   || warn "java:   not installed"; }
want kotlin && { installed_kotlin && ok "kotlin: kotlin-language-server 1.3.13 -> $BIN/kotlin-language-server" || warn "kotlin: not installed"; }
want xml    && { installed_xml    && ok "xml:    LemMinX 0.40.0 + Android schemas -> $BIN/lemminx"        || warn "xml:    not installed (needs an SDK platform)"; }
rmq -f "$BIN/clangd"   # retired: C/C++ is served by Acode's built-in clangd
)

# ========================================================================================================== project files
# After every successful build: what Gradle reports as the classpath (android.jar, R.jar, dependencies) for jdt.ls and
# kotlin-language-server, .project/.classpath (Eclipse metadata), compile_commands.json for clangd.
CLASSPATH_INIT=$(cat <<'INIT_GRADLE_EOF'
// Prints android.jar and the compile classpath of an Android variant, one path per line,
// for LSP servers (jdt.ls / kotlin-language-server). Same idea as ACS/AndroidIDE:
// boot classpath + compile classpath of the variant, taken from AGP's models.
//
//   sh ./gradlew -q -I ~/.android-build-env/lsp/android-classpath.init.gradle printLspClasspath [-PlspVariant=release]
//
// Runs `printLspClasspath` in every Android module (application or library). AGP 7.x–9.x,
// compatible with org.gradle.configuration-cache=true. Without -PlspClasspathFile the paths go to stdout (one per line).

import org.gradle.api.DefaultTask
import org.gradle.api.file.ConfigurableFileCollection
import org.gradle.api.tasks.Input
import org.gradle.api.tasks.InputFiles
import org.gradle.api.tasks.PathSensitive
import org.gradle.api.tasks.PathSensitivity
import org.gradle.api.tasks.TaskAction

abstract class PrintLspClasspath extends DefaultTask {
    // Input files (not @Internal): run standalone, the task schedules the tasks that build its project dependencies
    // (library jars, R.jar); otherwise their resolution failed with "No task declared this project as part of an input"
    @InputFiles
    @PathSensitive(PathSensitivity.NONE)
    abstract ConfigurableFileCollection getClasspath()
    @Input
    abstract Property<String> getOutputFile()   // -PlspClasspathFile=<file>: append the paths there (collected by the build)

    @TaskAction
    void print() {
        def out = outputFile.orNull
        classpath.files.each { f ->                       // paths only: never runs the tasks that produce them
            if (out) new File(out) << f.absolutePath << '\n'
            else println f.absolutePath
        }
        if (out) println "lsp classpath: ${classpath.files.size()} entries -> ${out}"
    }
}

// beforeProject (one project per block) instead of allprojects: works with org.gradle.unsafe.isolated-projects=true
gradle.beforeProject { project ->
    ["com.android.application", "com.android.library"].each { pluginId ->
        project.pluginManager.withPlugin(pluginId) {
            if (project.tasks.findByName("printLspClasspath") != null) return
            def boot = project.androidComponents.sdkComponents.bootClasspath   // Provider<List<RegularFile>>: android.jar
            def compileClasspaths = [:]                                       // variant name -> FileCollection
            project.androidComponents.onVariants(project.androidComponents.selector().all()) { v -> compileClasspaths[v.name] = v.compileClasspath }
            project.tasks.register("printLspClasspath", PrintLspClasspath) {
                group = "help"
                description = "Prints android.jar and the compile classpath of an Android variant for LSP servers (-PlspVariant=<name>, default debug)"
                def wanted = String.valueOf(project.findProperty("lspVariant") ?: "debug")
                def variant = compileClasspaths.containsKey(wanted) ? wanted : compileClasspaths.keySet().iterator().next()
                classpath.from(project.files(boot))
                classpath.from(compileClasspaths[variant])
                outputFile = project.findProperty("lspClasspathFile")?.toString()
            }
        }
    }
}
// A project without Android modules (plain JVM, or only settings.gradle): the task name must still exist, otherwise
// `gradlew <task> printLspClasspath` fails with "Task 'printLspClasspath' not found".
gradle.beforeProject { project ->
    if (project.path != ":") return
    project.afterEvaluate {
        if (project.tasks.findByName("printLspClasspath") == null) {
            project.tasks.register("printLspClasspath") {
                group = "help"
                description = "No Android module in this build: nothing to print for the language servers"
            }
        }
    }
}
INIT_GRADLE_EOF
)
lsp_project() {
CMD="${1:-all}"; [ $# -gt 0 ] && shift
ENV_DIR="${ANDROID_BUILD_ENV:-${HOME:-/root}/.android-build-env}"
LSP="$ENV_DIR/lsp"; BIN="$LSP/bin"
PROJECT=$(cd "${1:-.}" 2>/dev/null && pwd -P) || PROJECT="$(pwd -P)"
[ -f "$ENV_DIR/env.sh" ] && . "$ENV_DIR/env.sh" 2>/dev/null
SDK="${ANDROID_HOME:-$ENV_DIR/android-sdk}"
[ -d "$SDK/platforms" ] || SDK="${HOME:-/public}/.android-build-env/android-sdk"
pj_java()   { lang_wanted java && [ -x "$BIN/jdtls" ]; }
pj_kotlin() { lang_wanted kotlin && [ -x "$BIN/kotlin-language-server" ]; }
has_clangd()      { command -v clangd >/dev/null 2>&1; }   # Acode's built-in C/C++ server
pj_platform_dir() { sdk_platform_dir; }
is_gradle_project() { [ -f "$PROJECT/gradlew" ] && { [ -f "$PROJECT/settings.gradle" ] || [ -f "$PROJECT/settings.gradle.kts" ]; }; }

pj_classpath() {
  is_gradle_project || return 0
  CACHE="$PROJECT/.gradle/lsp-classpath.txt"; STAMP="$PROJECT/.gradle/lsp-classpath.stamp"
  inputs="$PROJECT/settings.gradle $PROJECT/settings.gradle.kts $PROJECT/gradle/libs.versions.toml $PROJECT/build.gradle $PROJECT/build.gradle.kts"
  for d in "$PROJECT"/*/; do inputs="$inputs $d/build.gradle $d/build.gradle.kts"; done
  if [ -f "$CACHE" ] && [ -f "$STAMP" ] && [ -z "$(find $inputs -newer "$STAMP" 2>/dev/null | head -1)" ]; then return 0; fi
  mkdir -p "$PROJECT/.gradle"
  android_jar=$(sdk_platform_dir); android_jar="${android_jar:+$android_jar/android.jar}"
  gradle_out=""; source="gradle"
  if [ "${LCP_FROM_BUILD:-0}" = 1 ] && [ -s "$PROJECT/.gradle/lsp-classpath.gradled" ]; then
    gradle_out=$(grep -E '^/' "$PROJECT/.gradle/lsp-classpath.gradled" | awk '!seen[$0]++'); source="collected by the build"
  else
  for mode in --offline ""; do
    gradle_out=$(cd "$PROJECT" && INIT=$(mktemp "${TMPDIR:-/tmp}/classpath-init.XXXXXX") && printf '%s\n' "$CLASSPATH_INIT" > "$INIT" && { sh ./gradlew -q $mode -I "$INIT" printLspClasspath 2>/dev/null | grep -E '^/' || true; }; busybox rm -f "$INIT")
    [ -n "$gradle_out" ] && break
  done
  fi
  case "$gradle_out" in *android.jar*) android_jar="" ;; esac
  static=$(find "$PROJECT" -path '*/build/intermediates/*' \( -name 'R.jar' -o -name 'classes.jar' \) 2>/dev/null)
  { echo "$android_jar"; echo "$gradle_out"; echo "$static"; } | grep -E '^/' | while read -r p; do p=$(readlink -f "$p" 2>/dev/null || echo "$p"); [ -e "$p" ] && echo "$p"; done | awk '!seen[$0]++' > "$CACHE"
  touch "$STAMP"; ok "classpath: $(wc -l < "$CACHE" | tr -d ' ') entries ($source)"
}

pj_eclipse() {
  pj_java || return 0
  is_gradle_project || return 0
  pj_classpath
  NAME=$(basename "$PROJECT"); mkdir -p "$PROJECT/.gradle/lsp-bin"
  PD=$(sdk_platform_dir); PLATFORM_JAR="${PD:+$PD/android.jar}"; PLATFORM_SRC=""; [ -n "$PD" ] && [ -f "$PD/android-stubs-src.jar" ] && PLATFORM_SRC="$PD/android-stubs-src.jar"
  {
    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<classpath>'
    for s in $(find "$PROJECT" -mindepth 3 -maxdepth 6 -type d -path '*/src/main/java' -not -path '*/build/*' 2>/dev/null | sed "s#^$PROJECT/##" | sort); do
      printf '  <classpathentry kind="src" path="%s"/>\n' "$s"
    done
    if [ -n "$PLATFORM_JAR" ]; then
      if [ -n "$PLATFORM_SRC" ]; then printf '  <classpathentry kind="lib" path="%s" sourcepath="%s"/>\n' "$PLATFORM_JAR" "$PLATFORM_SRC"
      else printf '  <classpathentry kind="lib" path="%s"/>\n' "$PLATFORM_JAR"; fi
    fi
    if [ -f "$PROJECT/.gradle/lsp-classpath.txt" ]; then
      while read -r l; do
        [ "$(readlink -f "$l" 2>/dev/null || echo "$l")" = "$(readlink -f "$PLATFORM_JAR" 2>/dev/null || echo "$PLATFORM_JAR")" ] && continue   # platform jar once
        [ -e "$l" ] && printf '  <classpathentry kind="lib" path="%s"/>\n' "$l"
      done < "$PROJECT/.gradle/lsp-classpath.txt"
    fi
    for d in "$PROJECT"/*/build/tmp/kotlin-classes/debug; do [ -d "$d" ] && printf '  <classpathentry kind="lib" path="%s"/>\n' "$d"; done
    if ! grep -q '/kotlin-stdlib-[0-9]' "$PROJECT/.gradle/lsp-classpath.txt" 2>/dev/null; then   # the project's own stdlib wins (Kotlin projects)
      for j in "$LSP"/kotlin-language-server/server/lib/kotlin-stdlib-[0-9]*.jar; do [ -f "$j" ] && printf '  <classpathentry kind="lib" path="%s"/>\n' "$j"; done   # Kotlin classes referenced from Java sources of a Java-only project
    fi
    printf '%s\n' '  <classpathentry kind="con" path="org.eclipse.jdt.launching.JRE_CONTAINER"/>' '  <classpathentry kind="output" path=".gradle/lsp-bin"/>' '</classpath>'
  } > "$PROJECT/.classpath"
  {
    printf '%s\n' '<?xml version="1.0" encoding="UTF-8"?>' '<projectDescription>'
    printf '\t<name>%s</name>\n' "$NAME"
    printf '\t<comment>Generated by Gradle Android Builder for the Java language server (Eclipse JDT LS).</comment>\n'
    printf '%s\n' '\t<projects></projects>' '\t<buildSpec>' '\t\t<buildCommand>' '\t\t\t<name>org.eclipse.jdt.core.javabuilder</name>' '\t\t\t<arguments></arguments>' '\t\t</buildCommand>' '\t</buildSpec>' '\t<natures>' '\t\t<nature>org.eclipse.jdt.core.javanature</nature>' '\t</natures>' '</projectDescription>'
  } > "$PROJECT/.project"
  ok "eclipse: .project + .classpath ($(grep -c 'kind="lib"' "$PROJECT/.classpath") libraries)"
}

pj_kls() {
  pj_kotlin || return 0
  is_gradle_project || return 0
  cat > "$PROJECT/kls-classpath.sh" <<EOS
#!/bin/sh
# kotlin-language-server reads <project>/kls-classpath.sh and expects ONE line: jar paths joined with ':'.
# Generated by Gradle Android Builder; every successful build of the project refreshes it (new dependencies included).
exec sh "$BIN/android-env.sh" lsp-project classpath-only "\$(cd "\$(dirname "\$0")" && pwd -P)"
EOS
  chmod +x "$PROJECT/kls-classpath.sh"; ok "kotlin: kls-classpath.sh"
}

pj_cxx() {
  has_clangd || return 0
  cm=$(find "$PROJECT" -maxdepth 6 -name CMakeLists.txt -path '*/src/*' -not -path '*/build/*' -not -path '*/.cxx/*' 2>/dev/null | head -1)
  [ -n "$cm" ] || return 0   # no CMake module: nothing to generate
  NDK=$(ls -d "$ENV_DIR"/ndk/android-ndk-r* 2>/dev/null | head -1 || true)
  [ -n "$NDK" ] || { ok "cxx: NDK not installed yet (first native build installs it)"; return 0; }
  command -v cmake >/dev/null 2>&1 || { ok "cxx: cmake missing (first native build installs it)"; return 0; }
  TOOLCHAIN="${CMAKE_TOOLCHAIN_FILE:-$NDK/build/cmake/android.toolchain.cmake}"; ABI=arm64-v8a
  MINSDK=$(grep -rhoE 'minSdk(Version)?[[:space:]]*(=|\()?[[:space:]]*["'"'"']?[0-9]+' "$PROJECT"/*/build.gradle "$PROJECT"/*/build.gradle.kts 2>/dev/null | grep -oE '[0-9]+$' | sort -n | head -1 || true); MINSDK=${MINSDK:-21}   # minSdk 26, minSdk = 26, minSdk(26)
  TMP="$PROJECT/.gradle/lsp-cxx"; rmq -rf "$TMP"; mkdir -p "$TMP"
  for cm in $(find "$PROJECT" -maxdepth 6 -name CMakeLists.txt -path '*/src/*' -not -path '*/build/*' -not -path '*/.cxx/*' 2>/dev/null | sort); do
    dir=$(dirname "$cm"); mod=$(echo "$dir" | sed "s#^$PROJECT/##; s#/src/.*##")
    if cmake -S "$dir" -B "$TMP/$mod" -G Ninja -DCMAKE_TOOLCHAIN_FILE="$TOOLCHAIN" -DANDROID_ABI="$ABI" -DANDROID_PLATFORM="android-$MINSDK" -DCMAKE_BUILD_TYPE=Debug -DCMAKE_EXPORT_COMPILE_COMMANDS=ON >"$TMP/$mod.log" 2>&1; then
      cp "$TMP/$mod/compile_commands.json" "$TMP/cc-$mod.json" 2>/dev/null || true
    else warn "cxx: cmake failed for $mod: $(grep -iE 'CMake Error' "$TMP/$mod.log" | head -1)"; fi
  done
  # Merge the per-module fragments with plain awk (CMake writes one key per line): "file" made absolute and
  # normalized, "directory" := the file's folder (clangd uses it as the working directory of the compile command).
  rmq -f "$TMP/merged.txt" "$PROJECT/compile_commands.json"
  for f in $(ls "$TMP"/cc-*.json 2>/dev/null | sort); do
    awk '
      function normpath(p,   a, k, i, out, c) {   # /a/../b/./c -> /b/c (like os.path.normpath)
        k = split(p, a, "/"); out = ""
        for (i = 1; i <= k; i++) { c = a[i]; if (c == "" || c == ".") continue; if (c == "..") { sub(/\/[^\/]*$/, "", out); continue }; out = out "/" c }
        return out
      }
      { line = $0; t = line; gsub(/^[ \t]+|[ \t]+$/, "", t)
        if (t == "[" || t == "]") next
        if (t == "{") { n = 0; next }
        if (t == "}" || t == "},") {
          file = ""; dir = ""
          for (i = 1; i <= n; i++) {
            if (obj[i] ~ /^[ \t]*"file":[ \t]*"/) { file = obj[i]; sub(/^[ \t]*"file":[ \t]*"/, "", file); sub(/".*$/, "", file) }
            if (obj[i] ~ /^[ \t]*"directory":[ \t]*"/) { dir = obj[i]; sub(/^[ \t]*"directory":[ \t]*"/, "", dir); sub(/".*$/, "", dir) }
          }
          if (file != "") {
            if (file !~ /^\//) file = dir "/" file
            file = normpath(file); ndir = file; sub(/\/[^\/]*$/, "", ndir)
            print "  {"
            for (i = 1; i <= n; i++) {
              if (obj[i] ~ /^[ \t]*"directory":[ \t]*"/) sub(/"directory": "[^"]*"/, "\"directory\": \"" ndir "\"", obj[i])
              if (obj[i] ~ /^[ \t]*"file":[ \t]*"/) sub(/"file": "[^"]*"/, "\"file\": \"" file "\"", obj[i])
              print obj[i]
            }
            print "  }"
          }
          next
        }
        obj[++n] = line
      }' "$f" >> "$TMP/merged.txt" || true
  done
  if [ -s "$TMP/merged.txt" ]; then
    awk 'BEGIN { print "[" } { if (started && $0 == "  {") print ","; print; if ($0 == "  {") started = 1 } END { print "]" }' "$TMP/merged.txt" > "$PROJECT/compile_commands.json"
    ok "cxx: compile_commands.json ($(grep -c '"file":' "$PROJECT/compile_commands.json") files)"
  else warn "cxx: no compile_commands.json generated"; fi
}

pj_schemas() {
  lang_wanted xml && [ -x "$BIN/lemminx" ] || return 0
  P=$(pj_platform_dir); [ -n "$P" ] || return 0
  STAMP="$LSP/schemas/.platform"; [ "$(cat "$STAMP" 2>/dev/null)" = "$P" ] && return 0
  mkdir -p "$LSP/schemas"; xsd_gen "$P" "$LSP/schemas" >/dev/null 2>&1 && echo "$P" > "$STAMP" && ok "schemas from $(basename "$P")"   # plain sh + awk
  return 0
}

pj_gitignore() {
  [ -f "$PROJECT/.gitignore" ] || touch "$PROJECT/.gitignore"
  add=""   # only the files that are really written for the switched-on languages
  if pj_java; then for l in .project .classpath; do grep -qxF "$l" "$PROJECT/.gitignore" || add="$add $l"; done; fi
  if pj_kotlin; then grep -qxF "kls-classpath.sh" "$PROJECT/.gitignore" || add="$add kls-classpath.sh"; fi
  [ -n "$add" ] && printf '\n# IDE metadata for the language servers (Gradle Android Builder)\n%s\n' "$(echo $add | tr ' ' '\n')" >> "$PROJECT/.gitignore" && ok "gitignore:$add"
  return 0
}

# kotlin-language-server caches the resolved classpath per workspace, keyed by the build file's modification time
# (CachedClassPathResolver). A fresh mtime makes it read the regenerated kls-classpath.sh again when the plugin sends
# workspace/didChangeWatchedFiles after a build. Gradle fingerprints build scripts by content, so touching them is harmless.
pj_touch_buildfiles() { for f in build.gradle build.gradle.kts; do [ -f "$PROJECT/$f" ] && touch "$PROJECT/$f"; done; return 0; }

case "$CMD" in
  all)         pj_schemas; pj_touch_buildfiles; if pj_java || pj_kotlin; then rmq -f "$PROJECT/.gradle/lsp-classpath.stamp"; pj_classpath; fi; pj_eclipse; pj_kls; pj_cxx; pj_gitignore ;;   # after a build: refresh the classpath (R, dependencies) for the Java/Kotlin servers; the build files are touched FIRST so that the regenerated cache is newer than they are and the servers' own kls-classpath.sh calls hit the cache
  classpath)   pj_classpath ;;
  classpath-only) pj_classpath >&2; cat "$PROJECT/.gradle/lsp-classpath.txt" 2>/dev/null | grep -E '^/' | tr '\n' ':' | sed 's/:$//'; echo ;;   # stdout = jar paths only (kotlin-language-server splits it by ':'): status goes to stderr
  eclipse)     pj_eclipse ;;
  kls)         pj_kls ;;
  cxx)         pj_cxx ;;
  schemas)     pj_schemas ;;
  gitignore)   pj_gitignore ;;
  *) echo "usage: sh android-env.sh lsp-project [all|classpath|classpath-only|eclipse|kls|cxx|schemas|gitignore] [projectDir]" >&2; return 2 ;;
esac
build_marker   # readiness marker: the plugin passes ANDROID_LSP_STAMP=<ts> and re-attaches the language servers once it appears (any amount of LSP work, including "cxx" only)
return 0
}

# ========================================================================================================== Android XML schemas
xsd_gen() (
set +e   # errors are handled explicitly (|| exit 1)
PLATFORM=${1:-}; OUT=${2:-}
[ -n "$PLATFORM" ] && [ -n "$OUT" ] || { echo "usage: sh android-env.sh xsd-gen <platform-dir> <output-dir>" >&2; exit 2; }
[ -d "$PLATFORM/data/res/values" ] || { echo "android-xsd-gen: $PLATFORM is not an SDK platform directory" >&2; exit 1; }
export LC_ALL=C
command -v awk >/dev/null 2>&1 || { echo "android-xsd-gen: awk is required" >&2; exit 1; }
command -v unzip >/dev/null 2>&1 || { echo "android-xsd-gen: unzip is required" >&2; exit 1; }
mkdir -p "$OUT" || exit 1
TMP=$(mktemp -d "${TMPDIR:-/tmp}/android-xsd-gen.XXXXXX") || exit 1
trap 'busybox rm -rf "$TMP"' EXIT
cat > "$TMP/entities.txt" <<'XSD_EOF_ENTITIES.TXT'
AElig=Æ
AElig;=Æ
AMP=&
AMP;=&
Aacute=Á
Aacute;=Á
Abreve;=Ă
Acirc=Â
Acirc;=Â
Acy;=А
Afr;=ᵐ4
Agrave=À
Agrave;=À
Alpha;=Α
Amacr;=Ā
And;=⩓
Aogon;=Ą
Aopf;=ᵓ8
ApplyFunction;=⁡
Aring=Å
Aring;=Å
Ascr;=ᵉc
Assign;=≔
Atilde=Ã
Atilde;=Ã
Auml=Ä
Auml;=Ä
Backslash;=∖
Barv;=⫧
Barwed;=⌆
Bcy;=Б
Because;=∵
Bernoullis;=ℬ
Beta;=Β
Bfr;=ᵐ5
Bopf;=ᵓ9
Breve;=˘
Bscr;=ℬ
Bumpeq;=≎
CHcy;=Ч
COPY=©
COPY;=©
Cacute;=Ć
Cap;=⋒
CapitalDifferentialD;=ⅅ
Cayleys;=ℭ
Ccaron;=Č
Ccedil=Ç
Ccedil;=Ç
Ccirc;=Ĉ
Cconint;=∰
Cdot;=Ċ
Cedilla;=¸
CenterDot;=·
Cfr;=ℭ
Chi;=Χ
CircleDot;=⊙
CircleMinus;=⊖
CirclePlus;=⊕
CircleTimes;=⊗
ClockwiseContourIntegral;=∲
CloseCurlyDoubleQuote;=”
CloseCurlyQuote;=’
Colon;=∷
Colone;=⩴
Congruent;=≡
Conint;=∯
ContourIntegral;=∮
Copf;=ℂ
Coproduct;=∐
CounterClockwiseContourIntegral;=∳
Cross;=⨯
Cscr;=ᵉe
Cup;=⋓
CupCap;=≍
DD;=ⅅ
DDotrahd;=⤑
DJcy;=Ђ
DScy;=Ѕ
DZcy;=Џ
Dagger;=‡
Darr;=↡
Dashv;=⫤
Dcaron;=Ď
Dcy;=Д
Del;=∇
Delta;=Δ
Dfr;=ᵐ7
DiacriticalAcute;=´
DiacriticalDot;=˙
DiacriticalDoubleAcute;=˝
DiacriticalGrave;=`
DiacriticalTilde;=˜
Diamond;=⋄
DifferentialD;=ⅆ
Dopf;=ᵓb
Dot;=¨
DotDot;=⃜
DotEqual;=≐
DoubleContourIntegral;=∯
DoubleDot;=¨
DoubleDownArrow;=⇓
DoubleLeftArrow;=⇐
DoubleLeftRightArrow;=⇔
DoubleLeftTee;=⫤
DoubleLongLeftArrow;=⟸
DoubleLongLeftRightArrow;=⟺
DoubleLongRightArrow;=⟹
DoubleRightArrow;=⇒
DoubleRightTee;=⊨
DoubleUpArrow;=⇑
DoubleUpDownArrow;=⇕
DoubleVerticalBar;=∥
DownArrow;=↓
DownArrowBar;=⤓
DownArrowUpArrow;=⇵
DownBreve;=̑
DownLeftRightVector;=⥐
DownLeftTeeVector;=⥞
DownLeftVector;=↽
DownLeftVectorBar;=⥖
DownRightTeeVector;=⥟
DownRightVector;=⇁
DownRightVectorBar;=⥗
DownTee;=⊤
DownTeeArrow;=↧
Downarrow;=⇓
Dscr;=ᵉf
Dstrok;=Đ
ENG;=Ŋ
ETH=Ð
ETH;=Ð
Eacute=É
Eacute;=É
Ecaron;=Ě
Ecirc=Ê
Ecirc;=Ê
Ecy;=Э
Edot;=Ė
Efr;=ᵐ8
Egrave=È
Egrave;=È
Element;=∈
Emacr;=Ē
EmptySmallSquare;=◻
EmptyVerySmallSquare;=▫
Eogon;=Ę
Eopf;=ᵓc
Epsilon;=Ε
Equal;=⩵
EqualTilde;=≂
Equilibrium;=⇌
Escr;=ℰ
Esim;=⩳
Eta;=Η
Euml=Ë
Euml;=Ë
Exists;=∃
ExponentialE;=ⅇ
Fcy;=Ф
Ffr;=ᵐ9
FilledSmallSquare;=◼
FilledVerySmallSquare;=▪
Fopf;=ᵓd
ForAll;=∀
Fouriertrf;=ℱ
Fscr;=ℱ
GJcy;=Ѓ
GT=>
GT;=>
Gamma;=Γ
Gammad;=Ϝ
Gbreve;=Ğ
Gcedil;=Ģ
Gcirc;=Ĝ
Gcy;=Г
Gdot;=Ġ
Gfr;=ᵐa
Gg;=⋙
Gopf;=ᵓe
GreaterEqual;=≥
GreaterEqualLess;=⋛
GreaterFullEqual;=≧
GreaterGreater;=⪢
GreaterLess;=≷
GreaterSlantEqual;=⩾
GreaterTilde;=≳
Gscr;=ᵊ2
Gt;=≫
HARDcy;=Ъ
Hacek;=ˇ
Hat;=^
Hcirc;=Ĥ
Hfr;=ℌ
HilbertSpace;=ℋ
Hopf;=ℍ
HorizontalLine;=─
Hscr;=ℋ
Hstrok;=Ħ
HumpDownHump;=≎
HumpEqual;=≏
IEcy;=Е
IJlig;=Ĳ
IOcy;=Ё
Iacute=Í
Iacute;=Í
Icirc=Î
Icirc;=Î
Icy;=И
Idot;=İ
Ifr;=ℑ
Igrave=Ì
Igrave;=Ì
Im;=ℑ
Imacr;=Ī
ImaginaryI;=ⅈ
Implies;=⇒
Int;=∬
Integral;=∫
Intersection;=⋂
InvisibleComma;=⁣
InvisibleTimes;=⁢
Iogon;=Į
Iopf;=ᵔ0
Iota;=Ι
Iscr;=ℐ
Itilde;=Ĩ
Iukcy;=І
Iuml=Ï
Iuml;=Ï
Jcirc;=Ĵ
Jcy;=Й
Jfr;=ᵐd
Jopf;=ᵔ1
Jscr;=ᵊ5
Jsercy;=Ј
Jukcy;=Є
KHcy;=Х
KJcy;=Ќ
Kappa;=Κ
Kcedil;=Ķ
Kcy;=К
Kfr;=ᵐe
Kopf;=ᵔ2
Kscr;=ᵊ6
LJcy;=Љ
LT=<
LT;=<
Lacute;=Ĺ
Lambda;=Λ
Lang;=⟪
Laplacetrf;=ℒ
Larr;=↞
Lcaron;=Ľ
Lcedil;=Ļ
Lcy;=Л
LeftAngleBracket;=⟨
LeftArrow;=←
LeftArrowBar;=⇤
LeftArrowRightArrow;=⇆
LeftCeiling;=⌈
LeftDoubleBracket;=⟦
LeftDownTeeVector;=⥡
LeftDownVector;=⇃
LeftDownVectorBar;=⥙
LeftFloor;=⌊
LeftRightArrow;=↔
LeftRightVector;=⥎
LeftTee;=⊣
LeftTeeArrow;=↤
LeftTeeVector;=⥚
LeftTriangle;=⊲
LeftTriangleBar;=⧏
LeftTriangleEqual;=⊴
LeftUpDownVector;=⥑
LeftUpTeeVector;=⥠
LeftUpVector;=↿
LeftUpVectorBar;=⥘
LeftVector;=↼
LeftVectorBar;=⥒
Leftarrow;=⇐
Leftrightarrow;=⇔
LessEqualGreater;=⋚
LessFullEqual;=≦
LessGreater;=≶
LessLess;=⪡
LessSlantEqual;=⩽
LessTilde;=≲
Lfr;=ᵐf
Ll;=⋘
Lleftarrow;=⇚
Lmidot;=Ŀ
LongLeftArrow;=⟵
LongLeftRightArrow;=⟷
LongRightArrow;=⟶
Longleftarrow;=⟸
Longleftrightarrow;=⟺
Longrightarrow;=⟹
Lopf;=ᵔ3
LowerLeftArrow;=↙
LowerRightArrow;=↘
Lscr;=ℒ
Lsh;=↰
Lstrok;=Ł
Lt;=≪
Map;=⤅
Mcy;=М
MediumSpace;= 
Mellintrf;=ℳ
Mfr;=ᵑ0
MinusPlus;=∓
Mopf;=ᵔ4
Mscr;=ℳ
Mu;=Μ
NJcy;=Њ
Nacute;=Ń
Ncaron;=Ň
Ncedil;=Ņ
Ncy;=Н
NegativeMediumSpace;=​
NegativeThickSpace;=​
NegativeThinSpace;=​
NegativeVeryThinSpace;=​
NestedGreaterGreater;=≫
NestedLessLess;=≪
NewLine;=

Nfr;=ᵑ1
NoBreak;=⁠
NonBreakingSpace;= 
Nopf;=ℕ
Not;=⫬
NotCongruent;=≢
NotCupCap;=≭
NotDoubleVerticalBar;=∦
NotElement;=∉
NotEqual;=≠
NotEqualTilde;=≂̸
NotExists;=∄
NotGreater;=≯
NotGreaterEqual;=≱
NotGreaterFullEqual;=≧̸
NotGreaterGreater;=≫̸
NotGreaterLess;=≹
NotGreaterSlantEqual;=⩾̸
NotGreaterTilde;=≵
NotHumpDownHump;=≎̸
NotHumpEqual;=≏̸
NotLeftTriangle;=⋪
NotLeftTriangleBar;=⧏̸
NotLeftTriangleEqual;=⋬
NotLess;=≮
NotLessEqual;=≰
NotLessGreater;=≸
NotLessLess;=≪̸
NotLessSlantEqual;=⩽̸
NotLessTilde;=≴
NotNestedGreaterGreater;=⪢̸
NotNestedLessLess;=⪡̸
NotPrecedes;=⊀
NotPrecedesEqual;=⪯̸
NotPrecedesSlantEqual;=⋠
NotReverseElement;=∌
NotRightTriangle;=⋫
NotRightTriangleBar;=⧐̸
NotRightTriangleEqual;=⋭
NotSquareSubset;=⊏̸
NotSquareSubsetEqual;=⋢
NotSquareSuperset;=⊐̸
NotSquareSupersetEqual;=⋣
NotSubset;=⊂⃒
NotSubsetEqual;=⊈
NotSucceeds;=⊁
NotSucceedsEqual;=⪰̸
NotSucceedsSlantEqual;=⋡
NotSucceedsTilde;=≿̸
NotSuperset;=⊃⃒
NotSupersetEqual;=⊉
NotTilde;=≁
NotTildeEqual;=≄
NotTildeFullEqual;=≇
NotTildeTilde;=≉
NotVerticalBar;=∤
Nscr;=ᵊ9
Ntilde=Ñ
Ntilde;=Ñ
Nu;=Ν
OElig;=Œ
Oacute=Ó
Oacute;=Ó
Ocirc=Ô
Ocirc;=Ô
Ocy;=О
Odblac;=Ő
Ofr;=ᵑ2
Ograve=Ò
Ograve;=Ò
Omacr;=Ō
Omega;=Ω
Omicron;=Ο
Oopf;=ᵔ6
OpenCurlyDoubleQuote;=“
OpenCurlyQuote;=‘
Or;=⩔
Oscr;=ᵊa
Oslash=Ø
Oslash;=Ø
Otilde=Õ
Otilde;=Õ
Otimes;=⨷
Ouml=Ö
Ouml;=Ö
OverBar;=‾
OverBrace;=⏞
OverBracket;=⎴
OverParenthesis;=⏜
PartialD;=∂
Pcy;=П
Pfr;=ᵑ3
Phi;=Φ
Pi;=Π
PlusMinus;=±
Poincareplane;=ℌ
Popf;=ℙ
Pr;=⪻
Precedes;=≺
PrecedesEqual;=⪯
PrecedesSlantEqual;=≼
PrecedesTilde;=≾
Prime;=″
Product;=∏
Proportion;=∷
Proportional;=∝
Pscr;=ᵊb
Psi;=Ψ
QUOT="
QUOT;="
Qfr;=ᵑ4
Qopf;=ℚ
Qscr;=ᵊc
RBarr;=⤐
REG=®
REG;=®
Racute;=Ŕ
Rang;=⟫
Rarr;=↠
Rarrtl;=⤖
Rcaron;=Ř
Rcedil;=Ŗ
Rcy;=Р
Re;=ℜ
ReverseElement;=∋
ReverseEquilibrium;=⇋
ReverseUpEquilibrium;=⥯
Rfr;=ℜ
Rho;=Ρ
RightAngleBracket;=⟩
RightArrow;=→
RightArrowBar;=⇥
RightArrowLeftArrow;=⇄
RightCeiling;=⌉
RightDoubleBracket;=⟧
RightDownTeeVector;=⥝
RightDownVector;=⇂
RightDownVectorBar;=⥕
RightFloor;=⌋
RightTee;=⊢
RightTeeArrow;=↦
RightTeeVector;=⥛
RightTriangle;=⊳
RightTriangleBar;=⧐
RightTriangleEqual;=⊵
RightUpDownVector;=⥏
RightUpTeeVector;=⥜
RightUpVector;=↾
RightUpVectorBar;=⥔
RightVector;=⇀
RightVectorBar;=⥓
Rightarrow;=⇒
Ropf;=ℝ
RoundImplies;=⥰
Rrightarrow;=⇛
Rscr;=ℛ
Rsh;=↱
RuleDelayed;=⧴
SHCHcy;=Щ
SHcy;=Ш
SOFTcy;=Ь
Sacute;=Ś
Sc;=⪼
Scaron;=Š
Scedil;=Ş
Scirc;=Ŝ
Scy;=С
Sfr;=ᵑ6
ShortDownArrow;=↓
ShortLeftArrow;=←
ShortRightArrow;=→
ShortUpArrow;=↑
Sigma;=Σ
SmallCircle;=∘
Sopf;=ᵔa
Sqrt;=√
Square;=□
SquareIntersection;=⊓
SquareSubset;=⊏
SquareSubsetEqual;=⊑
SquareSuperset;=⊐
SquareSupersetEqual;=⊒
SquareUnion;=⊔
Sscr;=ᵊe
Star;=⋆
Sub;=⋐
Subset;=⋐
SubsetEqual;=⊆
Succeeds;=≻
SucceedsEqual;=⪰
SucceedsSlantEqual;=≽
SucceedsTilde;=≿
SuchThat;=∋
Sum;=∑
Sup;=⋑
Superset;=⊃
SupersetEqual;=⊇
Supset;=⋑
THORN=Þ
THORN;=Þ
TRADE;=™
TSHcy;=Ћ
TScy;=Ц
Tab;=	
Tau;=Τ
Tcaron;=Ť
Tcedil;=Ţ
Tcy;=Т
Tfr;=ᵑ7
Therefore;=∴
Theta;=Θ
ThickSpace;=  
ThinSpace;= 
Tilde;=∼
TildeEqual;=≃
TildeFullEqual;=≅
TildeTilde;=≈
Topf;=ᵔb
TripleDot;=⃛
Tscr;=ᵊf
Tstrok;=Ŧ
Uacute=Ú
Uacute;=Ú
Uarr;=↟
Uarrocir;=⥉
Ubrcy;=Ў
Ubreve;=Ŭ
Ucirc=Û
Ucirc;=Û
Ucy;=У
Udblac;=Ű
Ufr;=ᵑ8
Ugrave=Ù
Ugrave;=Ù
Umacr;=Ū
UnderBar;=_
UnderBrace;=⏟
UnderBracket;=⎵
UnderParenthesis;=⏝
Union;=⋃
UnionPlus;=⊎
Uogon;=Ų
Uopf;=ᵔc
UpArrow;=↑
UpArrowBar;=⤒
UpArrowDownArrow;=⇅
UpDownArrow;=↕
UpEquilibrium;=⥮
UpTee;=⊥
UpTeeArrow;=↥
Uparrow;=⇑
Updownarrow;=⇕
UpperLeftArrow;=↖
UpperRightArrow;=↗
Upsi;=ϒ
Upsilon;=Υ
Uring;=Ů
Uscr;=ᵋ0
Utilde;=Ũ
Uuml=Ü
Uuml;=Ü
VDash;=⊫
Vbar;=⫫
Vcy;=В
Vdash;=⊩
Vdashl;=⫦
Vee;=⋁
Verbar;=‖
Vert;=‖
VerticalBar;=∣
VerticalLine;=|
VerticalSeparator;=❘
VerticalTilde;=≀
VeryThinSpace;= 
Vfr;=ᵑ9
Vopf;=ᵔd
Vscr;=ᵋ1
Vvdash;=⊪
Wcirc;=Ŵ
Wedge;=⋀
Wfr;=ᵑa
Wopf;=ᵔe
Wscr;=ᵋ2
Xfr;=ᵑb
Xi;=Ξ
Xopf;=ᵔf
Xscr;=ᵋ3
YAcy;=Я
YIcy;=Ї
YUcy;=Ю
Yacute=Ý
Yacute;=Ý
Ycirc;=Ŷ
Ycy;=Ы
Yfr;=ᵑc
Yopf;=ᵕ0
Yscr;=ᵋ4
Yuml;=Ÿ
ZHcy;=Ж
Zacute;=Ź
Zcaron;=Ž
Zcy;=З
Zdot;=Ż
ZeroWidthSpace;=​
Zeta;=Ζ
Zfr;=ℨ
Zopf;=ℤ
Zscr;=ᵋ5
aacute=á
aacute;=á
abreve;=ă
ac;=∾
acE;=∾̳
acd;=∿
acirc=â
acirc;=â
acute=´
acute;=´
acy;=а
aelig=æ
aelig;=æ
af;=⁡
afr;=ᵑe
agrave=à
agrave;=à
alefsym;=ℵ
aleph;=ℵ
alpha;=α
amacr;=ā
amalg;=⨿
amp=&
amp;=&
and;=∧
andand;=⩕
andd;=⩜
andslope;=⩘
andv;=⩚
ang;=∠
ange;=⦤
angle;=∠
angmsd;=∡
angmsdaa;=⦨
angmsdab;=⦩
angmsdac;=⦪
angmsdad;=⦫
angmsdae;=⦬
angmsdaf;=⦭
angmsdag;=⦮
angmsdah;=⦯
angrt;=∟
angrtvb;=⊾
angrtvbd;=⦝
angsph;=∢
angst;=Å
angzarr;=⍼
aogon;=ą
aopf;=ᵕ2
ap;=≈
apE;=⩰
apacir;=⩯
ape;=≊
apid;=≋
apos;='
approx;=≈
approxeq;=≊
aring=å
aring;=å
ascr;=ᵋ6
ast;=*
asymp;=≈
asympeq;=≍
atilde=ã
atilde;=ã
auml=ä
auml;=ä
awconint;=∳
awint;=⨑
bNot;=⫭
backcong;=≌
backepsilon;=϶
backprime;=‵
backsim;=∽
backsimeq;=⋍
barvee;=⊽
barwed;=⌅
barwedge;=⌅
bbrk;=⎵
bbrktbrk;=⎶
bcong;=≌
bcy;=б
bdquo;=„
becaus;=∵
because;=∵
bemptyv;=⦰
bepsi;=϶
bernou;=ℬ
beta;=β
beth;=ℶ
between;=≬
bfr;=ᵑf
bigcap;=⋂
bigcirc;=◯
bigcup;=⋃
bigodot;=⨀
bigoplus;=⨁
bigotimes;=⨂
bigsqcup;=⨆
bigstar;=★
bigtriangledown;=▽
bigtriangleup;=△
biguplus;=⨄
bigvee;=⋁
bigwedge;=⋀
bkarow;=⤍
blacklozenge;=⧫
blacksquare;=▪
blacktriangle;=▴
blacktriangledown;=▾
blacktriangleleft;=◂
blacktriangleright;=▸
blank;=␣
blk12;=▒
blk14;=░
blk34;=▓
block;=█
bne;==⃥
bnequiv;=≡⃥
bnot;=⌐
bopf;=ᵕ3
bot;=⊥
bottom;=⊥
bowtie;=⋈
boxDL;=╗
boxDR;=╔
boxDl;=╖
boxDr;=╓
boxH;=═
boxHD;=╦
boxHU;=╩
boxHd;=╤
boxHu;=╧
boxUL;=╝
boxUR;=╚
boxUl;=╜
boxUr;=╙
boxV;=║
boxVH;=╬
boxVL;=╣
boxVR;=╠
boxVh;=╫
boxVl;=╢
boxVr;=╟
boxbox;=⧉
boxdL;=╕
boxdR;=╒
boxdl;=┐
boxdr;=┌
boxh;=─
boxhD;=╥
boxhU;=╨
boxhd;=┬
boxhu;=┴
boxminus;=⊟
boxplus;=⊞
boxtimes;=⊠
boxuL;=╛
boxuR;=╘
boxul;=┘
boxur;=└
boxv;=│
boxvH;=╪
boxvL;=╡
boxvR;=╞
boxvh;=┼
boxvl;=┤
boxvr;=├
bprime;=‵
breve;=˘
brvbar=¦
brvbar;=¦
bscr;=ᵋ7
bsemi;=⁏
bsim;=∽
bsime;=⋍
bsol;=\
bsolb;=⧅
bsolhsub;=⟈
bull;=•
bullet;=•
bump;=≎
bumpE;=⪮
bumpe;=≏
bumpeq;=≏
cacute;=ć
cap;=∩
capand;=⩄
capbrcup;=⩉
capcap;=⩋
capcup;=⩇
capdot;=⩀
caps;=∩︀
caret;=⁁
caron;=ˇ
ccaps;=⩍
ccaron;=č
ccedil=ç
ccedil;=ç
ccirc;=ĉ
ccups;=⩌
ccupssm;=⩐
cdot;=ċ
cedil=¸
cedil;=¸
cemptyv;=⦲
cent=¢
cent;=¢
centerdot;=·
cfr;=ᵒ0
chcy;=ч
check;=✓
checkmark;=✓
chi;=χ
cir;=○
cirE;=⧃
circ;=ˆ
circeq;=≗
circlearrowleft;=↺
circlearrowright;=↻
circledR;=®
circledS;=Ⓢ
circledast;=⊛
circledcirc;=⊚
circleddash;=⊝
cire;=≗
cirfnint;=⨐
cirmid;=⫯
cirscir;=⧂
clubs;=♣
clubsuit;=♣
colon;=:
colone;=≔
coloneq;=≔
comma;=,
commat;=@
comp;=∁
compfn;=∘
complement;=∁
complexes;=ℂ
cong;=≅
congdot;=⩭
conint;=∮
copf;=ᵕ4
coprod;=∐
copy=©
copy;=©
copysr;=℗
crarr;=↵
cross;=✗
cscr;=ᵋ8
csub;=⫏
csube;=⫑
csup;=⫐
csupe;=⫒
ctdot;=⋯
cudarrl;=⤸
cudarrr;=⤵
cuepr;=⋞
cuesc;=⋟
cularr;=↶
cularrp;=⤽
cup;=∪
cupbrcap;=⩈
cupcap;=⩆
cupcup;=⩊
cupdot;=⊍
cupor;=⩅
cups;=∪︀
curarr;=↷
curarrm;=⤼
curlyeqprec;=⋞
curlyeqsucc;=⋟
curlyvee;=⋎
curlywedge;=⋏
curren=¤
curren;=¤
curvearrowleft;=↶
curvearrowright;=↷
cuvee;=⋎
cuwed;=⋏
cwconint;=∲
cwint;=∱
cylcty;=⌭
dArr;=⇓
dHar;=⥥
dagger;=†
daleth;=ℸ
darr;=↓
dash;=‐
dashv;=⊣
dbkarow;=⤏
dblac;=˝
dcaron;=ď
dcy;=д
dd;=ⅆ
ddagger;=‡
ddarr;=⇊
ddotseq;=⩷
deg=°
deg;=°
delta;=δ
demptyv;=⦱
dfisht;=⥿
dfr;=ᵒ1
dharl;=⇃
dharr;=⇂
diam;=⋄
diamond;=⋄
diamondsuit;=♦
diams;=♦
die;=¨
digamma;=ϝ
disin;=⋲
div;=÷
divide=÷
divide;=÷
divideontimes;=⋇
divonx;=⋇
djcy;=ђ
dlcorn;=⌞
dlcrop;=⌍
dollar;=$
dopf;=ᵕ5
dot;=˙
doteq;=≐
doteqdot;=≑
dotminus;=∸
dotplus;=∔
dotsquare;=⊡
doublebarwedge;=⌆
downarrow;=↓
downdownarrows;=⇊
downharpoonleft;=⇃
downharpoonright;=⇂
drbkarow;=⤐
drcorn;=⌟
drcrop;=⌌
dscr;=ᵋ9
dscy;=ѕ
dsol;=⧶
dstrok;=đ
dtdot;=⋱
dtri;=▿
dtrif;=▾
duarr;=⇵
duhar;=⥯
dwangle;=⦦
dzcy;=џ
dzigrarr;=⟿
eDDot;=⩷
eDot;=≑
eacute=é
eacute;=é
easter;=⩮
ecaron;=ě
ecir;=≖
ecirc=ê
ecirc;=ê
ecolon;=≕
ecy;=э
edot;=ė
ee;=ⅇ
efDot;=≒
efr;=ᵒ2
eg;=⪚
egrave=è
egrave;=è
egs;=⪖
egsdot;=⪘
el;=⪙
elinters;=⏧
ell;=ℓ
els;=⪕
elsdot;=⪗
emacr;=ē
empty;=∅
emptyset;=∅
emptyv;=∅
emsp13;= 
emsp14;= 
emsp;= 
eng;=ŋ
ensp;= 
eogon;=ę
eopf;=ᵕ6
epar;=⋕
eparsl;=⧣
eplus;=⩱
epsi;=ε
epsilon;=ε
epsiv;=ϵ
eqcirc;=≖
eqcolon;=≕
eqsim;=≂
eqslantgtr;=⪖
eqslantless;=⪕
equals;==
equest;=≟
equiv;=≡
equivDD;=⩸
eqvparsl;=⧥
erDot;=≓
erarr;=⥱
escr;=ℯ
esdot;=≐
esim;=≂
eta;=η
eth=ð
eth;=ð
euml=ë
euml;=ë
euro;=€
excl;=!
exist;=∃
expectation;=ℰ
exponentiale;=ⅇ
fallingdotseq;=≒
fcy;=ф
female;=♀
ffilig;=ﬃ
fflig;=ﬀ
ffllig;=ﬄ
ffr;=ᵒ3
filig;=ﬁ
fjlig;=fj
flat;=♭
fllig;=ﬂ
fltns;=▱
fnof;=ƒ
fopf;=ᵕ7
forall;=∀
fork;=⋔
forkv;=⫙
fpartint;=⨍
frac12=½
frac12;=½
frac13;=⅓
frac14=¼
frac14;=¼
frac15;=⅕
frac16;=⅙
frac18;=⅛
frac23;=⅔
frac25;=⅖
frac34=¾
frac34;=¾
frac35;=⅗
frac38;=⅜
frac45;=⅘
frac56;=⅚
frac58;=⅝
frac78;=⅞
frasl;=⁄
frown;=⌢
fscr;=ᵋb
gE;=≧
gEl;=⪌
gacute;=ǵ
gamma;=γ
gammad;=ϝ
gap;=⪆
gbreve;=ğ
gcirc;=ĝ
gcy;=г
gdot;=ġ
ge;=≥
gel;=⋛
geq;=≥
geqq;=≧
geqslant;=⩾
ges;=⩾
gescc;=⪩
gesdot;=⪀
gesdoto;=⪂
gesdotol;=⪄
gesl;=⋛︀
gesles;=⪔
gfr;=ᵒ4
gg;=≫
ggg;=⋙
gimel;=ℷ
gjcy;=ѓ
gl;=≷
glE;=⪒
gla;=⪥
glj;=⪤
gnE;=≩
gnap;=⪊
gnapprox;=⪊
gne;=⪈
gneq;=⪈
gneqq;=≩
gnsim;=⋧
gopf;=ᵕ8
grave;=`
gscr;=ℊ
gsim;=≳
gsime;=⪎
gsiml;=⪐
gt=>
gt;=>
gtcc;=⪧
gtcir;=⩺
gtdot;=⋗
gtlPar;=⦕
gtquest;=⩼
gtrapprox;=⪆
gtrarr;=⥸
gtrdot;=⋗
gtreqless;=⋛
gtreqqless;=⪌
gtrless;=≷
gtrsim;=≳
gvertneqq;=≩︀
gvnE;=≩︀
hArr;=⇔
hairsp;= 
half;=½
hamilt;=ℋ
hardcy;=ъ
harr;=↔
harrcir;=⥈
harrw;=↭
hbar;=ℏ
hcirc;=ĥ
hearts;=♥
heartsuit;=♥
hellip;=…
hercon;=⊹
hfr;=ᵒ5
hksearow;=⤥
hkswarow;=⤦
hoarr;=⇿
homtht;=∻
hookleftarrow;=↩
hookrightarrow;=↪
hopf;=ᵕ9
horbar;=―
hscr;=ᵋd
hslash;=ℏ
hstrok;=ħ
hybull;=⁃
hyphen;=‐
iacute=í
iacute;=í
ic;=⁣
icirc=î
icirc;=î
icy;=и
iecy;=е
iexcl=¡
iexcl;=¡
iff;=⇔
ifr;=ᵒ6
igrave=ì
igrave;=ì
ii;=ⅈ
iiiint;=⨌
iiint;=∭
iinfin;=⧜
iiota;=℩
ijlig;=ĳ
imacr;=ī
image;=ℑ
imagline;=ℐ
imagpart;=ℑ
imath;=ı
imof;=⊷
imped;=Ƶ
in;=∈
incare;=℅
infin;=∞
infintie;=⧝
inodot;=ı
int;=∫
intcal;=⊺
integers;=ℤ
intercal;=⊺
intlarhk;=⨗
intprod;=⨼
iocy;=ё
iogon;=į
iopf;=ᵕa
iota;=ι
iprod;=⨼
iquest=¿
iquest;=¿
iscr;=ᵋe
isin;=∈
isinE;=⋹
isindot;=⋵
isins;=⋴
isinsv;=⋳
isinv;=∈
it;=⁢
itilde;=ĩ
iukcy;=і
iuml=ï
iuml;=ï
jcirc;=ĵ
jcy;=й
jfr;=ᵒ7
jmath;=ȷ
jopf;=ᵕb
jscr;=ᵋf
jsercy;=ј
jukcy;=є
kappa;=κ
kappav;=ϰ
kcedil;=ķ
kcy;=к
kfr;=ᵒ8
kgreen;=ĸ
khcy;=х
kjcy;=ќ
kopf;=ᵕc
kscr;=ᵌ0
lAarr;=⇚
lArr;=⇐
lAtail;=⤛
lBarr;=⤎
lE;=≦
lEg;=⪋
lHar;=⥢
lacute;=ĺ
laemptyv;=⦴
lagran;=ℒ
lambda;=λ
lang;=⟨
langd;=⦑
langle;=⟨
lap;=⪅
laquo=«
laquo;=«
larr;=←
larrb;=⇤
larrbfs;=⤟
larrfs;=⤝
larrhk;=↩
larrlp;=↫
larrpl;=⤹
larrsim;=⥳
larrtl;=↢
lat;=⪫
latail;=⤙
late;=⪭
lates;=⪭︀
lbarr;=⤌
lbbrk;=❲
lbrace;={
lbrack;=[
lbrke;=⦋
lbrksld;=⦏
lbrkslu;=⦍
lcaron;=ľ
lcedil;=ļ
lceil;=⌈
lcub;={
lcy;=л
ldca;=⤶
ldquo;=“
ldquor;=„
ldrdhar;=⥧
ldrushar;=⥋
ldsh;=↲
le;=≤
leftarrow;=←
leftarrowtail;=↢
leftharpoondown;=↽
leftharpoonup;=↼
leftleftarrows;=⇇
leftrightarrow;=↔
leftrightarrows;=⇆
leftrightharpoons;=⇋
leftrightsquigarrow;=↭
leftthreetimes;=⋋
leg;=⋚
leq;=≤
leqq;=≦
leqslant;=⩽
les;=⩽
lescc;=⪨
lesdot;=⩿
lesdoto;=⪁
lesdotor;=⪃
lesg;=⋚︀
lesges;=⪓
lessapprox;=⪅
lessdot;=⋖
lesseqgtr;=⋚
lesseqqgtr;=⪋
lessgtr;=≶
lesssim;=≲
lfisht;=⥼
lfloor;=⌊
lfr;=ᵒ9
lg;=≶
lgE;=⪑
lhard;=↽
lharu;=↼
lharul;=⥪
lhblk;=▄
ljcy;=љ
ll;=≪
llarr;=⇇
llcorner;=⌞
llhard;=⥫
lltri;=◺
lmidot;=ŀ
lmoust;=⎰
lmoustache;=⎰
lnE;=≨
lnap;=⪉
lnapprox;=⪉
lne;=⪇
lneq;=⪇
lneqq;=≨
lnsim;=⋦
loang;=⟬
loarr;=⇽
lobrk;=⟦
longleftarrow;=⟵
longleftrightarrow;=⟷
longmapsto;=⟼
longrightarrow;=⟶
looparrowleft;=↫
looparrowright;=↬
lopar;=⦅
lopf;=ᵕd
loplus;=⨭
lotimes;=⨴
lowast;=∗
lowbar;=_
loz;=◊
lozenge;=◊
lozf;=⧫
lpar;=(
lparlt;=⦓
lrarr;=⇆
lrcorner;=⌟
lrhar;=⇋
lrhard;=⥭
lrm;=‎
lrtri;=⊿
lsaquo;=‹
lscr;=ᵌ1
lsh;=↰
lsim;=≲
lsime;=⪍
lsimg;=⪏
lsqb;=[
lsquo;=‘
lsquor;=‚
lstrok;=ł
lt=<
lt;=<
ltcc;=⪦
ltcir;=⩹
ltdot;=⋖
lthree;=⋋
ltimes;=⋉
ltlarr;=⥶
ltquest;=⩻
ltrPar;=⦖
ltri;=◃
ltrie;=⊴
ltrif;=◂
lurdshar;=⥊
luruhar;=⥦
lvertneqq;=≨︀
lvnE;=≨︀
mDDot;=∺
macr=¯
macr;=¯
male;=♂
malt;=✠
maltese;=✠
map;=↦
mapsto;=↦
mapstodown;=↧
mapstoleft;=↤
mapstoup;=↥
marker;=▮
mcomma;=⨩
mcy;=м
mdash;=—
measuredangle;=∡
mfr;=ᵒa
mho;=℧
micro=µ
micro;=µ
mid;=∣
midast;=*
midcir;=⫰
middot=·
middot;=·
minus;=−
minusb;=⊟
minusd;=∸
minusdu;=⨪
mlcp;=⫛
mldr;=…
mnplus;=∓
models;=⊧
mopf;=ᵕe
mp;=∓
mscr;=ᵌ2
mstpos;=∾
mu;=μ
multimap;=⊸
mumap;=⊸
nGg;=⋙̸
nGt;=≫⃒
nGtv;=≫̸
nLeftarrow;=⇍
nLeftrightarrow;=⇎
nLl;=⋘̸
nLt;=≪⃒
nLtv;=≪̸
nRightarrow;=⇏
nVDash;=⊯
nVdash;=⊮
nabla;=∇
nacute;=ń
nang;=∠⃒
nap;=≉
napE;=⩰̸
napid;=≋̸
napos;=ŉ
napprox;=≉
natur;=♮
natural;=♮
naturals;=ℕ
nbsp= 
nbsp;= 
nbump;=≎̸
nbumpe;=≏̸
ncap;=⩃
ncaron;=ň
ncedil;=ņ
ncong;=≇
ncongdot;=⩭̸
ncup;=⩂
ncy;=н
ndash;=–
ne;=≠
neArr;=⇗
nearhk;=⤤
nearr;=↗
nearrow;=↗
nedot;=≐̸
nequiv;=≢
nesear;=⤨
nesim;=≂̸
nexist;=∄
nexists;=∄
nfr;=ᵒb
ngE;=≧̸
nge;=≱
ngeq;=≱
ngeqq;=≧̸
ngeqslant;=⩾̸
nges;=⩾̸
ngsim;=≵
ngt;=≯
ngtr;=≯
nhArr;=⇎
nharr;=↮
nhpar;=⫲
ni;=∋
nis;=⋼
nisd;=⋺
niv;=∋
njcy;=њ
nlArr;=⇍
nlE;=≦̸
nlarr;=↚
nldr;=‥
nle;=≰
nleftarrow;=↚
nleftrightarrow;=↮
nleq;=≰
nleqq;=≦̸
nleqslant;=⩽̸
nles;=⩽̸
nless;=≮
nlsim;=≴
nlt;=≮
nltri;=⋪
nltrie;=⋬
nmid;=∤
nopf;=ᵕf
not=¬
not;=¬
notin;=∉
notinE;=⋹̸
notindot;=⋵̸
notinva;=∉
notinvb;=⋷
notinvc;=⋶
notni;=∌
notniva;=∌
notnivb;=⋾
notnivc;=⋽
npar;=∦
nparallel;=∦
nparsl;=⫽⃥
npart;=∂̸
npolint;=⨔
npr;=⊀
nprcue;=⋠
npre;=⪯̸
nprec;=⊀
npreceq;=⪯̸
nrArr;=⇏
nrarr;=↛
nrarrc;=⤳̸
nrarrw;=↝̸
nrightarrow;=↛
nrtri;=⋫
nrtrie;=⋭
nsc;=⊁
nsccue;=⋡
nsce;=⪰̸
nscr;=ᵌ3
nshortmid;=∤
nshortparallel;=∦
nsim;=≁
nsime;=≄
nsimeq;=≄
nsmid;=∤
nspar;=∦
nsqsube;=⋢
nsqsupe;=⋣
nsub;=⊄
nsubE;=⫅̸
nsube;=⊈
nsubset;=⊂⃒
nsubseteq;=⊈
nsubseteqq;=⫅̸
nsucc;=⊁
nsucceq;=⪰̸
nsup;=⊅
nsupE;=⫆̸
nsupe;=⊉
nsupset;=⊃⃒
nsupseteq;=⊉
nsupseteqq;=⫆̸
ntgl;=≹
ntilde=ñ
ntilde;=ñ
ntlg;=≸
ntriangleleft;=⋪
ntrianglelefteq;=⋬
ntriangleright;=⋫
ntrianglerighteq;=⋭
nu;=ν
num;=#
numero;=№
numsp;= 
nvDash;=⊭
nvHarr;=⤄
nvap;=≍⃒
nvdash;=⊬
nvge;=≥⃒
nvgt;=>⃒
nvinfin;=⧞
nvlArr;=⤂
nvle;=≤⃒
nvlt;=<⃒
nvltrie;=⊴⃒
nvrArr;=⤃
nvrtrie;=⊵⃒
nvsim;=∼⃒
nwArr;=⇖
nwarhk;=⤣
nwarr;=↖
nwarrow;=↖
nwnear;=⤧
oS;=Ⓢ
oacute=ó
oacute;=ó
oast;=⊛
ocir;=⊚
ocirc=ô
ocirc;=ô
ocy;=о
odash;=⊝
odblac;=ő
odiv;=⨸
odot;=⊙
odsold;=⦼
oelig;=œ
ofcir;=⦿
ofr;=ᵒc
ogon;=˛
ograve=ò
ograve;=ò
ogt;=⧁
ohbar;=⦵
ohm;=Ω
oint;=∮
olarr;=↺
olcir;=⦾
olcross;=⦻
oline;=‾
olt;=⧀
omacr;=ō
omega;=ω
omicron;=ο
omid;=⦶
ominus;=⊖
oopf;=ᵖ0
opar;=⦷
operp;=⦹
oplus;=⊕
or;=∨
orarr;=↻
ord;=⩝
order;=ℴ
orderof;=ℴ
ordf=ª
ordf;=ª
ordm=º
ordm;=º
origof;=⊶
oror;=⩖
orslope;=⩗
orv;=⩛
oscr;=ℴ
oslash=ø
oslash;=ø
osol;=⊘
otilde=õ
otilde;=õ
otimes;=⊗
otimesas;=⨶
ouml=ö
ouml;=ö
ovbar;=⌽
par;=∥
para=¶
para;=¶
parallel;=∥
parsim;=⫳
parsl;=⫽
part;=∂
pcy;=п
percnt;=%
period;=.
permil;=‰
perp;=⊥
pertenk;=‱
pfr;=ᵒd
phi;=φ
phiv;=ϕ
phmmat;=ℳ
phone;=☎
pi;=π
pitchfork;=⋔
piv;=ϖ
planck;=ℏ
planckh;=ℎ
plankv;=ℏ
plus;=+
plusacir;=⨣
plusb;=⊞
pluscir;=⨢
plusdo;=∔
plusdu;=⨥
pluse;=⩲
plusmn=±
plusmn;=±
plussim;=⨦
plustwo;=⨧
pm;=±
pointint;=⨕
popf;=ᵖ1
pound=£
pound;=£
pr;=≺
prE;=⪳
prap;=⪷
prcue;=≼
pre;=⪯
prec;=≺
precapprox;=⪷
preccurlyeq;=≼
preceq;=⪯
precnapprox;=⪹
precneqq;=⪵
precnsim;=⋨
precsim;=≾
prime;=′
primes;=ℙ
prnE;=⪵
prnap;=⪹
prnsim;=⋨
prod;=∏
profalar;=⌮
profline;=⌒
profsurf;=⌓
prop;=∝
propto;=∝
prsim;=≾
prurel;=⊰
pscr;=ᵌ5
psi;=ψ
puncsp;= 
qfr;=ᵒe
qint;=⨌
qopf;=ᵖ2
qprime;=⁗
qscr;=ᵌ6
quaternions;=ℍ
quatint;=⨖
quest;=?
questeq;=≟
quot="
quot;="
rAarr;=⇛
rArr;=⇒
rAtail;=⤜
rBarr;=⤏
rHar;=⥤
race;=∽̱
racute;=ŕ
radic;=√
raemptyv;=⦳
rang;=⟩
rangd;=⦒
range;=⦥
rangle;=⟩
raquo=»
raquo;=»
rarr;=→
rarrap;=⥵
rarrb;=⇥
rarrbfs;=⤠
rarrc;=⤳
rarrfs;=⤞
rarrhk;=↪
rarrlp;=↬
rarrpl;=⥅
rarrsim;=⥴
rarrtl;=↣
rarrw;=↝
ratail;=⤚
ratio;=∶
rationals;=ℚ
rbarr;=⤍
rbbrk;=❳
rbrace;=}
rbrack;=]
rbrke;=⦌
rbrksld;=⦎
rbrkslu;=⦐
rcaron;=ř
rcedil;=ŗ
rceil;=⌉
rcub;=}
rcy;=р
rdca;=⤷
rdldhar;=⥩
rdquo;=”
rdquor;=”
rdsh;=↳
real;=ℜ
realine;=ℛ
realpart;=ℜ
reals;=ℝ
rect;=▭
reg=®
reg;=®
rfisht;=⥽
rfloor;=⌋
rfr;=ᵒf
rhard;=⇁
rharu;=⇀
rharul;=⥬
rho;=ρ
rhov;=ϱ
rightarrow;=→
rightarrowtail;=↣
rightharpoondown;=⇁
rightharpoonup;=⇀
rightleftarrows;=⇄
rightleftharpoons;=⇌
rightrightarrows;=⇉
rightsquigarrow;=↝
rightthreetimes;=⋌
ring;=˚
risingdotseq;=≓
rlarr;=⇄
rlhar;=⇌
rlm;=‏
rmoust;=⎱
rmoustache;=⎱
rnmid;=⫮
roang;=⟭
roarr;=⇾
robrk;=⟧
ropar;=⦆
ropf;=ᵖ3
roplus;=⨮
rotimes;=⨵
rpar;=)
rpargt;=⦔
rppolint;=⨒
rrarr;=⇉
rsaquo;=›
rscr;=ᵌ7
rsh;=↱
rsqb;=]
rsquo;=’
rsquor;=’
rthree;=⋌
rtimes;=⋊
rtri;=▹
rtrie;=⊵
rtrif;=▸
rtriltri;=⧎
ruluhar;=⥨
rx;=℞
sacute;=ś
sbquo;=‚
sc;=≻
scE;=⪴
scap;=⪸
scaron;=š
sccue;=≽
sce;=⪰
scedil;=ş
scirc;=ŝ
scnE;=⪶
scnap;=⪺
scnsim;=⋩
scpolint;=⨓
scsim;=≿
scy;=с
sdot;=⋅
sdotb;=⊡
sdote;=⩦
seArr;=⇘
searhk;=⤥
searr;=↘
searrow;=↘
sect=§
sect;=§
semi;=;
seswar;=⤩
setminus;=∖
setmn;=∖
sext;=✶
sfr;=ᵓ0
sfrown;=⌢
sharp;=♯
shchcy;=щ
shcy;=ш
shortmid;=∣
shortparallel;=∥
shy=­
shy;=­
sigma;=σ
sigmaf;=ς
sigmav;=ς
sim;=∼
simdot;=⩪
sime;=≃
simeq;=≃
simg;=⪞
simgE;=⪠
siml;=⪝
simlE;=⪟
simne;=≆
simplus;=⨤
simrarr;=⥲
slarr;=←
smallsetminus;=∖
smashp;=⨳
smeparsl;=⧤
smid;=∣
smile;=⌣
smt;=⪪
smte;=⪬
smtes;=⪬︀
softcy;=ь
sol;=/
solb;=⧄
solbar;=⌿
sopf;=ᵖ4
spades;=♠
spadesuit;=♠
spar;=∥
sqcap;=⊓
sqcaps;=⊓︀
sqcup;=⊔
sqcups;=⊔︀
sqsub;=⊏
sqsube;=⊑
sqsubset;=⊏
sqsubseteq;=⊑
sqsup;=⊐
sqsupe;=⊒
sqsupset;=⊐
sqsupseteq;=⊒
squ;=□
square;=□
squarf;=▪
squf;=▪
srarr;=→
sscr;=ᵌ8
ssetmn;=∖
ssmile;=⌣
sstarf;=⋆
star;=☆
starf;=★
straightepsilon;=ϵ
straightphi;=ϕ
strns;=¯
sub;=⊂
subE;=⫅
subdot;=⪽
sube;=⊆
subedot;=⫃
submult;=⫁
subnE;=⫋
subne;=⊊
subplus;=⪿
subrarr;=⥹
subset;=⊂
subseteq;=⊆
subseteqq;=⫅
subsetneq;=⊊
subsetneqq;=⫋
subsim;=⫇
subsub;=⫕
subsup;=⫓
succ;=≻
succapprox;=⪸
succcurlyeq;=≽
succeq;=⪰
succnapprox;=⪺
succneqq;=⪶
succnsim;=⋩
succsim;=≿
sum;=∑
sung;=♪
sup1=¹
sup1;=¹
sup2=²
sup2;=²
sup3=³
sup3;=³
sup;=⊃
supE;=⫆
supdot;=⪾
supdsub;=⫘
supe;=⊇
supedot;=⫄
suphsol;=⟉
suphsub;=⫗
suplarr;=⥻
supmult;=⫂
supnE;=⫌
supne;=⊋
supplus;=⫀
supset;=⊃
supseteq;=⊇
supseteqq;=⫆
supsetneq;=⊋
supsetneqq;=⫌
supsim;=⫈
supsub;=⫔
supsup;=⫖
swArr;=⇙
swarhk;=⤦
swarr;=↙
swarrow;=↙
swnwar;=⤪
szlig=ß
szlig;=ß
target;=⌖
tau;=τ
tbrk;=⎴
tcaron;=ť
tcedil;=ţ
tcy;=т
tdot;=⃛
telrec;=⌕
tfr;=ᵓ1
there4;=∴
therefore;=∴
theta;=θ
thetasym;=ϑ
thetav;=ϑ
thickapprox;=≈
thicksim;=∼
thinsp;= 
thkap;=≈
thksim;=∼
thorn=þ
thorn;=þ
tilde;=˜
times=×
times;=×
timesb;=⊠
timesbar;=⨱
timesd;=⨰
tint;=∭
toea;=⤨
top;=⊤
topbot;=⌶
topcir;=⫱
topf;=ᵖ5
topfork;=⫚
tosa;=⤩
tprime;=‴
trade;=™
triangle;=▵
triangledown;=▿
triangleleft;=◃
trianglelefteq;=⊴
triangleq;=≜
triangleright;=▹
trianglerighteq;=⊵
tridot;=◬
trie;=≜
triminus;=⨺
triplus;=⨹
trisb;=⧍
tritime;=⨻
trpezium;=⏢
tscr;=ᵌ9
tscy;=ц
tshcy;=ћ
tstrok;=ŧ
twixt;=≬
twoheadleftarrow;=↞
twoheadrightarrow;=↠
uArr;=⇑
uHar;=⥣
uacute=ú
uacute;=ú
uarr;=↑
ubrcy;=ў
ubreve;=ŭ
ucirc=û
ucirc;=û
ucy;=у
udarr;=⇅
udblac;=ű
udhar;=⥮
ufisht;=⥾
ufr;=ᵓ2
ugrave=ù
ugrave;=ù
uharl;=↿
uharr;=↾
uhblk;=▀
ulcorn;=⌜
ulcorner;=⌜
ulcrop;=⌏
ultri;=◸
umacr;=ū
uml=¨
uml;=¨
uogon;=ų
uopf;=ᵖ6
uparrow;=↑
updownarrow;=↕
upharpoonleft;=↿
upharpoonright;=↾
uplus;=⊎
upsi;=υ
upsih;=ϒ
upsilon;=υ
upuparrows;=⇈
urcorn;=⌝
urcorner;=⌝
urcrop;=⌎
uring;=ů
urtri;=◹
uscr;=ᵌa
utdot;=⋰
utilde;=ũ
utri;=▵
utrif;=▴
uuarr;=⇈
uuml=ü
uuml;=ü
uwangle;=⦧
vArr;=⇕
vBar;=⫨
vBarv;=⫩
vDash;=⊨
vangrt;=⦜
varepsilon;=ϵ
varkappa;=ϰ
varnothing;=∅
varphi;=ϕ
varpi;=ϖ
varpropto;=∝
varr;=↕
varrho;=ϱ
varsigma;=ς
varsubsetneq;=⊊︀
varsubsetneqq;=⫋︀
varsupsetneq;=⊋︀
varsupsetneqq;=⫌︀
vartheta;=ϑ
vartriangleleft;=⊲
vartriangleright;=⊳
vcy;=в
vdash;=⊢
vee;=∨
veebar;=⊻
veeeq;=≚
vellip;=⋮
verbar;=|
vert;=|
vfr;=ᵓ3
vltri;=⊲
vnsub;=⊂⃒
vnsup;=⊃⃒
vopf;=ᵖ7
vprop;=∝
vrtri;=⊳
vscr;=ᵌb
vsubnE;=⫋︀
vsubne;=⊊︀
vsupnE;=⫌︀
vsupne;=⊋︀
vzigzag;=⦚
wcirc;=ŵ
wedbar;=⩟
wedge;=∧
wedgeq;=≙
weierp;=℘
wfr;=ᵓ4
wopf;=ᵖ8
wp;=℘
wr;=≀
wreath;=≀
wscr;=ᵌc
xcap;=⋂
xcirc;=◯
xcup;=⋃
xdtri;=▽
xfr;=ᵓ5
xhArr;=⟺
xharr;=⟷
xi;=ξ
xlArr;=⟸
xlarr;=⟵
xmap;=⟼
xnis;=⋻
xodot;=⨀
xopf;=ᵖ9
xoplus;=⨁
xotime;=⨂
xrArr;=⟹
xrarr;=⟶
xscr;=ᵌd
xsqcup;=⨆
xuplus;=⨄
xutri;=△
xvee;=⋁
xwedge;=⋀
yacute=ý
yacute;=ý
yacy;=я
ycirc;=ŷ
ycy;=ы
yen=¥
yen;=¥
yfr;=ᵓ6
yicy;=ї
yopf;=ᵖa
yscr;=ᵌe
yucy;=ю
yuml=ÿ
yuml;=ÿ
zacute;=ź
zcaron;=ž
zcy;=з
zdot;=ż
zeetrf;=ℨ
zeta;=ζ
zfr;=ᵓ7
zhcy;=ж
zigrarr;=⇝
zopf;=ᵖb
zscr;=ᵌf
zwj;=‍
zwnj;=‌
XSD_EOF_ENTITIES.TXT
cat > "$TMP/lib.awk" <<'XSD_EOF_LIB.AWK'
# ---- common library: Python clean()/html.escape()/html.unescape() semantics, byte-oriented (LC_ALL=C) ----
function init_lib() {
    if (LIB_INIT) return; LIB_INIT = 1
    CONT = ""; for (i = 128; i <= 191; i++) CONT = CONT sprintf("%c", i)
    UNISP = sprintf("%c%c|%c%c|%c%c%c|%c%c%c-%c%c%c|%c%c%c|%c%c%c|%c%c%c|%c%c%c|%c%c%c", 194,133, 194,160, 225,154,128, 226,128,128, 226,128,138, 226,128,168, 226,128,169, 226,128,175, 226,129,159, 227,128,128) "|[\034-\037]"
    INVALID[0] = sprintf("%c%c%c", 239,191,189); INVALID[13] = "\r"
    INVALID[128] = "\342\202\254"; INVALID[129] = sprintf("%c", 129); INVALID[130] = "\342\200\232"; INVALID[131] = "\306\222"; INVALID[132] = "\342\200\236"
    INVALID[133] = "\342\200\246"; INVALID[134] = "\342\200\240"; INVALID[135] = "\342\200\241"; INVALID[136] = "\302\206"; INVALID[137] = "\342\200\260"
    INVALID[138] = "\305\240"; INVALID[139] = "\342\200\271"; INVALID[140] = "\305\222"; INVALID[141] = sprintf("%c", 141); INVALID[142] = "\305\275"
    INVALID[143] = sprintf("%c", 143); INVALID[144] = sprintf("%c", 144); INVALID[145] = "\342\200\230"; INVALID[146] = "\342\200\231"; INVALID[147] = "\342\200\234"
    INVALID[148] = "\342\200\235"; INVALID[149] = "\342\200\242"; INVALID[150] = "\342\200\223"; INVALID[151] = "\342\200\224"; INVALID[152] = "\302\234"
    INVALID[153] = "\342\204\242"; INVALID[154] = "\305\241"; INVALID[155] = "\342\200\272"; INVALID[156] = "\305\223"; INVALID[157] = sprintf("%c", 157)
    INVALID[158] = "\305\276"; INVALID[159] = "\305\270"
    ELL = "\342\200\246"
}
function utf8(n) {
    if (n < 128) return sprintf("%c", n)
    if (n < 2048) return sprintf("%c%c", 192 + int(n / 64), 128 + n % 64)
    if (n < 65536) return sprintf("%c%c%c", 224 + int(n / 4096), 128 + int(n / 64) % 64, 128 + n % 64)
    return sprintf("%c%c%c%c", 240 + int(n / 262144), 128 + int(n / 4096) % 64, 128 + int(n / 64) % 64, 128 + n % 64)
}
function hexval(s,   i, c, v) { v = 0; for (i = 1; i <= length(s); i++) { c = substr(s, i, 1); v = v * 16 + index("0123456789abcdef", tolower(c)) - 1 } return v }
function load_entities(file,   line, i) { while ((getline line < file) > 0) { i = index(line, "="); if (i > 1) ENT[substr(line, 1, i - 1)] = substr(line, i + 1) } close(file) }
function replace_charref(s,   x, body, num) {
    if (substr(s, 1, 1) == "#") {
        body = s; sub(/;+$/, "", body)
        if (substr(body, 2, 1) == "x" || substr(body, 2, 1) == "X") num = hexval(substr(body, 3)); else num = substr(body, 2) + 0
        if (num in INVALID) return INVALID[num]
        if ((num >= 55296 && num <= 57343) || num > 1114111) return INVALID[0]
        return utf8(num)
    }
    if (s in ENT) return ENT[s]
    for (x = length(s) - 1; x > 1; x--) if (substr(s, 1, x) in ENT) return ENT[substr(s, 1, x)] substr(s, x + 1)
    return "&" s
}
function unescape(s,   out, rest, ref) {
    out = ""; rest = s
    while (match(rest, /&(#[0-9]+;?|#[xX][0-9a-fA-F]+;?|[^ \t\n\f<&#;][^ \t\n\f<&#;]{0,31};?)/)) {
        out = out substr(rest, 1, RSTART - 1); ref = substr(rest, RSTART + 1, RLENGTH - 1)
        out = out replace_charref(ref); rest = substr(rest, RSTART + RLENGTH)
    }
    return out rest
}
function hesc(s) { gsub(/&/, "\\&amp;", s); gsub(/</, "\\&lt;", s); gsub(/>/, "\\&gt;", s); gsub(/"/, "\\&quot;", s); gsub(/'/, "\\&#x27;", s); return s }
function cp_prefix(s, n,   i, c, cnt, out) { out = ""; cnt = 0; for (i = 1; i <= length(s); i++) { c = substr(s, i, 1); if (!index(CONT, c)) { cnt++; if (cnt > n) break } out = out c } return out }
function clean(text, limit,   t, m, target, sp, i) {
    if (text == "") return ""
    t = text
    while (match(t, /[{]@link[ \t\n\r\f]+[^} \t\n\r\f]+([ \t\n\r\f]+[^}]*)?[}]/)) {
        m = substr(t, RSTART, RLENGTH); target = m
        sub(/^[{]@link[ \t\n\r\f]+/, "", target); sub(/[} \t\n\r\f].*$/, "", target)
        t = substr(t, 1, RSTART - 1) target substr(t, RSTART + RLENGTH)
    }
    gsub(/<[^>]+>/, "", t)
    t = unescape(t)
    gsub(/@see /, "", t); gsub(/@deprecated /, "Deprecated. ", t)
    gsub(UNISP, " ", t); gsub(/[ \t\n\r\f\013]+/, " ", t); sub(/^ /, "", t); sub(/ $/, "", t)
    if (limit && length(cp_prefix(t, limit)) < length(t)) {
        t = cp_prefix(t, limit); sp = 0; while ((i = index(substr(t, sp + 1), " ")) > 0) sp += i
        if (sp > 0) t = substr(t, 1, sp - 1)
        t = t ELL
    }
    return t
}
XSD_EOF_LIB.AWK
cat > "$TMP/attrs.awk" <<'XSD_EOF_ATTRS.AWK'
# ---- attrs.xml walker (ElementTree with comments, line-oriented): the file has one tag per line ----
function attr_val(text, key,   m, q1) {
    if (match(text, " " key "[ \t]*=[ \t]*\"[^\"]*\"")) { m = substr(text, RSTART, RLENGTH); q1 = index(m, "\""); return unescape(substr(m, q1 + 1, length(m) - q1 - 1)) }
    return ""
}
function last_name(n) { sub(/^.*:/, "", n); return n }
function read_attr(name, format, doc) {
    if (!(name in AFMT)) { AFMT[name] = ""; ADOC[name] = ""; AORDER[++AN] = name }
    if (format != "") { n = split(format, parts, "|"); for (i = 1; i <= n; i++) if (!((name SUBSEP parts[i]) in FSEEN)) { FSEEN[name SUBSEP parts[i]] = 1; AFMT[name] = (AFMT[name] == "" ? parts[i] : AFMT[name] "|" parts[i]) } }
    if (doc != "" && ADOC[name] == "") ADOC[name] = clean(doc)
}
function handle_tag(t,   name, format) {
    if (t ~ /<attr[ >]/) {
        name = attr_val(t, "name"); format = attr_val(t, "format")
        read_attr(last_name(name), format, PL[depth])
        if (depth > 0) { cur = cursty[depth]; if (!(cur SUBSEP 0 in STYC)) STYC[cur SUBSEP 0] = 0; STYA[cur, ++STYC[cur SUBSEP 0]] = last_name(name) }
        PL[depth] = ""
        inattr = (t !~ /\/>/ && t !~ /<\/attr>/)
        cattrib = last_name(name)
    } else if (t ~ /<declare-styleable[ >]/) {
        name = attr_val(t, "name")
        if (!(name in STY)) { STY[name] = 1; SORDER[++SN] = name }
        if (t !~ /\/>/) { depth++; cursty[depth] = name }   # self-closing: no level (no children)
    } else if (t ~ /<\/declare-styleable>/) { depth-- }
}
BEGIN { depth = 0; PL[0] = ""; incomment = 0; inattr = 0; init_lib(); load_entities(ENTFILE) }
{
    line = $0
    while (line != "") {
        if (incomment) {
            if ((p = index(line, "-->")) > 0) { comment = comment "\n" substr(line, 1, p - 1); incomment = 0; if (!inattr) PL[depth] = comment; line = substr(line, p + 3) } else { comment = comment "\n" line; line = "" }
            continue
        }
        if ((p = index(line, "<!--")) > 0) {
            before = substr(line, 1, p - 1); rest = substr(line, p + 4)
            if (before ~ /[^ \t]/) handle_tag(before)
            if ((q = index(rest, "-->")) > 0) { if (!inattr) PL[depth] = substr(rest, 1, q - 1); line = substr(rest, q + 3) } else { incomment = 1; comment = rest; line = "" }
            continue
        }
        if (inattr) {
            if (line ~ /<\/attr>/) { inattr = 0 }
            else if (line ~ /<enum[ \t]/) { n = attr_val(line, "name"); v = attr_val(line, "value"); k = cattrib SUBSEP n SUBSEP v; if (!(k in ESEEN)) { ESEEN[k] = 1; print cattrib "\te\t" n "\t" v > ENUMT } }
            else if (line ~ /<flag[ \t]/) { n = attr_val(line, "name"); v = attr_val(line, "value"); k = cattrib SUBSEP n SUBSEP v; if (!(k in ESEEN)) { ESEEN[k] = 1; print cattrib "\tf\t" n "\t" v > ENUMT } }
            line = ""
            continue
        }
        if (line ~ /<attr[ >]/ && line !~ /\/>/ && line !~ /<\/attr>/) { handle_tag(line); line = ""; continue }   # opens an attr with children
        if (line ~ /^[ \t]*</) { handle_tag(line); line = "" ; continue }
        line = ""
    }
}
END {
    for (i = 1; i <= AN; i++) { a = AORDER[i]; print a "\t" AFMT[a] "\t" ADOC[a] > ATTRT }
    for (i = 1; i <= SN; i++) { s = SORDER[i]; print s "\t#" (STYC[s SUBSEP 0] + 0) > STYT; for (j = 1; j <= STYC[s SUBSEP 0]; j++) print s "\t" STYA[s, j] > STYT }
}
XSD_EOF_ATTRS.AWK
cat > "$TMP/stubs.awk" <<'XSD_EOF_STUBS.AWK'
# ---- android-stubs-src.jar: class declarations (javadoc + annotations before `class X extends Y`) and the
# String constants of Manifest/PackageManager. Line-oriented replacement of the Python DOTALL regexes; the stubs keep
# declarations on one line (verified on platform 37: no `extends` on the next line, no multi-line constants).
function last_seg(s) { sub(/^.*\./, "", s); return s }
function resolve_sup(sup, pkg) { if (index(sup, ".") == 0) return (sup == "Object" ? "java.lang.Object" : pkg "." sup); return sup }
function handle_class(line, simple, pkg,   pre, m, name, sup) {
    if (match(line, /(public[ \t]+)?(abstract[ \t]+)?(final[ \t]+)?class[ \t]+[A-Za-z_][A-Za-z0-9_]*(<[^>]*>)?[ \t]+extends[ \t]+[A-Za-z0-9_.]+/)) {
        m = substr(line, RSTART, RLENGTH); pre = substr(line, 1, RSTART - 1)
        gsub(/@[A-Za-z_0-9.]+(\([^)]*\))?/, "", pre); gsub(/^[ \t]+|[ \t]+$/, "", pre)
        name = m; sub(/^.*class[ \t]+/, "", name); sub(/[ \t<].*$/, "", name)
        sup = m; sub(/^.*extends[ \t]+/, "", sup)
        if (name == simple) {
            fqn = pkg "." simple
            if (!(fqn in CSUPER)) { CORDER[++CN] = fqn }
            CSUPER[fqn] = resolve_sup(sup, pkg); CABS[fqn] = (m ~ /^(public[ \t]+)?(abstract[ \t]+)(final[ \t]+)?class/) ? 1 : 0; CDOC[fqn] = clean(span_doc(), 600)
            return 1
        }
    }
    return 0
}
function handle_const(line, simple,   m, name, val) {
    if (match(line, /public static final (java\.lang\.)?String [A-Za-z_][A-Za-z0-9_]* = "[^"]+";/)) {
        m = substr(line, RSTART, RLENGTH); name = m; sub(/^.*String /, "", name); sub(/ = .*$/, "", name); val = m; sub(/^.*= "/, "", val); sub(/";$/, "", val)
        print simple "\t" name "\t" val "\t" clean(PLC, 200) > CONSTT
    }
}
# The Python regex group (.*?)\*/ backtracks: its doc runs from the FIRST "/**" of the file to the "*/" that precedes the class
function span_doc(   out, i) {
    if (PL == "") return ""
    if (!(FD_SET && (FD_LINE < PL_SL || (FD_LINE == PL_SL && FD_COL < PL_SC)))) return PL
    out = substr(RAW[FD_LINE], FD_COL)
    for (i = FD_LINE + 1; i < PL_EL; i++) out = out "\n" RAW[i]
    return out "\n" substr(RAW[PL_EL], 1, PL_EC - 1)
}
function process_file(path,   simple, pkg, line, p, rest, q, after, t, depth, found, o, c, ln) {
    simple = path; sub(/\.java$/, "", simple); sub(/^.*\//, "", simple)
    pkg = ""; PL = ""; PLC = ""; indoc = 0; doc = ""; inann = 0; annparen = 0; found = 0; isconst = (simple == "Manifest" || simple == "PackageManager"); FD_SET = 0; ln = 0
    while ((getline line < path) > 0) {
        ln++; RAW[ln] = line
        if (pkg == "" && match(line, /^[ \t]*package[ \t]+[A-Za-z_0-9.]+/)) { pkg = substr(line, RSTART, RLENGTH); sub(/^[ \t]*package[ \t]+/, "", pkg) }
        if (!FD_SET && (p = index(line, "/**")) > 0) { FD_SET = 1; FD_LINE = ln; FD_COL = p + 3 }
        if (indoc) { if ((p = index(line, "*/")) > 0) { doc = doc "\n" substr(line, 1, p - 1); indoc = 0; PL = doc; PLC = doc; PL_EL = ln; PL_EC = p; line = substr(line, p + 2) } else { doc = doc "\n" line; continue } }
        if (inann) {   # inside the parentheses of a multi-line annotation: keeps the class doc, but not the constant doc
            o = gsub(/\(/, "(", line); c = gsub(/\)/, ")", line); annparen += o - c
            if (annparen <= 0) { inann = 0; line = "" }
            else { PL = PL; PLC = ""; line = "" }
            if (line == "") continue
        }
        if ((p = index(line, "/**")) > 0) {
            before = substr(line, 1, p - 1); rest = substr(line, p + 3)
            if (before ~ /[^ \t]/) { t = before; line = t; }
            else {
                PL_SL = ln; PL_SC = p + 3
                if ((q = index(rest, "*/")) > 0) { PL = substr(rest, 1, q - 1); PLC = PL; PL_EL = ln; PL_EC = q; line = substr(rest, q + 2) } else { indoc = 1; doc = rest; continue }
            }
        }
        if (line ~ /^[ \t]*$/) continue
        if (line ~ /^[ \t]*@[A-Za-z_0-9.]/) {
            o = gsub(/\(/, "(", line); c = gsub(/\)/, ")", line)
            if (o > c) { inann = 1; annparen = o - c; PLC = ""; continue }
            if (o > 0) PLC = ""
            sub(/^[ \t]*@[A-Za-z_0-9.]+(\([^)]*\))?/, "", line)   # the rest of the line may hold the declaration
            if (line ~ /^[ \t]*$/) continue
        }
        if (!found && handle_class(line, simple, pkg)) { found = 1; PL = ""; PLC = ""; if (!isconst) break; continue }
        if (isconst && handle_const(line, simple)) { PL = ""; PLC = ""; continue }
        PL = ""; PLC = ""
    }
    close(path)
}
BEGIN { while ((getline l < LISTFILE) > 0) files[++NF_] = l; close(LISTFILE); init_lib(); load_entities(ENTFILE)
       for (i = 1; i <= NF_; i++) process_file((ROOTDIR == "" ? "" : ROOTDIR "/") files[i])
       for (i = 1; i <= CN; i++) { f = CORDER[i]; print f "\t" CSUPER[f] "\t" CABS[f] "\t" CDOC[f] > CLASST }
}
XSD_EOF_STUBS.AWK
cat > "$TMP/gen.awk" <<'XSD_EOF_GEN.AWK'
# ---- generator: loads the intermediate TSVs written by the parsing stages, builds android-attrs.xsd and the 7
# element schemas in exactly the order of the original (Python) implementation; verified byte for byte on android-37.
function push(a, v) { a[++a[0]] = v }
function push_e(ents, attr, override, req) { push(ents, attr "\036" override "\036" req) }
function in_list(a, v,   i) { for (i = 1; i <= a[0]; i++) if (a[i] == v) return 1; return 0 }
function sort_list(a,   i, j, t) { for (i = 2; i <= a[0]; i++) { t = a[i]; for (j = i - 1; j >= 1 && a[j] > t; j--) a[j + 1] = a[j]; a[j + 1] = t } }
function last_seg(s) { sub(/^.*\./, "", s); return s }
function read_lines(f, arr,   n, l) { delete arr; n = 0; while ((getline l < f) > 0) arr[++n] = l; close(f); return n }
function startswith(s, p) { return substr(s, 1, length(p)) == p }
function endswith(s, p) { return length(s) >= length(p) && substr(s, length(s) - length(p) + 1) == p }
# ---- styleable_attrs: ordered union of the attributes of the given styleables
function sa_new(o) { delete o; o[0] = 0 }
function sa_add(o, sty,   i, a) { if (!(sty in STYC)) return; for (i = 1; i <= STYC[sty]; i++) { a = STYA[sty, i]; if (!in_list(o, a)) push(o, a) } }
function chain(fqn, out,   guard) { delete out; out[0] = 0; guard = "\n"; while ((fqn in CSUPER) && !index(guard, "\n" fqn "\n")) { push(out, fqn); guard = guard fqn "\n"; fqn = CSUPER[fqn] } }
function ents_from_attrs(ents, attrs,   i) { delete ents; ents[0] = 0; for (i = 1; i <= attrs[0]; i++) push_e(ents, attrs[i], "", 0) }
# ---- attribute schema (android namespace): LinkedHashMap semantics via ordered name lists
function simple_type(name, body) { if (!(name in AT)) push(ATORD, name); AT[name] = body }
function has_fmt(attr, f) { if (!(attr in AFMT)) return f == "string"; return index("|" AFMT[attr] "|", "|" f "|") > 0 }
function type_for(attr,   t, sb, k) {
    t = "t_" attr; gsub(/[^A-Za-z0-9_]/, "_", t)
    if (t in AT) return t
    if (EC[attr, "f"] > 0) {
        sb = "<xs:union><xs:simpleType><xs:restriction base=\"xs:string\">"
        for (k = 1; k <= EC[attr, "f"]; k++) sb = sb "<xs:enumeration value=\"" EK[attr, "f", k] "\"/>"
        simple_type(t, sb "</xs:restriction></xs:simpleType><xs:simpleType><xs:restriction base=\"xs:string\"><xs:pattern value=\"[A-Za-z0-9_]+(\\|[A-Za-z0-9_]+)*\"/></xs:restriction></xs:simpleType></xs:union>")
    } else if (EC[attr, "e"] > 0) {
        sb = "<xs:restriction base=\"xs:string\">"
        for (k = 1; k <= EC[attr, "e"]; k++) sb = sb "<xs:enumeration value=\"" EK[attr, "e", k] "\"/>"
        simple_type(t, sb "</xs:restriction>")
    } else if (has_fmt(attr, "boolean")) simple_type(t, "<xs:union memberTypes=\"xs:boolean\"><xs:simpleType><xs:restriction base=\"xs:string\"><xs:pattern value=\"(@|\\?)[\\w./+]+\"/></xs:restriction></xs:simpleType></xs:union>")
    else if (has_fmt(attr, "integer")) simple_type(t, "<xs:union memberTypes=\"xs:integer\"><xs:simpleType><xs:restriction base=\"xs:string\"><xs:pattern value=\"(@|\\?)[\\w./+]+|infinite\"/></xs:restriction></xs:simpleType></xs:union>")
    else if (has_fmt(attr, "dimension")) simple_type(t, "<xs:union><xs:simpleType><xs:restriction base=\"xs:string\"><xs:pattern value=\"(-?[0-9.]+(px|dp|dip|sp|pt|in|mm)|(@|\\?)[\\w./+]+|match_parent|wrap_content|fill_parent)\"/></xs:restriction></xs:simpleType></xs:union>")
    else if (has_fmt(attr, "fraction")) simple_type(t, "<xs:union><xs:simpleType><xs:restriction base=\"xs:string\"><xs:pattern value=\"([0-9.]+%|(@|\\?)[\\w./+]+)\"/></xs:restriction></xs:simpleType></xs:union>")
    else return "xs:string"
    return t
}
function enum_union(tname, vals, docs,   sb, i) {
    sb = "<xs:restriction base=\"xs:string\">"
    for (i = 1; i <= vals[0]; i++) { sb = sb "<xs:enumeration value=\"" hesc(vals[i]) "\">"; if (docs[i] != "") sb = sb "<xs:annotation><xs:documentation>" hesc(docs[i]) "</xs:documentation></xs:annotation>"; sb = sb "</xs:enumeration>" }
    simple_type(tname "_known", sb "</xs:restriction>")
    simple_type(tname, "<xs:union memberTypes=\"android:" tname "_known android:" tname "_any\"/>")
    if (!((tname "_any") in AT)) { AT[tname "_any"] = "<xs:restriction base=\"xs:string\"><xs:pattern value=\"[A-Za-z0-9_.$]*\"/></xs:restriction>"; push(ATORD, tname "_any") }
}
function a_group(name, ents,   body, seen, i, p, attr, override, req, t, doc, inner) {
    if (name in AG) return name
    delete seen; body = ""
    for (i = 1; i <= ents[0]; i++) {
        split(ents[i], p, "\036"); attr = p[1]; override = p[2]; req = (p[3] == "1")
        if (attr in seen) continue; seen[attr] = 1
        t = (override != "") ? override : type_for(attr)
        if (index(t, ":") == 0) t = "android:" t
        doc = ((attr in ADOC) && ADOC[attr] != "") ? clean(ADOC[attr], 600) : ""
        inner = (doc != "") ? "<xs:annotation><xs:documentation>" hesc(doc) "</xs:documentation></xs:annotation>" : ""
        body = body "<xs:attribute name=\"" attr "\" type=\"" t "\"" (req ? " use=\"required\"" : "") ">" inner "</xs:attribute>"
    }
    push(AGORD, name); AG[name] = "<xs:attributeGroup name=\"" name "\">" body "</xs:attributeGroup>"
    return name
}
function a_render(   sb, i) {
    sb = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<xs:schema xmlns:xs=\"http://www.w3.org/2001/XMLSchema\" xmlns:android=\"" ANDROID_NS "\" targetNamespace=\"" ANDROID_NS "\" elementFormDefault=\"qualified\" attributeFormDefault=\"qualified\" version=\"1.0\">\n<xs:annotation><xs:documentation>Android attribute groups and types (generated from the SDK platform attrs.xml).</xs:documentation></xs:annotation>\n"
    for (i = 1; i <= ATORD[0]; i++) sb = sb "<xs:simpleType name=\"" ATORD[i] "\">" AT[ATORD[i]] "</xs:simpleType>\n"
    for (i = 1; i <= AGORD[0]; i++) sb = sb AG[AGORD[i]] "\n"
    return sb "</xs:schema>\n"
}
# ---- element schema (no namespace); one Schema at a time
function s_reset(note) { delete CT; CT[0] = 0; delete EL; EL[0] = 0; SN = note }
function s_g(name, ents) { return "android:" a_group(name, ents) }
function s_wildcard() { return "<xs:anyAttribute namespace=\"" OTHER_NS "\" processContents=\"skip\"/>" }
function s_la(name, type, required, doc,   inner) { inner = (doc != "") ? "<xs:annotation><xs:documentation>" hesc(doc) "</xs:documentation></xs:annotation>" : ""; return "<xs:attribute name=\"" name "\" type=\"" type "\"" (required ? " use=\"required\"" : "") ">" inner "</xs:attribute>" }
function s_la1(name) { return s_la(name, "xs:string", 0, "") }
function s_la2(name, type) { return s_la(name, type, 0, "") }
function s_lar(name) { return s_la(name, "xs:string", 1, "") }
function s_complex(name, base, groups, hasChildren, children, localAttrs, mixed, anyChildren,   m, refs, content, ch, i) {
    m = mixed ? " mixed=\"true\"" : ""
    refs = ""; for (i = 1; i <= groups[0]; i++) refs = refs "<xs:attributeGroup ref=\"" groups[i] "\"/>"
    content = ""
    if (hasChildren) {
        if (anyChildren) content = "<xs:sequence><xs:any namespace=\"##any\" processContents=\"skip\" minOccurs=\"0\" maxOccurs=\"unbounded\"/></xs:sequence>"
        else if (children[0] > 0) {
            ch = "<xs:choice minOccurs=\"0\" maxOccurs=\"unbounded\">"
            for (i = 1; i <= children[0]; i++) ch = ch (children[i] == "@aapt" ? "<xs:any namespace=\"" NS_AAPT "\" processContents=\"skip\"/>" : children[i] == "@xliff" ? "<xs:any namespace=\"" NS_XLIFF "\" processContents=\"skip\"/>" : "<xs:element ref=\"" children[i] "\"/>")
            content = ch "</xs:choice>"
        }
    }
    if (base != "") push(CT, "<xs:complexType name=\"" name "\"" m "><xs:complexContent><xs:extension base=\"" base "\">" content refs localAttrs "</xs:extension></xs:complexContent></xs:complexType>")
    else push(CT, "<xs:complexType name=\"" name "\"" m ">" content refs localAttrs "</xs:complexType>")
}
function s_element(name, type, doc,   inner) { inner = (doc != "") ? "<xs:annotation><xs:documentation>" hesc(clean(doc, 600)) "</xs:documentation></xs:annotation>" : ""; push(EL, "<xs:element name=\"" name "\" type=\"" type "\">" inner "</xs:element>") }
function s_raw(xml) { push(EL, xml) }
function s_render(   sb, i) {
    sb = "<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n<xs:schema xmlns:xs=\"http://www.w3.org/2001/XMLSchema\" xmlns:android=\"" ANDROID_NS "\" xmlns:xliff=\"urn:oasis:names:tc:xliff:document:1.2\" xmlns:aapt=\"http://schemas.android.com/aapt\" elementFormDefault=\"unqualified\" attributeFormDefault=\"unqualified\" version=\"1.0\">\n<xs:annotation><xs:documentation>" hesc(SN) "</xs:documentation></xs:annotation>\n<xs:import namespace=\"" ANDROID_NS "\" schemaLocation=\"android-attrs.xsd\"/>\n"
    for (i = 1; i <= CT[0]; i++) sb = sb CT[i] "\n"
    for (i = 1; i <= EL[0]; i++) sb = sb EL[i] "\n"
    return sb "</xs:schema>\n"
}
function save(name, text) { printf "%s", text > (OUT "/" name); close(OUT "/" name); printf "  %-24s %5d KB\n", name, int(length(text) / 1024) }
function none_arr(n) { delete n; n[0] = 0 }
# ============================================================================ 1. LAYOUT
function gen_layout(   base, ents, common, children, i, j, k, a, simple, ch, cs, entries, groups, none, tagGroup, cc, inc, n, g) {
    s_reset("Android layout XML (res/layout*.xml), generated from the SDK platform data.")
    sa_new(base); sa_add(base, "View"); for (i = 1; i <= LPS[0]; i++) sa_add(base, LPS[i])
    ents_from_attrs(ents, base); common = s_g("a_view_common", ents)
    delete children; children[0] = 0; delete seen; n = 0
    for (i = 1; i <= VIEWS[0]; i++) {
        simple = last_seg(VIEWS[i]); if (simple in seen) continue; seen[simple] = 1
        delete entries; entries[0] = 0
        chain(VIEWS[i], ch)
        for (j = 1; j <= ch[0]; j++) {
            cs = last_seg(ch[j]); if (!(cs in STYC) || cs == "View") continue
            for (k = 1; k <= STYC[cs]; k++) { a = STYA[cs, k]; if (!in_list(base, a)) push_e(entries, a, "", 0) }
        }
        n++; ELN[n] = simple; ELC[n] = (VIEWS[i] in CONTAINERS) ? 1 : 0; ELD[n] = CDOC[VIEWS[i]]; ELG[n, 0] = 0
        if (entries[0] > 0) ELG[n, ++ELG[n, 0]] = s_g("v_" simple, entries)
        push(children, simple)
    }
    delete ents; ents[0] = 0; push_e(ents, "value", "", 0); push_e(ents, "id", "", 0); tagGroup = s_g("a_tag", ents)
    push(CT, "<xs:complexType name=\"c_leaf\"><xs:choice minOccurs=\"0\" maxOccurs=\"unbounded\"><xs:element name=\"requestFocus\"><xs:complexType/></xs:element><xs:element name=\"tag\"><xs:complexType><xs:attributeGroup ref=\"" tagGroup "\"/>" s_wildcard() "</xs:complexType></xs:element></xs:choice><xs:attributeGroup ref=\"" common "\"/>" s_la("style", "xs:string", 0, "Reference to a style (@style/...).") s_wildcard() "</xs:complexType>")
    cc = "<xs:complexType name=\"c_container\"><xs:complexContent><xs:extension base=\"c_leaf\"><xs:choice minOccurs=\"0\" maxOccurs=\"unbounded\">"
    for (i = 1; i <= children[0]; i++) cc = cc "<xs:element ref=\"" children[i] "\"/>"
    push(CT, cc "</xs:choice></xs:extension></xs:complexContent></xs:complexType>")
    none_arr(none)
    for (i = 1; i <= n; i++) { delete groups; groups[0] = ELG[i, 0]; for (j = 1; j <= ELG[i, 0]; j++) groups[j] = ELG[i, j]; s_complex("c_" ELN[i], ELC[i] ? "c_container" : "c_leaf", groups, 0, none, "", 0, 0); s_element(ELN[i], "c_" ELN[i], ELD[i]) }
    delete inc; inc[0] = 0; for (i = 1; i <= STYC["Include"]; i++) { a = STYA["Include", i]; if (!in_list(base, a)) push(inc, a) }
    ents_from_attrs(ents, inc); delete groups; groups[0] = 0; push(groups, common); push(groups, s_g("a_include", ents))
    s_complex("c_include", "", groups, 1, children, s_la("layout", "xs:string", 1, "Layout resource to include (@layout/...).") s_wildcard(), 0, 0)
    s_element("include", "c_include", "Includes another layout resource.")
    delete groups; groups[0] = 0; s_complex("c_merge", "", groups, 1, children, s_wildcard(), 0, 0)
    s_element("merge", "c_merge", "Root of an included layout: children are merged into the including parent.")
    delete groups; groups[0] = 0; s_complex("c_view", "c_container", groups, 0, none, s_la("class", "xs:string", 1, "Fully qualified class name of a custom view."), 0, 0)
    s_element("view", "c_view", "Instantiates a custom view by class name.")
    delete ents; ents[0] = 0; push_e(ents, "name", "", 0); delete groups; groups[0] = 0; push(groups, s_g("a_fragment", ents))
    s_complex("c_fragment", "c_leaf", groups, 0, none, "", 0, 0)
    s_element("fragment", "c_fragment", "Deprecated framework fragment container; prefer FragmentContainerView / androidx fragments.")
    axdoc = "AndroidX / Material Components view (its own attributes use the app: namespace)."
    delete groups; groups[0] = 0; s_complex("c_androidx_leaf", "c_leaf", groups, 0, none, "", 0, 0); s_complex("c_androidx_container", "c_container", groups, 0, none, "", 0, 0)
    n = split("androidx.appcompat.widget.AppCompatTextView androidx.appcompat.widget.AppCompatButton androidx.appcompat.widget.AppCompatImageView com.google.android.material.floatingactionbutton.FloatingActionButton com.google.android.material.textfield.TextInputEditText com.google.android.material.chip.Chip com.google.android.material.button.MaterialButton com.google.android.material.imageview.ShapeableImageView", axl, " ")
    for (i = 1; i <= n; i++) s_element(axl[i], "c_androidx_leaf", axdoc)
    n = split("androidx.recyclerview.widget.RecyclerView androidx.constraintlayout.widget.ConstraintLayout androidx.coordinatorlayout.widget.CoordinatorLayout androidx.appcompat.widget.Toolbar androidx.core.widget.NestedScrollView androidx.viewpager.widget.ViewPager androidx.viewpager2.widget.ViewPager2 androidx.cardview.widget.CardView androidx.fragment.app.FragmentContainerView androidx.swiperefreshlayout.widget.SwipeRefreshLayout com.google.android.material.textfield.TextInputLayout com.google.android.material.card.MaterialCardView com.google.android.material.appbar.AppBarLayout com.google.android.material.appbar.CollapsingToolbarLayout com.google.android.material.bottomnavigation.BottomNavigationView com.google.android.material.navigation.NavigationView com.google.android.material.tabs.TabLayout", axc, " ")
    for (i = 1; i <= n; i++) s_element(axc[i], "c_androidx_container", axdoc)
    save("android-layout.xsd", s_render())
}

# ============================================================================ 2. MANIFEST
function me(name, styleable,   e, k) { none_arr(e); none_arr(k); m_elem(name, styleable, k, 0, "", "", e) }
function mek(name, styleable, kids,   e) { none_arr(e); m_elem(name, styleable, kids, 1, "", "", e) }
function med(name, styleable, kids, docs,   e) { none_arr(e); m_elem(name, styleable, kids, 1, docs, "", e) }
function met(name, styleable, kids, docs, type,   e) { none_arr(e); m_elem(name, styleable, kids, 1, docs, type, e) }
function m_elem(name, styleable, kids, hasKids, docs, nameType, extra,   ents, sa, groups, i) {
    delete ents; ents[0] = 0; sa_new(sa); sa_add(sa, styleable)
    for (i = 1; i <= sa[0]; i++) push_e(ents, sa[i], (sa[i] == "name" ? nameType : ""), 0)
    delete groups; groups[0] = 0; push(groups, s_g("m_" name, ents)); for (i = 1; i <= extra[0]; i++) push(groups, extra[i])
    s_complex("c_" name, "", groups, hasKids, kids, s_wildcard(), 0, 0)
    s_element(name, "c_" name, docs)
}
function gen_manifest(   empty, acts, actsD, cats, catsD, sb, i, intent, kids, scr, pp, pq, ents, extra, groups) {
    s_reset("AndroidManifest.xml, generated from the SDK platform data.")
    none_arr(empty)
    for (i = 1; i <= ACT[0]; i++) { acts[i] = ACT[i]; actsD[i] = "" }; acts[0] = ACT[0]
    for (i = 1; i <= CAT[0]; i++) { cats[i] = CAT[i]; catsD[i] = "" }; cats[0] = CAT[0]
    enum_union("t_permission", PVAL, PDOC); enum_union("t_action", acts, actsD); enum_union("t_category", cats, catsD); enum_union("t_feature", FVAL, FDOC)
    sb = "<xs:restriction base=\"xs:string\">"; for (i = 1; i <= CAT[0]; i++) sb = sb "<xs:enumeration value=\"" hesc(CAT[i]) "\"/>"; simple_type("t_category", sb "</xs:restriction>")
    sb = "<xs:restriction base=\"xs:string\">"
    for (i = 1; i <= FVAL[0]; i++) { sb = sb "<xs:enumeration value=\"" hesc(FVAL[i]) "\">"; if (FDOC[i] != "") sb = sb "<xs:annotation><xs:documentation>" hesc(FDOC[i]) "</xs:documentation></xs:annotation>"; sb = sb "</xs:enumeration>" }
    simple_type("t_feature", sb "</xs:restriction>")
    split("action category data", intent, " "); intent[0] = 3
    split("uses-sdk uses-permission uses-permission-sdk-23 permission permission-tree permission-group uses-feature uses-feature-group uses-configuration supports-screens compatible-screens supports-input queries instrumentation application extension-sdk uses-split protected-broadcast original-package adopt-permissions overlay key-set upgrade-key-set restrict-update allow-component-access install-constraints", kids, " "); kids[0] = 26; mek("manifest", "AndroidManifest", kids)
    none_arr(kids); med("uses-sdk", "AndroidManifestUsesSdk", kids, "SDK versions: android:minSdkVersion, targetSdkVersion, maxSdkVersion.")
    none_arr(kids); met("uses-permission", "AndroidManifestUsesPermission", kids, "Declares a permission; android:name values from android.Manifest.permission.", "t_permission")
    none_arr(kids); met("uses-permission-sdk-23", "AndroidManifestUsesPermission", kids, "", "t_permission")
    none_arr(kids); med("permission", "AndroidManifestPermission", kids, "Declares a permission defined by this app.")
    me("permission-tree", "AndroidManifestPermissionTree"); me("permission-group", "AndroidManifestPermissionGroup")
    none_arr(kids); met("uses-feature", "AndroidManifestUsesFeature", kids, "", "t_feature")
    split("uses-feature", kids, " "); kids[0] = 1; mek("uses-feature-group", "AndroidManifestFeatureGroup", kids)
    me("uses-configuration", "AndroidManifestUsesConfiguration"); me("supports-screens", "AndroidManifestSupportsScreens")
    split("screen", kids, " "); kids[0] = 1; mek("compatible-screens", "AndroidManifest", kids)
    delete scr; scr[0] = 0; push_e(scr, "screenSize", "xs:string", 0); push_e(scr, "screenDensity", "xs:string", 0); delete groups; groups[0] = 0; push(groups, s_g("m_screen", scr))
    none_arr(empty); s_complex("c_screen", "", groups, 0, empty, s_wildcard(), 0, 0); s_element("screen", "c_screen", "Screen size / density (small, normal, large, xlarge; ldp, mdp, hdp, xhdp\342\200\246).")
    split("input-type", kids, " "); kids[0] = 1; mek("supports-input", "AndroidManifest", kids)
    delete ents; ents[0] = 0; push_e(ents, "name", "", 0); delete groups; groups[0] = 0; push(groups, s_g("m_input-type", ents))
    s_complex("c_input-type", "", groups, 0, empty, s_wildcard(), 0, 0); s_element("input-type", "c_input-type", "Input device type: keyboard, navigation, touch, stylus, trackball\342\200\246")
    split("intent package provider", kids, " "); kids[0] = 3; mek("queries", "AndroidManifestQueries", kids)
    mek("intent", "AndroidManifestQueriesIntent", intent); me("package", "AndroidManifestQueriesPackage"); me("instrumentation", "AndroidManifestInstrumentation")
    split("activity activity-alias service receiver provider uses-library uses-native-library uses-static-library meta-data property profileable attribution layout", kids, " "); kids[0] = 13; mek("application", "AndroidManifestApplication", kids)
    med("intent-filter", "AndroidManifestIntentFilter", intent, "Declares the intent actions/categories/data a component responds to.")
    split("activity AndroidManifestActivity activity-alias AndroidManifestActivityAlias service AndroidManifestService receiver AndroidManifestReceiver", comps, " ")
    for (ci = 1; ci <= 7; ci += 2) { delete kids; kids[0] = 0; push(kids, "intent-filter"); for (i = 1; i <= 3; i++) push(kids, intent[i]); push(kids, "meta-data"); push(kids, "layout"); mek(comps[ci], comps[ci + 1], kids) }
    sa_new(pp); sa_add(pp, "AndroidManifestProvider"); sa_new(pq); sa_add(pq, "AndroidManifestQueriesProvider"); delete pql; pql[0] = 0; for (i = 1; i <= pq[0]; i++) if (!in_list(pp, pq[i])) push(pql, pq[i])
    ents_from_attrs(ents, pql); delete extra; extra[0] = 0; push(extra, s_g("m_provider_queries", ents))
    split("grant-uri-permission path-permission meta-data", kids, " "); kids[0] = 3; m_elem("provider", "AndroidManifestProvider", kids, 1, "", "", extra)
    me("grant-uri-permission", "AndroidManifestGrantUriPermission"); me("path-permission", "AndroidManifestPathPermission")
    none_arr(kids); med("meta-data", "AndroidManifestMetaData", kids, "A name/value pair for the component: android:name plus android:value or android:resource.")
    me("property", "AndroidManifestProperty"); me("uses-library", "AndroidManifestUsesLibrary"); me("uses-native-library", "AndroidManifestUsesNativeLibrary"); me("uses-static-library", "AndroidManifestUsesStaticLibrary")
    me("layout", "AndroidManifestLayout"); me("profileable", "AndroidManifestProfileable"); me("attribution", "AndroidManifestAttribution"); me("extension-sdk", "AndroidManifestExtensionSdk")
    me("uses-split", "AndroidManifestUsesSplit"); me("protected-broadcast", "AndroidManifestProtectedBroadcast"); me("original-package", "AndroidManifestOriginalPackage"); me("adopt-permissions", "AndroidManifestAdoptPermissions")
    me("overlay", "AndroidManifestResourceOverlay")
    split("public-key upgrade-key-set", kids, " "); kids[0] = 2; mek("key-set", "AndroidManifestKeySet", kids)
    me("public-key", "AndroidManifestPublicKey"); me("upgrade-key-set", "AndroidManifestUpgradeKeySet"); me("restrict-update", "AndroidManifestRestrictUpdate")
    split("allow-component-access-package", kids, " "); kids[0] = 1; mek("allow-component-access", "AndroidManifestAllowComponentAccess", kids)
    me("allow-component-access-package", "AndroidManifestAllowComponentAccessPackage")
    split("install-constraints-fingerprint-prefix", kids, " "); kids[0] = 1; mek("install-constraints", "AndroidManifestInstallConstraints", kids)
    me("install-constraints-fingerprint-prefix", "AndroidManifestInstallConstraintsFingerprintPrefix")
    none_arr(kids); met("action", "AndroidManifestAction", kids, "Intent action, e.g. android.intent.action.VIEW.", "t_action")
    none_arr(kids); met("category", "AndroidManifestCategory", kids, "Intent category, e.g. android.intent.category.LAUNCHER.", "t_category")
    none_arr(kids); med("data", "AndroidManifestData", kids, "Intent data filter: scheme, host, port, path*/pathPattern, mimeType.")
    save("android-manifest.xsd", s_render())
}
# ============================================================================ 3. VALUES (no android namespace at all)
function ct(name, attrsXml, children, hasChildren, mixed, textChildren,   content, ch, i, w) {
    w = s_wildcard(); content = ""
    if (textChildren) content = "<xs:sequence><xs:any namespace=\"##any\" processContents=\"skip\" minOccurs=\"0\" maxOccurs=\"unbounded\"/></xs:sequence>"
    else if (hasChildren && children[0] > 0) {
        ch = "<xs:choice minOccurs=\"0\" maxOccurs=\"unbounded\">"
        for (i = 1; i <= children[0]; i++) ch = ch (children[i] == "@aapt" ? "<xs:any namespace=\"" NS_AAPT "\" processContents=\"skip\"/>" : children[i] == "@xliff" ? "<xs:any namespace=\"" NS_XLIFF "\" processContents=\"skip\"/>" : "<xs:element ref=\"" children[i] "\"/>")
        content = ch "</xs:choice>"
    }
    push(CT, "<xs:complexType name=\"" name "\"" (mixed ? " mixed=\"true\"" : "") ">" content attrsXml w "</xs:complexType>")
}
function gen_values(   empty, fmt, k, i, n) {
    s_reset("Android resource values (res/values*/*.xml): strings, colors, dimens, styles, attrs\342\200\246")
    none_arr(empty)
    split("b i u tt big small sup sub li p a font @xliff", fmt, " "); fmt[0] = 13
    ct("c_named", s_lar("name"), empty, 0, 0, 0)
    ct("c_string", s_la1("name") s_la2("translatable", "xs:boolean") s_la2("formatted", "xs:boolean"), fmt, 1, 1, 0)
    n = split("b i u tt big small sup sub li p font", tags, " "); for (i = 1; i <= n; i++) s_raw("<xs:element name=\"" tags[i] "\" type=\"xs:anyType\"/>")
    s_raw("<xs:element name=\"a\"><xs:complexType mixed=\"true\"><xs:sequence><xs:any namespace=\"##any\" processContents=\"skip\" minOccurs=\"0\" maxOccurs=\"unbounded\"/></xs:sequence><xs:attribute name=\"href\" type=\"xs:string\"/></xs:complexType></xs:element>")
    ct("c_item_string", s_la1("name"), empty, 0, 1, 1); s_element("item", "c_item_string", "Item of a string-array / child element of other resources.")
    s_raw("<xs:element name=\"plurals-item\" type=\"c_item_qty\"/>")
    ct("c_item_qty", s_la2("quantity", "xs:string"), empty, 0, 1, 1)
    split("item", k, " "); k[0] = 1; ct("c_plurals", s_lar("name"), k, 1, 0, 0); ct("c_string_array", s_lar("name"), k, 1, 0, 0)
    ct("c_item_value", s_la1("name") s_la1("type") s_la1("format"), empty, 0, 1, 1)
    ct("c_value", s_la1("value"), empty, 0, 1, 1)
    ct("c_style_item", s_lar("name"), empty, 0, 1, 1); s_raw("<xs:element name=\"style-item\" type=\"c_style_item\"/>")
    ct("c_style", s_lar("name") s_la1("parent"), k, 1, 0, 0)
    s_raw("<xs:element name=\"enum\"><xs:complexType><xs:attribute name=\"name\" type=\"xs:string\" use=\"required\"/><xs:attribute name=\"value\" type=\"xs:string\" use=\"required\"/></xs:complexType></xs:element>")
    s_raw("<xs:element name=\"flag\"><xs:complexType><xs:attribute name=\"name\" type=\"xs:string\" use=\"required\"/><xs:attribute name=\"value\" type=\"xs:string\" use=\"required\"/></xs:complexType></xs:element>")
    split("enum flag", k, " "); k[0] = 2; ct("c_attr", s_lar("name") s_la1("format"), k, 1, 0, 0)
    split("attr", k, " "); k[0] = 1; ct("c_styleable", s_lar("name"), k, 1, 0, 0)
    ct("c_eat", "", empty, 0, 0, 0)
    ct("c_public", s_la1("name") s_la1("type") s_la1("id"), empty, 0, 0, 0)
    ct("c_add", s_la1("name") s_la1("type"), empty, 0, 0, 0)
    n = split("string string-array plurals color dimen integer bool item style attr declare-styleable eat-comment public add-resource", kids, " ")
    sb = "<xs:complexType name=\"c_resources\"><xs:choice minOccurs=\"0\" maxOccurs=\"unbounded\">"; for (i = 1; i <= n; i++) sb = sb "<xs:element ref=\"" kids[i] "\"/>"; push(CT, sb "</xs:choice>" s_wildcard() "</xs:complexType>")
    s_element("resources", "c_resources", "Root of a values resource file.")
    n = split("string:c_string plurals:c_plurals string-array:c_string_array color:c_item_value dimen:c_item_value integer:c_item_value bool:c_value style:c_style attr:c_attr declare-styleable:c_styleable eat-comment:c_eat public:c_public add-resource:c_add", pairs, " ")
    for (i = 1; i <= n; i++) { split(pairs[i], p, ":"); s_element(p[1], p[2]) }
    save("android-values.xsd", s_render())
}
# ============================================================================ 4. DRAWABLE
function d_E(name, stys, kids, hasKids, docs, any,   ents, groups) {
    delete groups; groups[0] = 0
    if (stys[0] > 0) { sa_new(sa); for (i = 1; i <= stys[0]; i++) sa_add(sa, stys[i]); ents_from_attrs(ents, sa); push(groups, s_g("d_" name, ents)) }
    s_complex("c_" name, "", groups, hasKids, kids, s_wildcard(), 0, any); s_element(name, "c_" name, docs)
}
function d_sub(name, attrs, docs,   ents, groups, none) {
    ents_from_attrs(ents, attrs); delete groups; groups[0] = 0; push(groups, s_g("d_" name, ents)); none_arr(none)
    s_complex("c_" name, "", groups, 0, none, s_wildcard(), 0, 0); s_element(name, "c_" name, docs)
}
function lst(s, out,   n) { n = split(s, out, " "); out[0] = n }
function gen_drawable(   st, kids, none, ents, groups, attrs) {
    s_reset("Android drawables (res/drawable*/*.xml, mipmap, color): selector, shape, layer-list, vector, ripple\342\200\246")
    none_arr(none)
    lst("StateListDrawable DrawableStates", st); lst("item", kids); d_E("selector", st, kids, 1, "State list drawable: items chosen by view state (state_pressed, state_selected\342\200\246).", 0)
    sa_new(sa); sa_add(sa, "StateListDrawableItem"); sa_add(sa, "DrawableStates"); sa_add(sa, "LayerDrawableItem"); sa_add(sa, "LevelListDrawableItem"); sa_add(sa, "AnimationDrawableItem"); push(sa, "id")
    ents_from_attrs(ents, sa); delete groups; groups[0] = 0; push(groups, s_g("d_item", ents)); lst("bitmap", kids)
    s_complex("c_item", "", groups, 1, kids, s_wildcard(), 0, 0); s_element("item", "c_item", "Entry of selector / layer-list / level-list / animation-list (android:drawable, state_*, top/left/\342\200\246).")
    sa_new(sa); sa_add(sa, "BitmapDrawable"); ents_from_attrs(ents, sa); delete groups; groups[0] = 0; push(groups, s_g("d_bitmap", ents))
    s_complex("c_bitmap", "", groups, 0, none, s_wildcard(), 0, 0); s_element("bitmap", "c_bitmap", "Bitmap drawable (src, gravity, tileMode\342\200\246).")
    lst("GradientDrawable", st); lst("gradient corners stroke padding size", kids); d_E("shape", st, kids, 1, "Shape drawable: rectangle, oval, line, ring.", 0)
    lst("startColor centerColor endColor useLevel angle type centerX centerY gradientRadius", attrs); d_sub("gradient", attrs, "Gradient of a shape.")
    lst("radius topLeftRadius topRightRadius bottomLeftRadius bottomRightRadius", attrs); d_sub("corners", attrs, "Corners of a rectangle shape.")
    lst("width color dashWidth dashGap", attrs); d_sub("stroke", attrs, "Stroke of a shape.")
    lst("left top right bottom", attrs); d_sub("padding", attrs, "Padding of a shape.")
    lst("width height", attrs); d_sub("size", attrs, "Intrinsic size of a shape.")
    lst("LayerDrawable", st); lst("item", kids); d_E("layer-list", st, kids, 1, "Layered drawable: items stacked bottom-to-top.", 0)
    lst("LevelListDrawable", st); d_E("level-list", st, kids, 1, "Items selected by level (android:minLevel / maxLevel).", 0)
    none_arr(st); d_E("transition", st, kids, 1, "Cross-fade between two layers.", 1)
    lst("RippleDrawable", st); d_E("ripple", st, kids, 1, "Touch feedback ripple (API 21+).", 0)
    lst("InsetDrawable", st); d_E("inset", st, kids, 1, "Insets another drawable.", 0)
    lst("RotateDrawable", st); d_E("rotate", st, kids, 1, "Rotates another drawable.", 0)
    lst("ScaleDrawable", st); d_E("scale", st, kids, 1, "Scales another drawable.", 0)
    lst("VectorDrawable", st); lst("path group clip-path @aapt", kids); d_E("vector", st, kids, 1, "Vector drawable (API 21+).", 0)
    sa_new(sa); sa_add(sa, "VectorDrawablePath"); ents_from_attrs(ents, sa); delete groups; groups[0] = 0; push(groups, s_g("d_path", ents))
    s_complex("c_path", "", groups, 0, none, s_wildcard(), 0, 0); s_element("path", "c_path", "A path in a vector drawable (pathData, fillColor, strokeColor\342\200\246).")
    sa_new(sa); sa_add(sa, "VectorDrawableGroup"); ents_from_attrs(ents, sa); delete groups; groups[0] = 0; push(groups, s_g("d_group", ents)); lst("path group clip-path", kids)
    s_complex("c_group", "", groups, 1, kids, s_wildcard(), 0, 0); s_element("group", "c_group", "Group of paths in a vector drawable (rotation, pivot, scale, translate).")
    delete ents; ents[0] = 0; push_e(ents, "name", "", 0); push_e(ents, "pathData", "", 0); delete groups; groups[0] = 0; push(groups, s_g("d_clip-path", ents))
    s_complex("c_clip-path", "", groups, 0, none, s_wildcard(), 0, 0); s_element("clip-path", "c_clip-path", "Clips sibling paths to a path.")
    lst("AnimatedVectorDrawable", st); lst("target", kids); d_E("animated-vector", st, kids, 1, "Animated vector drawable.", 0)
    lst("name animation", attrs); d_sub("target", attrs, "Targets a group/path with an animator (@animator/...).")
    lst("AnimationDrawable", st); lst("item", kids); d_E("animation-list", st, kids, 1, "Frame animation (android:oneshot).", 0)
    lst("StateListDrawable AnimationDrawable", st); d_E("animated-selector", st, kids, 1, "Animated state list drawable.", 0)
    save("android-drawable.xsd", s_render())
}
# ============================================================================ 5. ANIM / ANIMATOR
function n_E(name, stys, kids, hasKids, docs,   ents, groups) {
    delete groups; groups[0] = 0
    if (stys[0] > 0) { sa_new(sa); for (i = 1; i <= stys[0]; i++) sa_add(sa, stys[i]); ents_from_attrs(ents, sa); push(groups, s_g("n_" name, ents)) }
    s_complex("c_" name, "", groups, hasKids, kids, s_wildcard(), 0, 0); s_element(name, "c_" name, docs)
}
function gen_anim(   st, kids, none, ents, groups, tags, i, stn) {
    s_reset("Android view animations and property animators (res/anim*/*.xml, res/animator*/*.xml).")
    none_arr(none)
    lst("AnimationSet", st); lst("alpha scale translate rotate objectAnimator animator set", kids); n_E("set", st, kids, 1, "Set of animations / animators.")
    lst("AlphaAnimation Animation", st); n_E("alpha", st, none, 0, "Fade animation: fromAlpha \342\206\222 toAlpha.")
    lst("ScaleAnimation Animation", st); n_E("scale", st, none, 0, "Scale animation.")
    lst("TranslateAnimation Animation", st); n_E("translate", st, none, 0, "Translate animation.")
    lst("RotateAnimation Animation", st); n_E("rotate", st, none, 0, "Rotate animation.")
    lst("PropertyAnimator", st); lst("propertyValuesHolder", kids); n_E("objectAnimator", st, kids, 1, "Property animator: propertyName, valueFrom/valueTo, duration.")
    lst("Animator", st); n_E("animator", st, none, 0, "Value animator: valueFrom/valueTo, duration.")
    delete ents; ents[0] = 0; push_e(ents, "propertyName", "", 0); delete groups; groups[0] = 0; push(groups, s_g("n_pvh", ents)); lst("keyframe", kids)
    s_complex("c_propertyValuesHolder", "", groups, 1, kids, s_wildcard(), 0, 0); s_element("propertyValuesHolder", "c_propertyValuesHolder", "Holds keyframes for a property.")
    delete ents; ents[0] = 0; push_e(ents, "fraction", "", 0); push_e(ents, "value", "", 0); push_e(ents, "interpolator", "", 0); push_e(ents, "valueType", "", 0); delete groups; groups[0] = 0; push(groups, s_g("n_keyframe", ents))
    s_complex("c_keyframe", "", groups, 0, none, s_wildcard(), 0, 0); s_element("keyframe", "c_keyframe", "A keyframe: fraction + value.")
    n = split("accelerateDecelerate accelerate anticipate anticipateOvershoot bounce cycle decelerate linear overshoot", tags, " ")
    for (i = 1; i <= n; i++) {
        stn = toupper(substr(tags[i], 1, 1)) substr(tags[i], 2) "Interpolator"
        if (stn in STYC) { lst(stn, st) } else { none_arr(st) }
        n_E(tags[i], st, none, 0, tags[i] " interpolator.")
    }
    save("android-anim.xsd", s_render())
}
# ============================================================================ 6. MENU
function gen_menu(   none, ents, groups, kids) {
    s_reset("Android menu resources (res/menu/*.xml).")
    none_arr(none)
    sa_new(sa); sa_add(sa, "MenuItem"); ents_from_attrs(ents, sa); delete groups; groups[0] = 0; push(groups, s_g("u_item", ents))
    s_complex("c_item", "", groups, 0, none, s_wildcard(), 0, 0); s_element("item", "c_item", "A menu item: id, title, icon, showAsAction, orderInCategory\342\200\246")
    sa_new(sa); sa_add(sa, "MenuGroup"); ents_from_attrs(ents, sa); delete groups; groups[0] = 0; push(groups, s_g("u_group", ents)); lst("item", kids)
    s_complex("c_group", "", groups, 1, kids, s_wildcard(), 0, 0); s_element("group", "c_group", "Group of items sharing enabled / visible / checkableBehavior.")
    delete groups; groups[0] = 0; lst("item group menu", kids)
    s_complex("c_menu", "", groups, 1, kids, s_wildcard(), 0, 0); s_element("menu", "c_menu", "Root of a menu resource.")
    save("android-menu.xsd", s_render())
}
# ============================================================================ 7. XML (res/xml)
function gen_xml(   none, groups, kids, i, t, docs, stn, specs, n, p) {
    s_reset("Miscellaneous Android XML resources (res/xml/*.xml): network security config, searchable, appwidget-provider\342\200\246")
    none_arr(none)
    delete groups; groups[0] = 0; lst("base-config domain-config debug-overrides pin-set", kids); s_complex("c_nsc_root", "", groups, 1, kids, s_wildcard(), 0, 0)
    s_element("network-security-config", "c_nsc_root", "Network security configuration.")
    n = split("base-config domain-config debug-overrides", specs, " ")
    for (i = 1; i <= n; i++) { t = specs[i]; delete groups; groups[0] = 0; lst("trust-anchors domain pin-set", kids); s_complex("c_" t, "", groups, 1, kids, s_la2("cleartextTrafficPermitted", "xs:string") s_la2("includeSubdomains", "xs:string"), 0, 0); s_element(t, "c_" t, "Network security config block.") }
    delete groups; groups[0] = 0; s_complex("c_domain", "", groups, 0, none, s_la2("includeSubdomains", "xs:string"), 0, 0); s_element("domain", "c_domain", "Domain name this configuration applies to.")
    delete groups; groups[0] = 0; lst("certificates", kids); s_complex("c_trust-anchors", "", groups, 1, kids, s_wildcard(), 0, 0); s_element("trust-anchors", "c_trust-anchors", "Trusted certificate sources.")
    delete groups; groups[0] = 0; s_complex("c_certificates", "", groups, 0, none, s_lar("src") s_la2("overridePins", "xs:string") s_la2("user", "xs:string"), 0, 0); s_element("certificates", "c_certificates", "Certificate source: @raw/\342\200\246 or \"system\".")
    delete groups; groups[0] = 0; lst("trust-anchors", kids); s_complex("c_pin-set", "", groups, 1, kids, s_la2("expiration", "xs:string"), 0, 0); s_element("pin-set", "c_pin-set", "Certificate pinning set.")
    n = split("searchable|Searchable configuration (android.app.SearchManager).|Searchable;appwidget-provider|AppWidget provider info.|AppWidgetProviderInfo;accessibility-service|Accessibility service configuration.|AccessibilityService;device-admin|Device admin receiver policies.|;sync-adapter|Sync adapter descriptor.|;account-authenticator|Account authenticator descriptor.|;preferences|Preference screen (deprecated framework preferences).|;paths|FileProvider paths.|;file-paths|FileProvider paths.|;apprestrictions|Application restrictions.|;locale-config|Per-app language preferences.|", specs, ";")
    for (i = 1; i <= n; i++) {
        split(specs[i], p, "|"); t = p[1]; docs = p[2]; stn = p[3]
        if (stn != "" && (stn in STYC)) { sa_new(sa); sa_add(sa, stn); ents_from_attrs(ents, sa); delete groups; groups[0] = 0; push(groups, s_g("x_" t, ents)); s_complex("c_" t, "", groups, 0, none, s_wildcard(), 0, 0) }
        else { delete groups; groups[0] = 0; s_complex("c_" t, "", groups, 0, none, s_wildcard(), 0, 1) }
        s_element(t, "c_" t, docs)
    }
    save("android-xml.xsd", s_render())
}

# ---- data loading + main
function load_attrs(f,   n, L, r, name, i) {
    n = read_lines(f, L)
    for (i = 1; i <= n; i++) { split(L[i], r, "\t"); name = r[1]; if (name in AFMT) continue; AFMT[name] = r[2]; ADOC[name] = r[3]; EC[name, "e"] = 0; EC[name, "f"] = 0; push(AORD, name) }
}
function load_enums(f, only_new,   n, L, r, k, i) {
    n = read_lines(f, L)
    for (i = 1; i <= n; i++) { split(L[i], r, "\t"); if (only_new && (r[1] in F1SET)) continue; k = r[2]; EC[r[1], k]++; EK[r[1], k, EC[r[1], k]] = r[3]; EV[r[1], k, EC[r[1], k]] = r[4] }
}
function load_sty(f,   n, L, r, i, skip) {
    n = read_lines(f, L); skip = 0
    for (i = 1; i <= n; i++) {
        split(L[i], r, "\t")
        if (r[2] ~ /^#/) { if (r[1] in STYC) skip = 1; else { skip = 0; STYC[r[1]] = 0; push(STYORDER, r[1]) } }
        else if (!skip) STYC[r[1]]++, STYA[r[1], STYC[r[1]]] = r[2]
    }
}
function load_classes(f,   n, L, r, i) { n = read_lines(f, L); for (i = 1; i <= n; i++) { split(L[i], r, "\t"); CSUPER[r[1]] = r[2]; CABS[r[1]] = r[3]; CDOC[r[1]] = r[4] } }
function load_const(f,   n, L, r, i) { n = read_lines(f, L); for (i = 1; i <= n; i++) { split(L[i], r, "\t"); KCOUNT[r[1]]++; KNAME[r[1], KCOUNT[r[1]]] = r[2]; KVAL[r[1], KCOUNT[r[1]]] = r[3]; KDOC[r[1], KCOUNT[r[1]]] = r[4] } }
function read_list(f, out,   n, L, t, i) { n = read_lines(f, L); for (i = 1; i <= n; i++) { t = L[i]; gsub(/^[ \t\n\r\f\013]+|[ \t\n\r\f\013]+$/, "", t); if (t != "" && substr(t, 1, 1) != "#") push(out, t) } }
function unique_sorted(out,   tmp, i) { delete tmp; for (i = 1; i <= out[0]; i++) tmp[out[i]] = 1; delete out; for (k in tmp) push(out, k); sort_list(out) }
function in_chain(ch, fqn,   i) { for (i = 1; i <= ch[0]; i++) if (ch[i] == fqn) return 1; return 0 }
BEGIN {
    init_lib(); load_entities(ENTFILE)
    ANDROID_NS = "http://schemas.android.com/apk/res/android"; OTHER_NS = "http://schemas.android.com/tools http://schemas.android.com/apk/res-auto http://schemas.android.com/build"
    NS_AAPT = "http://schemas.android.com/aapt"; NS_XLIFF = "urn:oasis:names:tc:xliff:document:1.2"
    ATORD[0] = 0; AGORD[0] = 0
    load_attrs(A1); for (k in AFMT) F1SET[k] = 1; load_enums(E1, 0)
    load_attrs(A2); load_enums(E2, 1)
    load_sty(S1); load_sty(S2)
    load_classes(CLASSEST)
    # widgets.txt: class chains (setdefault semantics)
    wn = read_lines(PLATFORM "/data/widgets.txt", WL)
    for (i = 1; i <= wn; i++) {
        if (WL[i] ~ /^[ \t]*$/) continue
        nf = split(WL[i], parts, /[ \t]+/); if (parts[1] !~ /^W/) continue
        parts[1] = substr(parts[1], 2)
        for (j = 1; j <= nf; j++) if (!(parts[j] in CSUPER)) { CSUPER[parts[j]] = (j < nf) ? parts[j + 1] : "java.lang.Object"; CABS[parts[j]] = 0; CDOC[parts[j]] = "" }
    }
    for (fqn in CSUPER) { if (!CABS[fqn] && last_seg(fqn) != "View") { chain(fqn, ch); if (in_chain(ch, "android.view.View")) push(tmpV, fqn) } }
    sort_list(tmpV); for (i = 1; i <= tmpV[0]; i++) { VIEWS[i] = tmpV[i]; chain(VIEWS[i], ch); if (in_chain(ch, "android.view.ViewGroup")) CONTAINERS[VIEWS[i]] = 1 }; VIEWS[0] = tmpV[0]
    for (i = 1; i <= STYORDER[0]; i++) if (endswith(STYORDER[i], "_Layout") || endswith(STYORDER[i], "_MarginLayout") || endswith(STYORDER[i], "_LayoutParams")) push(LPS, STYORDER[i])
    load_const(CONSTT)
    for (i = 1; i <= KCOUNT["Manifest"]; i++) if (startswith(KVAL["Manifest", i], "android.permission.")) { push(PVAL, KVAL["Manifest", i]); push(PDOC, KDOC["Manifest", i]) }
    for (i = 1; i <= KCOUNT["PackageManager"]; i++) if (startswith(KNAME["PackageManager", i], "FEATURE_")) { push(FVAL, KVAL["PackageManager", i]); push(FDOC, KDOC["PackageManager", i]) }
    read_list(PLATFORM "/data/activity_actions.txt", ACT); read_list(PLATFORM "/data/broadcast_actions.txt", ACT); read_list(PLATFORM "/data/service_actions.txt", ACT); unique_sorted(ACT)
    read_list(PLATFORM "/data/categories.txt", CAT); unique_sorted(CAT)
    print "Generating schemas into " OUT
    gen_layout()
    gen_manifest(); gen_values(); gen_drawable(); gen_anim(); gen_menu(); gen_xml()
    save("android-attrs.xsd", a_render())
    printf "views: %d (%d containers); attr groups: %d; simple types: %d; permissions: %d; actions: %d; categories: %d\n", VIEWS[0], length(CONTAINERS), AGORD[0], ATORD[0], PVAL[0], ACT[0], CAT[0]
}
XSD_EOF_GEN.AWK

# ----------------------------------------------------------------------------- 1. attrs.xml / attrs_manifest.xml
for i in 1 2; do
  f="$PLATFORM/data/res/values/attrs.xml"; [ "$i" = 2 ] && f="$PLATFORM/data/res/values/attrs_manifest.xml"
  awk -v ATTRT="$TMP/attrs$i.tsv" -v ENUMT="$TMP/enums$i.tsv" -v STYT="$TMP/sty$i.tsv" -v ENTFILE="$TMP/entities.txt" -f "$TMP/lib.awk" -f "$TMP/attrs.awk" "$f" || exit 1
done
# ----------------------------------------------------------------------------- 2. android-stubs-src.jar
mkdir -p "$TMP/stubs"
unzip -q -o "$PLATFORM/android-stubs-src.jar" 'android/*' -d "$TMP/stubs" >/dev/null 2>&1 || { echo "android-xsd-gen: cannot extract $PLATFORM/android-stubs-src.jar" >&2; exit 1; }
find "$TMP/stubs" -type f -name '*.java' | sort > "$TMP/jarlist.txt"
awk -v LISTFILE="$TMP/jarlist.txt" -v ROOTDIR="" -v CLASST="$TMP/classes.tsv" -v CONSTT="$TMP/const.tsv" -v ENTFILE="$TMP/entities.txt" -f "$TMP/lib.awk" -f "$TMP/stubs.awk" || exit 1
# ----------------------------------------------------------------------------- 3. schemas
awk -v OUT="$OUT" -v PLATFORM="$PLATFORM" -v ENTFILE="$TMP/entities.txt" -v A1="$TMP/attrs1.tsv" -v E1="$TMP/enums1.tsv" -v S1="$TMP/sty1.tsv" \
    -v A2="$TMP/attrs2.tsv" -v E2="$TMP/enums2.tsv" -v S2="$TMP/sty2.tsv" -v CLASSEST="$TMP/classes.tsv" -v CONSTT="$TMP/const.tsv" \
    -f "$TMP/lib.awk" -f "$TMP/gen.awk" || exit 1
echo "Android XML schemas generated in $OUT"
)

# ========================================================================================================== build (the plugin's call)
build_main() {
  [ $# -ge 2 ] || { usage >&2; exit 2; }
PROJECT_DIR=$(cd "$1" && pwd -P); TASK=$2; shift 2; GRADLE_EXTRA="$*"
# Pseudo-task "lsp": environment steps, then language servers only (ANDROID_LSP="java kotlin xml" installs/updates
# them, ANDROID_LSP_REMOVE=1 removes them; C/C++ is served by Acode's built-in clangd), then the project files — no Gradle
# build. After every successful build the last step refreshes the project files for the servers (compile_commands.json
# included). ANDROID_LSP_STAMP=<ts> makes the last step write a readiness marker (.gradle/lsp-prepared-<ts>).
TASK_DISPLAY="$TASK"; LSP_ONLY=0
case "$TASK" in
  lsp) LSP_ONLY=1; TASK_DISPLAY="language servers"; TASK="help" ;;
esac
ENV_DIR="${ANDROID_BUILD_ENV:-${HOME:-/root}/.android-build-env}"

NDK_NAME="android-ndk-r29"
NDK_REVISION="29.0.14206865"
NDK_URL="https://github.com/lzhiyong/termux-ndk/releases/download/android-ndk/android-ndk-r29-aarch64.tar.xz"
NDK_SHA256="02e10e4ddfe8deaeb0bd0cf29d04c981ed5bc8a5d6b560ebb9e7661f472d684b"
NDK_DEFAULT_ALIASES="29.0.14206865 28.2.13676358 28.1.13356709 27.2.12479018 27.0.12077973 26.3.11579264 26.1.10909125 25.1.8937393 23.1.7779620 21.4.7075529"
CMAKE_DEFAULT_VERSION="3.22.1"
SDK_REPO_XML="https://dl.google.com/android/repository/repository2-3.xml"
SDK_DL_BASE="https://dl.google.com/android/repository/"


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
info "Task: $TASK_DISPLAY${GRADLE_EXTRA:+ $GRADLE_EXTRA}   compileSdk=${COMPILE_SDK:-?}  Java: >=$MIN_JAVA (Gradle ${GRADLE_VERSION:-?} runs on Java <=$MAX_JAVA)${TOOLCHAIN_JAVA:+  toolchain=$TOOLCHAIN_JAVA}  NDK: $([ "$USES_NDK" = 1 ] && echo "yes (${NDK_VERSION:-AGP default}, $([ "$USES_CMAKE" = 1 ] && echo cmake || echo ndk-build))" || echo no)"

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
    rmq -rf "$NDK"; mkdir -p "$ENV_DIR/ndk"; tar -xJf "$DL/$NDK_NAME-aarch64.tar.xz" -C "$ENV_DIR/ndk" || die "Failed to extract NDK"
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

step "Gradle: $TASK_DISPLAY${GRADLE_EXTRA:+ $GRADLE_EXTRA}"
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
case "$TASK" in *clean*)
  # idle daemons of earlier runs keep files of the build dirs open and make clean fail to delete them: stop them first
  info "Stopping idle Gradle daemons"
  sh ./gradlew --stop >/dev/null 2>&1 || true ;;
esac
set -- $TASK
[ -n "$AAPT2_BIN" ] && set -- -Pandroid.aapt2FromMavenOverride="$AAPT2_BIN" -Pandroid.suppressUnsupportedOptionWarnings=android.aapt2FromMavenOverride "$@"
# Language servers: when the project files are refreshed after this build anyway, the classpath task runs inside the
# very same Gradle invocation and appends the paths to .gradle/lsp-classpath.gradled (no second Gradle run).
# Only the Java/Kotlin servers need the classpath: xml-only and all-off builds skip the task.
LSP_SEL="${ANDROID_LSP:-}"; LCP_FROM_BUILD=0; LCP_INIT=""
if [ "$LSP_ONLY" = 0 ] && [ -z "${ANDROID_LSP_REMOVE:-}" ] && { lang_wanted java || lang_wanted kotlin; } && { [ -n "$LSP_SEL" ] || lsp_enabled; }; then   # wanted (installed or to be installed after this build)
  mkdir -p "$PROJECT_DIR/.gradle"; rmq -f "$PROJECT_DIR/.gradle/lsp-classpath.gradled"
  LCP_INIT=$(mktemp "${TMPDIR:-/tmp}/classpath-init.XXXXXX") && printf '%s\n' "$CLASSPATH_INIT" > "$LCP_INIT"
  set -- "$@" -I "$LCP_INIT" "-PlspClasspathFile=$PROJECT_DIR/.gradle/lsp-classpath.gradled" printLspClasspath
  LCP_FROM_BUILD=1
fi
set -- "$@" --console=plain
[ -n "$GRADLE_EXTRA" ] && set -- "$@" $GRADLE_EXTRA
printf '%s\n' "JAVA_HOME=$JAVA_HOME" "ANDROID_HOME=$ANDROID_HOME"
[ "$LSP_ONLY" = 0 ] && printf '%s\n' "command: sh ./gradlew $*"
RC=0
if [ "$LSP_ONLY" = 1 ]; then ok "skipped (language servers only)"; else sh ./gradlew "$@" || RC=$?; fi
[ -n "$LCP_INIT" ] && rmq -f "$LCP_INIT"
patch_build_tools
if [ "$RC" -eq 0 ] && [ "$LSP_ONLY" = 0 ]; then
  mkdir -p "$PROJECT_DIR/.gradle"
  TF="$PROJECT_DIR/.gradle/gradle-android-builder.tasks"
  if sh ./gradlew tasks --all --console=plain -q 2>/dev/null | grep -E '^[A-Za-z:][A-Za-z0-9:_-]* - ' > "$TF.tmp" && [ -s "$TF.tmp" ]; then mv -f "$TF.tmp" "$TF"; else rmq -f "$TF.tmp"; fi
fi
if [ "$RC" -ne 0 ]; then
  die "Build failed (exit code $RC). Daemon logs: $GUH/daemon/*/daemon-*.out.log"
fi
if [ -n "$STALE_SDK_DIRS" ]; then
  info "Removing duplicate SDK platform directories in the background"
  for d in $STALE_SDK_DIRS; do nohup busybox rm -rf "$d" >/dev/null 2>&1 & done
fi

step "Language servers"
if [ -n "${ANDROID_LSP_REMOVE:-}" ]; then
  lsp_install -r $LSP_SEL || warn "Failed to remove the language servers"
  info "Done"; exit 0
fi
# ANDROID_LSP lists the servers enabled in the plugin settings: every build installs the missing ones (idempotent, quick when present)
if [ -n "$LSP_SEL" ]; then lsp_install $LSP_SEL || warn "Language server installation failed — see the messages above"; fi
# The project files are refreshed after every build (they reference build outputs: R.jar, classes.jar, kotlin-classes);
# lsp_enabled() = servers installed and the plugin has not switched every language off.
if lsp_enabled; then
  lsp_project all "$PROJECT_DIR" || warn "Language server project files were not updated"
elif [ -z "$LSP_SEL" ] && [ -n "${ANDROID_LSP+x}" ]; then   # every language switched off in the plugin settings
  ok "all language servers are switched off — only compile_commands.json for Acode's clangd"
  lsp_project cxx "$PROJECT_DIR" || warn "compile_commands.json was not generated"
fi
if [ ! -d "$ENV_DIR/lsp/bin" ] || { [ ! -x "$ENV_DIR/lsp/bin/jdtls" ] && [ ! -x "$ENV_DIR/lsp/bin/kotlin-language-server" ] && [ ! -x "$ENV_DIR/lsp/bin/lemminx" ]; }; then
  ok "not installed (enable a language in the plugin settings)"
fi
info "Done"
}

case "${1:-}" in
  lsp-install) shift; lsp_install "$@" ;;
  lsp-project) shift; lsp_project "$@" ;;
  xsd-gen) shift; xsd_gen "$@" ;;
  -h|--help|help) usage ;;
  *) build_main "$@" ;;
esac
