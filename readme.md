<div align="center">

**English** · [Русский](https://github.com/rezvorck/gradle-android-builder/blob/v1.1.1/readme.ru.md)

<p>
  Build Gradle-based Android projects (APK, AAB, AAR) in the Acode terminal (Alpine Linux).<br/>
  <b>Java</b> · <b>Kotlin</b> · <b>C/C++ via NDK</b> · product flavors · composite builds
</p>

<p>
  <img src="https://img.shields.io/badge/version-1.1.1-3DDC84?style=for-the-badge&logo=semver" alt="Version 1.1.1" />
  <img src="https://img.shields.io/badge/license-MIT-3B82F6?style=for-the-badge&logo=open-source-initiative" alt="License: MIT" />
  <img src="https://img.shields.io/badge/Acode-963%2B-7C3AED?style=for-the-badge&logo=android" alt="Acode 963+" />
  <img src="https://img.shields.io/badge/platform-Alpine%20Linux%20aarch64-0EA5E9?style=for-the-badge&logo=linux" alt="Platform: Alpine Linux aarch64" />
  <img src="https://img.shields.io/badge/price-free-22C55E?style=for-the-badge" alt="Price: free" />
  <a href="https://t.me/rezvorck"><img src="https://img.shields.io/badge/Telegram-%40rezvorck-26A5E4?style=for-the-badge&logo=telegram" alt="Telegram: @rezvorck" /></a>
</p>

</div>

## ✨ Features

- **Build button** in the editor header for any open Gradle project: Release / Debug / Clean, every variant as APK or AAB, any module, lint, tests, any custom task; <kbd>Ctrl</kbd>/<kbd>Cmd</kbd>+<kbd>Shift</kbd>+<kbd>B</kbd>
- **New project** — a minimal Java (Groovy DSL) or Kotlin (Kotlin DSL) app in the open folder: latest AGP, Gradle and SDK, minSdk 26
- **Auto-detection** of modules, flavors, `compileSdk`, `ndkVersion`, `jvmToolchain`; after each build the menu learns every task from `gradle tasks`
- **Self-bootstrapping** — installs only what is missing into `~/.android-build-env`: apk packages, JDK, SDK platform, native ARM64 build‑tools, NDK r29, CMake
- **Language servers** — Java (Eclipse JDT LS), Kotlin (kotlin-language-server), XML (LemMinX with Android schemas generated from the SDK): completion with auto‑import, diagnostics, hover, quick fixes; C/C++ is served by Acode's built‑in clangd — the build generates `compile_commands.json` for it

## 🚀 Usage

Tap 🤖 in the header or press <kbd>Ctrl</kbd>/<kbd>Cmd</kbd>+<kbd>Shift</kbd>+<kbd>B</kbd>:

| Menu | Gradle task |
|---|---|
| **Build Debug** / **Build Release** | `assembleDebug` / `assembleRelease` — APK, all modules |
| **Build variants…** | every flavor × build type as APK or AAB |
| **Module…** | one module with its variants and tasks (`:core:app:assembleDebug`) |
| **Clean** · **More…** | `clean`; lint, unit tests, `build`, other project tasks, any custom task |

Plugin settings: *New project*, the language server switches (Java / Kotlin / XML), *Stop language servers during builds*, *Restart language servers*, extra `gradlew` arguments (e.g. `--no-daemon --stacktrace`), the environment directory (`ANDROID_BUILD_ENV`, default `~/.android-build-env`).

## 📦 What gets installed

Only what is missing; everything lives in `~/.android-build-env`.

| Component | Source |
|---|---|
| Alpine packages `curl unzip tar xz`; for native code `bash make cmake ninja` | apk |
| JDK matching `sourceCompatibility`, the Gradle version and `jvmToolchain` | system or apk |
| Android SDK: licenses, `compileSdk` platform (build‑tools are fetched by AGP) | dl.google.com |
| Native `aapt2 aidl aapt zipalign dexdump split‑select` for arm64 | Lzhiyong, fallback AndroidIDE‑Dev |
| NDK r29 for aarch64, `cmake`/`ninja` SDK wrappers — native code only | termux‑ndk, apk |
| Language servers (~160 MB) — the languages enabled in the settings | upstream releases, checksum‑verified |

## 🧠 Language servers

Registered in Acode under *Settings → Language servers → Plugin servers*; the languages are switched in the plugin settings (all on by default). A switched‑on server is installed at once (or by the next build) and registered, a switched‑off one is unregistered. One instance per language serves all open folders; an idle instance ends 5 minutes after its last file is closed. Every successful build installs the switched‑on servers if missing and refreshes the project files of the switched‑on languages (`.project`/`.classpath`, `kls-classpath.sh`; `compile_commands.json` for clangd is written regardless); the running servers reload them in place.

| Server | What you get |
|---|---|
| **Java** — Eclipse JDT LS | completion with auto‑import of Android API, dependencies and `R`; diagnostics; quick fixes (*Import…*, *Add unimplemented methods*, *Create class…*); Javadoc on hover |
| **Kotlin** — kotlin-language-server | completion with auto‑import, diagnostics, quick fixes (*Import…*, *Implement abstract members*) |
| **XML** — LemMinX + Android XSD | elements, attributes and allowed values for layouts, manifest, values, drawables, menus, animations; validation with the SDK documentation on hover |

Known limits: kotlin-language-server caps its completion list at 75 fuzzy matches, so for a short prefix the import suggestion may be missing — the quick fix on the unresolved name works; the XML server accepts flag values and permission/action names but does not suggest them.

## ✅ Requirements

- Acode **963+** with the built‑in terminal (Alpine Linux aarch64); projects opened from a terminal‑visible folder (`~/…`), not through the system file picker
- Kotlin syntax for `.kt` and `build.gradle.kts` comes from the *Additional Language Modes* plugin (Acode 1.13.8 moved it out of the core) — it is installed together with this plugin
- Network for the first builds: services.gradle.org, dl.google.com, repo.maven.apache.org, plugins.gradle.org, github.com. If the project's `gradle.properties` pins `systemProp.https.protocols=TLSv1,TLSv1.1,TLSv1.2`, dl.google.com may be unreachable on networks that answer TLS 1.3 only — add `-Dhttps.protocols=TLSv1.2,TLSv1.3` to the plugin's *gradlew arguments*
- RAM 6 GB minimum, 16 GB recommended; ~4 GB free for the environment plus Gradle caches; the first build takes 10–30 minutes depending on the network, the next ones 1–3 minutes
- Large projects (100+ modules): Gradle and Kotlin daemons take the heaps the project's `gradle.properties` declares — with 16 GB keep each at 4 GB or less; the plugin stops the language servers while a build runs, and if Acode is still killed by the system add `-Dorg.gradle.workers.max=2` to the plugin's *gradlew arguments*

## 🙏 Acknowledgements

- [Acode](https://acode.app) · [plugin documentation](https://github.com/Acode-Foundation/acode-plugin-docs) · [plugin template](https://github.com/Acode-Foundation/acode-plugin)
- [Android Code Studio](https://github.com/AndroidCSOfficial/android-code-studio) — the on-device, no-emulation build approach this plugin follows
- [Lzhiyong](https://github.com/Lzhiyong) — [termux-ndk](https://github.com/Lzhiyong/termux-ndk), [android-sdk-tools](https://github.com/Lzhiyong/android-sdk-tools) · [AndroidIDE-Dev](https://github.com/AndroidIDE-Dev) — [platform-tools](https://github.com/AndroidIDE-Dev/platform-tools)

## 💬 Contact

Questions, bugs and feature requests — Telegram [@rezvorck](https://t.me/rezvorck).

## 📄 License

[MIT](https://opensource.org/license/mit) © rezvorck
