<div align="center">

**English** · [Русский](https://github.com/rezvorck/gradle-android-builder/blob/main/readme.ru.md)

<p>
  Build multi-module Android Studio projects (APK, AAB, AAR) natively inside Acode Alpine terminal.<br/>
  <b>Java</b> · <b>Kotlin</b> · <b>C/C++ via NDK</b> · product flavors · composite builds
</p>

<p>
  <img src="https://img.shields.io/badge/version-1.0.2-3DDC84?style=for-the-badge&logo=semver" alt="Version 1.0.2" />
  <img src="https://img.shields.io/badge/license-MIT-3B82F6?style=for-the-badge&logo=open-source-initiative" alt="License: MIT" />
  <img src="https://img.shields.io/badge/Acode-963%2B-7C3AED?style=for-the-badge&logo=android" alt="Acode 963+" />
  <img src="https://img.shields.io/badge/platform-Alpine%20Linux%20aarch64-0EA5E9?style=for-the-badge&logo=linux" alt="Platform: Alpine Linux aarch64" />
  <img src="https://img.shields.io/badge/price-free-22C55E?style=for-the-badge" alt="Price: free" />
  <a href="https://t.me/rezvorck"><img src="https://img.shields.io/badge/Telegram-%40rezvorck-26A5E4?style=for-the-badge&logo=telegram" alt="Telegram: @rezvorck" /></a>
</p>

<img src="https://readme-typing-svg.demolab.com/?font=Fira%20Code&size=22&duration=3000&pause=800&color=3DDC84&center=true&vCenter=true&width=560&height=45&lines=%24+./gradlew+assembleDebug;%24+./gradlew+assembleRelease;%24+./gradlew+bundleRelease" alt="terminal: ./gradlew assembleDebug" />

<p>
  <a href="#usage">Usage</a> · <a href="#whats-installed">What gets installed</a> · <a href="#requirements">Requirements</a> · <a href="#acknowledgements">Acknowledgements</a>
</p>

</div>

## ✨ Features

- **Build button** in the editor header whenever a Gradle project folder is open
- **New project** — create a minimal Java (Groovy DSL) or Kotlin (Kotlin DSL) project (latest AGP / Gradle / SDK, minSdk 26, no libraries) in the open folder from the plugin settings
- **Build menu** — Release / Debug / Clean, all build variants (APK or AAB), any module, lint, tests or any custom task
- **Auto-discovery** of modules, flavors, `compileSdk`, `ndkVersion`, `jvmToolchain` from `settings.gradle(.kts)` and every `build.gradle(.kts)`
- **Self-bootstrapping** — installs only what's missing: apk packages, JDK, SDK platform, native ARM64 build-tools, NDK, CMake
- **Task cache** — after each successful build the menu learns every variant and module task from `gradle tasks --all`
- **Command palette** — <kbd>Ctrl</kbd>/<kbd>Cmd</kbd>+<kbd>Shift</kbd>+<kbd>B</kbd>, Build Debug, Build Release, Clean

<img src="https://skillicons.dev/icons?i=android,java,kotlin,gradle,cmake,c,cpp&theme=dark" alt="Android, Java, Kotlin, Gradle, CMake, C, C++" />

<a name="usage"></a>

## 🚀 Usage

Tap 🤖 or press <kbd>Ctrl</kbd>/<kbd>Cmd</kbd>+<kbd>Shift</kbd>+<kbd>B</kbd>:

| Menu | Gradle task |
|---|---|
| **Build Debug** / **Build Release** | `assembleDebug` / `assembleRelease` — APK, all modules |
| **Clean** | `clean` |
| **Build variants…** | every flavor × build type as APK or AAB: `assembleFreeDebug`, `bundleProRelease`, `bundleRelease`… |
| **Module…** | one module only: `:core:app:assembleDebug`, its variants and tasks |
| **More…** | lint, unit tests, `build`, other project tasks, any custom Gradle task |

Plugin settings: *New project*, extra `gradlew` arguments (e.g. `--no-daemon --stacktrace`) and the environment directory (`ANDROID_BUILD_ENV`, default `~/.android-build-env`).

<a name="whats-installed"></a>

## 📦 What gets installed

Only what is missing; versions are the latest available. Everything is stored in `~/.android-build-env`.

| Component | Source |
|---|---|
| Alpine packages: `curl`, `unzip`, `tar`, `xz`; for native code `bash`, `make`, `cmake`, `ninja` | apk |
| JDK matching `sourceCompatibility`, the Gradle version and `jvmToolchain` | system or apk |
| Android SDK: licenses, `compileSdk` platform (build-tools are downloaded by AGP) | dl.google.com |
| Native `aapt2`, `aidl`, `aapt`, `zipalign`, `dexdump`, `split-select` for arm64 | Lzhiyong, fallback AndroidIDE-Dev |
| NDK r29 for aarch64 — native code only | termux-ndk |
| `cmake` / `ninja` SDK wrappers — CMake only | apk |

<a name="requirements"></a>

## ✅ Requirements

- Acode **963+** with the built-in terminal (Alpine Linux, aarch64)
- Network for the first builds: services.gradle.org, dl.google.com, repo.maven.apache.org, plugins.gradle.org, github.com

<a name="acknowledgements"></a>

## 🙏 Acknowledgements

- [Acode](https://acode.app) · [plugin documentation](https://github.com/Acode-Foundation/acode-plugin-docs) · [plugin template](https://github.com/Acode-Foundation/acode-plugin)
- [Android Code Studio](https://github.com/AndroidCSOfficial/android-code-studio) — the on-device, no-emulation build approach this plugin follows
- [Lzhiyong](https://github.com/Lzhiyong) — [termux-ndk](https://github.com/lzhiyong/termux-ndk), [android-sdk-tools](https://github.com/Lzhiyong/android-sdk-tools) · [AndroidIDE-Dev](https://github.com/AndroidIDE-Dev) — [platform-tools](https://github.com/AndroidIDE-Dev/platform-tools)

## 💬 Contact

Questions, bugs and feature requests — Telegram [@rezvorck](https://t.me/rezvorck).

## 📄 License

[MIT](https://opensource.org/license/mit) © rezvorck
