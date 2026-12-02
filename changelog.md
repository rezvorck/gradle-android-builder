# 📝 Changelog

All notable changes to **Gradle Android Builder** are documented in this file.
The format is based on [Keep a Changelog](https://keepachangelog.com/en/1.1.0/) and the project follows [Semantic Versioning](https://semver.org/spec/v2.0.0.html).

## 1.0.2 · 2026-12-02

### ✨ Added

- 🔗 **Repository** — link to the source code in the plugin manifest.
- 🌐 **Russian README** — `readme.ru.md` with a language switch at the top of both READMEs; the header image was removed.

## 1.0.1 · 2026-12-02

### 🐛 Fixed

- 📋 **Task cache / More…** — tasks with a variant suffix (`assembleDebug`, `bundleRelease`, `lintDebug`, `testDebugUnitTest`, `installDebug`…) are saved to the task cache again; the verb pattern required a word boundary right after the verb, so only bare tasks like `build` or `clean` were learned.
- 📋 **More…** — the standard `check` task is no longer hidden by the internal-task filter; `tasks`, `projects` and `version` are not listed as build tasks anymore.
- 🧠 **JDK selection** — when `jvmToolchain` is newer than the Java version the project's Gradle can run on, it no longer becomes the JDK that starts Gradle (it is still installed and detected for compilation).

## 1.0.0 — Initial stable release · 2026-12-02

> [!NOTE]
> 🎉 First public build of the plugin. Build real Gradle-based Android apps on-device, right inside the Acode terminal — nothing is emulated.

### ✨ Added

- 🤖 **Build button** in the editor header — appears whenever the open folder (or the active file's folder) contains `gradlew` and `settings.gradle` / `build.gradle`.
- 📋 **Build menu**
  - **Build Release** — `assembleRelease`, all modules
  - **Build Debug** — `assembleDebug`, all modules
  - **Clean** — `clean`
  - **Build variants…** — every flavor × build type as APK or AAB (`assembleFreeDebug`, `bundleProRelease`, `bundleRelease`…)
  - **Module…** — build a single module (`:core:app:assembleDebug`) with its own variants and tasks
  - **More…** — lint, unit tests, `build`, other project tasks, any custom Gradle task
  - Each Gradle task is listed only once across the menu
- 🆕 **New project** — *Plugin settings → New project*: enter a project name and package name, and a minimal Java (Groovy DSL) or Kotlin (Kotlin DSL) project (AGP 9.4, Gradle 9.9.1, API 37, minSdk 26, Java 17, built-in Kotlin, no libraries) is created in the open folder
- 🧠 **Task cache** — `gradle tasks --all` is saved to `<project>/.gradle/gradle-android-builder.tasks` after every successful build and feeds the variants, module and *More…* menus.
- 🔍 **Project discovery** — modules from `include(...)` in `settings.gradle(.kts)`, flavors and build types from `build.gradle(.kts)`; `compileSdk`, `ndkVersion`, `sourceCompatibility`, `jvmToolchain` and `externalNativeBuild` are detected across all modules.
- ⌨️ **Command palette** — *Gradle Android Builder: build menu* (<kbd>Ctrl</kbd>/<kbd>Cmd</kbd> + <kbd>Shift</kbd> + <kbd>B</kbd>), *Build Debug*, *Build Release*, *Clean*.
- ⚙️ **Plugin settings** — *New project*, extra `gradlew` arguments and a custom environment directory (`ANDROID_BUILD_ENV`).
- 🧰 **Environment bootstrap** (`android-env.sh`) — runs before `./gradlew` and installs only what is missing
  - Alpine packages: `curl`, `unzip`, `tar`, `xz`; for native code also `bash`, `make`, `cmake`, `ninja`
  - JDK: version chosen from the project's `sourceCompatibility`, the Gradle/Java compatibility table and `jvmToolchain`; installed from apk or reused from the system
  - Android SDK: licenses and the `compileSdk` platform, with alias directories for API 37+ minor versions
  - Native ARM64 build-tools: `aapt2`, `aidl`, `aapt`, `zipalign`, `dexdump`, `split-select` (Lzhiyong, fallback AndroidIDE-Dev) with a self-test; x86_64 binaries downloaded by AGP into SDK build-tools are patched
  - NDK r29 for aarch64, with the version aliases AGP 7.x–8.x expects
  - CMake / Ninja wrappers in the SDK when the project uses CMake
