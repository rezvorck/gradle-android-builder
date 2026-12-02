<div align="center">

[English](https://github.com/rezvorck/gradle-android-builder/blob/main/readme.md) · **Русский**

<p>
  Сборка multi-module проектов Android Studio (APK, AAB, AAR) нативно в Alpine-терминале Acode.<br/>
  <b>Java</b> · <b>Kotlin</b> · <b>C/C++ через NDK</b> · product flavors · composite builds
</p>

<p>
  <img src="https://img.shields.io/badge/version-1.0.2-3DDC84?style=for-the-badge&logo=semver" alt="Версия 1.0.2" />
  <img src="https://img.shields.io/badge/license-MIT-3B82F6?style=for-the-badge&logo=open-source-initiative" alt="Лицензия: MIT" />
  <img src="https://img.shields.io/badge/Acode-963%2B-7C3AED?style=for-the-badge&logo=android" alt="Acode 963+" />
  <img src="https://img.shields.io/badge/platform-Alpine%20Linux%20aarch64-0EA5E9?style=for-the-badge&logo=linux" alt="Платформа: Alpine Linux aarch64" />
  <img src="https://img.shields.io/badge/price-free-22C55E?style=for-the-badge" alt="Цена: бесплатно" />
  <a href="https://t.me/rezvorck"><img src="https://img.shields.io/badge/Telegram-%40rezvorck-26A5E4?style=for-the-badge&logo=telegram" alt="Telegram: @rezvorck" /></a>
</p>

<img src="https://readme-typing-svg.demolab.com/?font=Fira%20Code&size=22&duration=3000&pause=800&color=3DDC84&center=true&vCenter=true&width=560&height=45&lines=%24+./gradlew+assembleDebug;%24+./gradlew+assembleRelease;%24+./gradlew+bundleRelease" alt="терминал: ./gradlew assembleDebug" />

<p>
  <a href="#usage">Использование</a> · <a href="#whats-installed">Что устанавливается</a> · <a href="#requirements">Требования</a> · <a href="#acknowledgements">Благодарности</a>
</p>

</div>

## ✨ Возможности

- **Кнопка сборки** в шапке редактора — появляется всякий раз, когда открыта папка с Gradle-проектом
- **Новый проект** — создать минимальный проект на Java (Groovy DSL) или Kotlin (Kotlin DSL) (свежие AGP / Gradle / SDK, minSdk 26, без библиотек) в открытой папке прямо из настроек плагина
- **Меню сборки** — Release / Debug / Clean, все build-варианты (APK или AAB), любой модуль, lint, тесты или произвольная задача
- **Автоопределение** модулей, flavors, `compileSdk`, `ndkVersion`, `jvmToolchain` из `settings.gradle(.kts)` и каждого `build.gradle(.kts)`
- **Самонастройка окружения** — устанавливается только недостающее: apk-пакеты, JDK, платформа SDK, нативные build-tools для ARM64, NDK, CMake
- **Кэш задач** — после каждой успешной сборки меню узнаёт все варианты и задачи модулей из `gradle tasks --all`
- **Палитра команд** — <kbd>Ctrl</kbd>/<kbd>Cmd</kbd>+<kbd>Shift</kbd>+<kbd>B</kbd>, Build Debug, Build Release, Clean

<img src="https://skillicons.dev/icons?i=android,java,kotlin,gradle,cmake,c,cpp&theme=dark" alt="Android, Java, Kotlin, Gradle, CMake, C, C++" />

<a name="usage"></a>

## 🚀 Использование

Нажмите 🤖 или <kbd>Ctrl</kbd>/<kbd>Cmd</kbd>+<kbd>Shift</kbd>+<kbd>B</kbd>:

| Меню | Задача Gradle |
|---|---|
| **Build Debug** / **Build Release** | `assembleDebug` / `assembleRelease` — APK, все модули |
| **Clean** | `clean` |
| **Build variants…** | каждая комбинация flavor × build type в виде APK или AAB: `assembleFreeDebug`, `bundleProRelease`, `bundleRelease`… |
| **Module…** | только один модуль: `:core:app:assembleDebug`, его варианты и задачи |
| **More…** | lint, unit-тесты, `build`, другие задачи проекта, любая своя задача Gradle |

Настройки плагина: *New project*, дополнительные аргументы `gradlew` (например, `--no-daemon --stacktrace`) и каталог окружения (`ANDROID_BUILD_ENV`, по умолчанию `~/.android-build-env`).

<a name="whats-installed"></a>

## 📦 Что устанавливается

Только недостающее; версии — последние доступные. Всё хранится в `~/.android-build-env`.

| Компонент | Источник |
|---|---|
| Пакеты Alpine: `curl`, `unzip`, `tar`, `xz`; для нативного кода `bash`, `make`, `cmake`, `ninja` | apk |
| JDK, соответствующий `sourceCompatibility`, версии Gradle и `jvmToolchain` | система или apk |
| Android SDK: лицензии, платформа `compileSdk` (build-tools скачивает AGP) | dl.google.com |
| Нативные `aapt2`, `aidl`, `aapt`, `zipalign`, `dexdump`, `split-select` для arm64 | Lzhiyong, запасной источник — AndroidIDE-Dev |
| NDK r29 для aarch64 — только для нативного кода | termux-ndk |
| Обёртки `cmake` / `ninja` в SDK — только для CMake | apk |

<a name="requirements"></a>

## ✅ Требования

- Acode **963+** со встроенным терминалом (Alpine Linux, aarch64)
- Сеть для первых сборок: services.gradle.org, dl.google.com, repo.maven.apache.org, plugins.gradle.org, github.com

<a name="acknowledgements"></a>

## 🙏 Благодарности

- [Acode](https://acode.app) · [документация плагинов](https://github.com/Acode-Foundation/acode-plugin-docs) · [шаблон плагина](https://github.com/Acode-Foundation/acode-plugin)
- [Android Code Studio](https://github.com/AndroidCSOfficial/android-code-studio) — подход «сборка на устройстве без эмуляции», которому следует плагин
- [Lzhiyong](https://github.com/Lzhiyong) — [termux-ndk](https://github.com/lzhiyong/termux-ndk), [android-sdk-tools](https://github.com/Lzhiyong/android-sdk-tools) · [AndroidIDE-Dev](https://github.com/AndroidIDE-Dev) — [platform-tools](https://github.com/AndroidIDE-Dev/platform-tools)

## 💬 Контакты

Вопросы, баги и пожелания — Telegram [@rezvorck](https://t.me/rezvorck).

## 📄 Лицензия

[MIT](https://opensource.org/license/mit) © rezvorck
