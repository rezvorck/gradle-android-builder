<div align="center">

[English](https://github.com/rezvorck/gradle-android-builder/blob/v1.1.1/readme.md) · **Русский**

<p>
  Сборка Gradle-проектов Android (APK, AAB, AAR) в терминале Acode (Alpine Linux).<br/>
  <b>Java</b> · <b>Kotlin</b> · <b>C/C++ через NDK</b> · product flavors · composite builds
</p>

<p>
  <img src="https://img.shields.io/badge/version-1.1.1-3DDC84?style=for-the-badge&logo=semver" alt="Версия 1.1.1" />
  <img src="https://img.shields.io/badge/license-MIT-3B82F6?style=for-the-badge&logo=open-source-initiative" alt="Лицензия: MIT" />
  <img src="https://img.shields.io/badge/Acode-963%2B-7C3AED?style=for-the-badge&logo=android" alt="Acode 963+" />
  <img src="https://img.shields.io/badge/platform-Alpine%20Linux%20aarch64-0EA5E9?style=for-the-badge&logo=linux" alt="Платформа: Alpine Linux aarch64" />
  <img src="https://img.shields.io/badge/price-free-22C55E?style=for-the-badge" alt="Цена: бесплатно" />
  <a href="https://t.me/rezvorck"><img src="https://img.shields.io/badge/Telegram-%40rezvorck-26A5E4?style=for-the-badge&logo=telegram" alt="Telegram: @rezvorck" /></a>
</p>

</div>

## ✨ Возможности

- **Кнопка сборки** в шапке редактора для любого открытого Gradle‑проекта: Release / Debug / Clean, все варианты (APK или AAB), любой модуль, lint, тесты, любая своя задача; <kbd>Ctrl</kbd>/<kbd>Cmd</kbd>+<kbd>Shift</kbd>+<kbd>B</kbd>
- **Новый проект** — минимальное приложение на Java (Groovy DSL) или Kotlin (Kotlin DSL) в открытой папке: свежие AGP, Gradle и SDK, minSdk 26
- **Автоопределение** модулей, flavors, `compileSdk`, `ndkVersion`, `jvmToolchain`; после каждой сборки меню учит все задачи из `gradle tasks`
- **Самонастройка** — ставит только недостающее в `~/.android-build-env`: apk‑пакеты, JDK, платформу SDK, нативные build‑tools для ARM64, NDK r29, CMake
- **Языковые серверы** — Java (Eclipse JDT LS), Kotlin (kotlin-language-server), XML (LemMinX со схемами Android, сгенерированными из SDK): дополнение с автоимпортом, диагностика, hover, quick fixes; C/C++ обслуживает встроенный clangd из Acode — сборка готовит для него `compile_commands.json`

## 🚀 Использование

Кнопка 🤖 в шапке или <kbd>Ctrl</kbd>/<kbd>Cmd</kbd>+<kbd>Shift</kbd>+<kbd>B</kbd>:

| Меню | Задача Gradle |
|---|---|
| **Build Debug** / **Build Release** | `assembleDebug` / `assembleRelease` — APK, все модули |
| **Build variants…** | каждый flavor × build type в виде APK или AAB |
| **Module…** | один модуль с его вариантами и задачами (`:core:app:assembleDebug`) |
| **Clean** · **More…** | `clean`; lint, unit‑тесты, `build`, другие задачи проекта, любая своя задача |

Настройки плагина: *New project*, переключатели языковых серверов (Java / Kotlin / XML), *Stop language servers during builds*, под ними *Restart language servers*, дополнительные аргументы `gradlew` (например `--no-daemon --stacktrace`), каталог окружения (`ANDROID_BUILD_ENV`, по умолчанию `~/.android-build-env`).

## 📦 Что устанавливается

Только недостающее; всё лежит в `~/.android-build-env`.

| Компонент | Источник |
|---|---|
| apk‑пакеты `curl unzip tar xz`; для нативного кода `bash make cmake ninja` | apk |
| JDK под `sourceCompatibility`, версию Gradle и `jvmToolchain` | система или apk |
| Android SDK: лицензии, платформа `compileSdk` (build‑tools скачивает AGP) | dl.google.com |
| Нативные `aapt2 aidl aapt zipalign dexdump split‑select` для arm64 | Lzhiyong, запасной AndroidIDE‑Dev |
| NDK r29 для aarch64, обёртки `cmake`/`ninja` в SDK — только для нативного кода | termux‑ndk, apk |
| Языковые серверы (~160 МБ) — языки, включённые в настройках | upstream‑релизы с проверкой контрольных сумм |

## 🧠 Языковые серверы

Регистрируются в Acode (*Settings → Language servers → Plugin servers*); языки переключаются в настройках плагина (по умолчанию все). Включение ставит сервер (сразу или при следующей сборке) и регистрирует его, выключение разрегистрирует. Один экземпляр на язык обслуживает все открытые папки; экземпляр завершается сам через 5 минут после закрытия последнего его файла. После каждой успешной сборки недостающие серверы ставятся, файлы проекта включённых языков (`.project`/`.classpath`, `kls-classpath.sh`; `compile_commands.json` для clangd — всегда) обновляются, и работающие серверы перечитывают их на месте.

| Сервер | Что даёт |
|---|---|
| **Java** — Eclipse JDT LS | дополнение с автоимпортом Android API, зависимостей и `R`; диагностика; quick fixes (*Import…*, *Add unimplemented methods*, *Create class…*); Javadoc в hover |
| **Kotlin** — kotlin-language-server | дополнение с автоимпортом, диагностика, quick fixes (*Import…*, *Implement abstract members*) |
| **XML** — LemMinX + XSD Android | элементы, атрибуты и допустимые значения для layout, манифеста, values, drawable, menu, anim; валидация с документацией SDK в hover |

Известные ограничения: kotlin-language-server обрезает список дополнения до 75 нечётких совпадений, поэтому для короткого префикса вариант с импортом может отсутствовать — quick fix на неразрешённом имени работает всегда; XML‑сервер принимает flag‑значения и имена permission/action, но не подсказывает их.

## ✅ Требования

- Acode **963+** со встроенным терминалом (Alpine Linux aarch64); проекты открыты из папки, видимой терминалу (`~/…`), а не через системный пикер
- Подсветка Kotlin для `.kt` и `build.gradle.kts` идёт из плагина *Additional Language Modes* (с Acode 1.13.8 его больше нет в ядре) — он ставится вместе с этим плагином
- Сеть для первых сборок: services.gradle.org, dl.google.com, repo.maven.apache.org, plugins.gradle.org, github.com. Если в `gradle.properties` проекта прописано `systemProp.https.protocols=TLSv1,TLSv1.1,TLSv1.2`, dl.google.com может быть недоступен в сетях, отвечающих только на TLS 1.3, — добавьте `-Dhttps.protocols=TLSv1.2,TLSv1.3` в аргументы `gradlew` плагина
- RAM от 6 ГБ, рекомендуется 16 ГБ; ~4 ГБ свободно для окружения плюс кэши Gradle; первая сборка занимает 10–30 минут в зависимости от сети, следующие — 1–3 минуты
- Большие проекты (100+ модулей): демоны Gradle и Kotlin берут heap, прописанный в `gradle.properties` проекта — при 16 ГБ держите каждый в пределах 4 ГБ; на время сборки плагин останавливает языковые серверы, а если Acode всё же убивается системой, добавьте `-Dorg.gradle.workers.max=2` в аргументы `gradlew` плагина

## 🙏 Благодарности

- [Acode](https://acode.app) · [документация плагинов](https://github.com/Acode-Foundation/acode-plugin-docs) · [шаблон плагина](https://github.com/Acode-Foundation/acode-plugin)
- [Android Code Studio](https://github.com/AndroidCSOfficial/android-code-studio) — подход «сборка на устройстве без эмуляции», которому следует плагин
- [Lzhiyong](https://github.com/Lzhiyong) — [termux-ndk](https://github.com/Lzhiyong/termux-ndk), [android-sdk-tools](https://github.com/Lzhiyong/android-sdk-tools) · [AndroidIDE-Dev](https://github.com/AndroidIDE-Dev) — [platform-tools](https://github.com/AndroidIDE-Dev/platform-tools)

## 💬 Контакты

Вопросы, баги и пожелания — Telegram [@rezvorck](https://t.me/rezvorck).

## 📄 Лицензия

[MIT](https://opensource.org/license/mit) © rezvorck
