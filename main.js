(function () {
  "use strict";

  const PLUGIN_ID = "com.rezvorck.gradleandroidbuilder";
  const TERM_NAME = "Gradle Android Builder";
  const SCRIPT_NAME = "android-env.sh";
  const TASKS_CACHE = ".gradle/gradle-android-builder.tasks";

  const DEFAULTS = {
    extraArgs: "",
    envDir: "",
  };

  const MENU = [
    { value: "assembleRelease", text: "Build Release", icon: "verified" },
    { value: "assembleDebug", text: "Build Debug", icon: "play_arrow" },
    { value: "clean", text: "Clean", icon: "delete" },
    { value: "__variants__", text: "Build variants…", icon: "autorenew" },
    { value: "__modules__", text: "Module…", icon: "folder" },
    { value: "__more__", text: "More…", icon: "more_vert" },
  ];
  const MENU_TASKS = new Set(MENU.map((m) => m.value).filter((v) => !v.startsWith("__")));
  const VARIANT_TASK = /^(assemble|bundle)([A-Z][A-Za-z0-9]*)?$/;

  const MORE_STATIC = [
    { value: "lint", text: "Lint" },
    { value: "lintRelease", text: "Lint Release" },
    { value: "testDebugUnitTest", text: "Unit tests (debug)" },
    { value: "build", text: "Build (assemble + tests)" },
  ];
  const TASK_VERB = /^:?(?:[A-Za-z0-9_-]+:)*(assemble|bundle|build|check|clean|lint|test|install|connected|publish|upload|dependencies|signingReport)(?=[A-Z_-]|$)/;
  const TASK_INTERNAL = /^(merge|process|compile|package|generate|parse|create|extract|check(?!$)|validate|write|map|java|dex|optimize|desugar|strip|collect|data|expand|pre|bundle(?!Debug|Release)|lintVital|lintAnalyze|lintReport|report|export|import|sync|update|configure|externalNativeBuild|buildCMake|configureCMake|cleanBuildCMake)/i;

  const normTask = (name) => (/^[A-Za-z0-9_-]+:/.test(name) ? ":" + name : name);
  const isInternal = (name) => TASK_INTERNAL.test(name.split(":").pop());

  const GRADLE_MARKERS = ["settings.gradle", "settings.gradle.kts", "build.gradle", "build.gradle.kts"];

  const sleep = (ms) => new Promise((r) => setTimeout(r, ms));
  const joinUrl = (dir, name) => (dir.endsWith("/") ? dir + name : dir + "/" + name);
  const dirname = (url) => {
    const u = url.endsWith("/") ? url.slice(0, -1) : url;
    const i = u.lastIndexOf("/");
    return i <= 0 ? "" : u.slice(0, i + 1);
  };
  const basename = (url) => {
    const u = url.endsWith("/") ? url.slice(0, -1) : url;
    return u.slice(u.lastIndexOf("/") + 1);
  };
  const cap = (s) => (s ? s[0].toUpperCase() + s.slice(1) : s);
  function urlToPath(url) {
    if (!/^file:/i.test(url)) return null;
    try {
      let p = decodeURIComponent(new URL(url).pathname);
      if (!p.startsWith("/")) p = "/" + p;
      return p;
    } catch (e) {
      return null;
    }
  }
  const q = (s) => "'" + String(s).replace(/'/g, `'\\''`) + "'";
  const uniq = (arr) => [...new Set(arr)];
  const toIdentifier = (s) => {
    const id = s.replace(/[^A-Za-z0-9]/g, "");
    return (/^[A-Za-z]/.test(id) ? id : "app" + id).toLowerCase();
  };

  const TEMPLATE_NAME = "template.zip";
  const SOURCE_PLACEHOLDER = /^app\/src\/main\/(java|kotlin)\/com\/example\/myapp\/MainActivity\.(java|kt)$/;
  const JAVA_KEYWORDS = new Set(
    "abstract assert boolean break byte case catch char class const continue default do double else enum extends final finally float for goto if implements import instanceof int interface long native new package private protected public return short static strictfp super switch synchronized this throw throws transient try void volatile while true false null".split(" "),
  );
  const validPackageName = (v) => /^[A-Za-z_][A-Za-z0-9_]*(\.[A-Za-z_][A-Za-z0-9_]*)+$/.test(v) && v.split(".").every((s) => !JAVA_KEYWORDS.has(s));

  function readZip(buf) {
    const bytes = new Uint8Array(buf);
    const view = new DataView(buf);
    let eocd = -1;
    for (let i = bytes.length - 22; i >= Math.max(0, bytes.length - 22 - 65535); i--) {
      if (view.getUint32(i, true) === 0x06054b50) {
        eocd = i;
        break;
      }
    }
    if (eocd < 0) throw new Error(`${TEMPLATE_NAME}: end of central directory not found`);
    const count = view.getUint16(eocd + 10, true);
    let p = view.getUint32(eocd + 16, true);
    const decoder = new TextDecoder();
    const entries = [];
    for (let n = 0; n < count; n++) {
      if (view.getUint32(p, true) !== 0x02014b50) throw new Error(`${TEMPLATE_NAME}: corrupt central directory`);
      const method = view.getUint16(p + 10, true);
      const size = view.getUint32(p + 20, true);
      const nameLen = view.getUint16(p + 28, true);
      const extraLen = view.getUint16(p + 30, true);
      const commentLen = view.getUint16(p + 32, true);
      const offset = view.getUint32(p + 42, true);
      const name = decoder.decode(bytes.subarray(p + 46, p + 46 + nameLen));
      p += 46 + nameLen + extraLen + commentLen;
      if (name.endsWith("/")) continue;
      if (method !== 0) throw new Error(`${TEMPLATE_NAME}: "${name}" is compressed, rebuild the archive with zip -0`);
      if (view.getUint32(offset, true) !== 0x04034b50) throw new Error(`${TEMPLATE_NAME}: corrupt local header for "${name}"`);
      const start = offset + 30 + view.getUint16(offset + 26, true) + view.getUint16(offset + 28, true);
      entries.push({ path: name, data: buf.slice(start, start + size) });
    }
    return entries;
  }

  function* ancestors(url) {
    let d = url.endsWith("/") ? url : dirname(url);
    while (d) {
      yield d;
      const p = dirname(d);
      if (p === d) break;
      d = p;
    }
  }

  class AndroidBuilderPlugin {
    baseUrl = "";
    projects = [];
    $btn = null;
    term = null;
    _cache = new Map();
    _handlers = [];
    _commands = [];
    _pending = false;
    _running = false;
    _skippedNonFile = false;
    _freshTerminal = false;

    async init(baseUrl) {
      this.baseUrl = baseUrl.endsWith("/") ? baseUrl : baseUrl + "/";
      this.fs = acode.require("fsOperation") || acode.require("fs");

      this.$btn = document.createElement("span");
      this.$btn.className = "icon android";
      this.$btn.style.fontSize = "1.2em";
      this.$btn.setAttribute("action", "android-build");
      this.$btn.title = "Gradle Android Builder";
      this.$btn.onclick = () => this.openMenu();

      this.registerCommands();
      this.listen();
      await this.refresh(false);
    }

    async destroy() {
      for (const [target, event, fn] of this._handlers) {
        try {
          target.off(event, fn);
        } catch (e) {}
      }
      this._handlers = [];
      const commands = acode.require("commands");
      for (const c of this._commands) {
        try {
          commands?.removeCommand(c.name);
        } catch (e) {}
      }
      this._commands = [];
      if (this.$btn) {
        this.$btn.onclick = null;
        this.$btn.remove();
      }
    }

    listen() {
      const folderEvents = ["add-folder", "remove-folder", "update-folder", "rename-file", "remove-file"];
      for (const ev of [...folderEvents, "switch-file", "file-loaded"]) {
        const fn = () => this.refresh(folderEvents.includes(ev));
        editorManager.on(ev, fn);
        this._handlers.push([editorManager, ev, fn]);
      }
    }

    async exists(url) {
      try {
        return await this.fs(url).exists();
      } catch (e) {
        return false;
      }
    }
    async readText(url) {
      try {
        if (!(await this.fs(url).exists())) return null;
        return await this.fs(url).readFile("utf-8");
      } catch (e) {
        return null;
      }
    }
    async readFirst(dir, names) {
      for (const n of names) {
        const t = await this.readText(joinUrl(dir, n));
        if (t !== null) return t;
      }
      return null;
    }

    async isAndroidProject(dir) {
      if (this._cache.has(dir)) return this._cache.get(dir);
      let res = false;
      try {
        if (await this.exists(joinUrl(dir, "gradlew"))) {
          for (const m of GRADLE_MARKERS) {
            if (await this.exists(joinUrl(dir, m))) {
              res = true;
              break;
            }
          }
        }
      } catch (e) {
        res = false;
      }
      this._cache.set(dir, res);
      return res;
    }

    candidates() {
      const set = new Set();
      this._skippedNonFile = false;
      const folders = Array.isArray(window.addedFolder) ? window.addedFolder : [];
      for (const f of folders) {
        if (!f || typeof f.url !== "string") continue;
        if (/^file:/i.test(f.url)) set.add(f.url.endsWith("/") ? f.url : f.url + "/");
        else this._skippedNonFile = true;
      }
      const file = editorManager.activeFile;
      if (file && file.uri && typeof file.uri === "string") {
        if (/^file:/i.test(file.uri)) for (const d of ancestors(file.uri)) set.add(d);
        else this._skippedNonFile = true;
      }
      return [...set];
    }

    refresh(clearCache = false) {
      if (clearCache) this._cache.clear();
      this._pending = true;
      if (!this._running) return this._refreshLoop();
      return Promise.resolve();
    }

    async _refreshLoop() {
      this._running = true;
      try {
        while (this._pending) {
          this._pending = false;
          try {
            await this.doRefresh();
          } catch (e) {
            console.error("[gradle-android-builder] refresh failed:", e);
          }
        }
      } finally {
        this._running = false;
      }
    }

    async doRefresh() {
      const found = [];
      for (const dir of this.candidates()) {
        if (await this.isAndroidProject(dir)) {
          const path = urlToPath(dir);
          if (path) {
            const clean = path.length > 1 && path.endsWith("/") ? path.slice(0, -1) : path;
            found.push({ url: dir, path: clean, name: basename(dir) || clean });
          }
        }
      }
      this.projects = found;
      this.updateButton();
    }

    updateButton() {
      const $header = document.querySelector("#root")?.querySelector("header");
      if (!$header || !this.$btn) return;
      if (this.projects.length) {
        if (!this.$btn.isConnected) $header.insertBefore(this.$btn, $header.lastChild);
        this.$btn.title = this.projects.map((p) => p.name).join(", ");
      } else if (this.$btn.isConnected) {
        this.$btn.remove();
      }
    }

    currentProject() {
      const file = editorManager.activeFile;
      const uri = file && file.uri;
      if (uri) {
        const hit = this.projects.find((p) => uri === p.url || uri.startsWith(p.url));
        if (hit) return hit;
      }
      return this.projects[0] || null;
    }

    async modulesOf(project) {
      const text = await this.readFirst(project.url, ["settings.gradle", "settings.gradle.kts"]);
      if (!text) return [];
      const out = new Set();
      const re = /\binclude\b(?!Build)\s*(\([^)]*\)|[^\n]*)/g;
      let m;
      while ((m = re.exec(text))) {
        for (const p of m[1].matchAll(/["'](:[A-Za-z0-9_.:/-]+)["']/g)) out.add(p[1]);
      }
      return [...out];
    }

    async moduleBuildFile(project, module) {
      const dir = joinUrl(project.url, module.replace(/^:/, "").split(":").join("/"));
      return this.readFirst(dir, ["build.gradle.kts", "build.gradle"]);
    }

    namesInBlock(text, block) {
      const head = new RegExp(`\\b${block}\\s*\\{`).exec(text);
      if (!head) return null;
      let depth = 0;
      let end = -1;
      for (let i = head.index + head[0].length - 1; i < text.length; i++) {
        if (text[i] === "{") depth++;
        else if (text[i] === "}" && --depth === 0) {
          end = i;
          break;
        }
      }
      if (end < 0) return null;
      const body = text.slice(head.index + head[0].length, end);
      const names = new Set();
      for (const x of body.matchAll(/\b(?:create|register|maybeCreate)\s*\(\s*["']([A-Za-z0-9_]+)["']/g)) names.add(x[1]);
      const indent = (body.match(/\n([ \t]*)\S/) || [, ""])[1];
      const child = new RegExp(`^${indent.replace(/[.*+?^${}()|[\]\\]/g, "\\$&")}(?![ \\t])(?!dimension\\b|flavorDimensions\\b|with\\b|signingConfig\\b|buildConfigField\\b|multiDexEnabled\\b)[A-Za-z][A-Za-z0-9_]*\\s*\\{`, "gm");
      for (const x of body.matchAll(child)) names.add(x[0].trim().replace(/\s*\{/, ""));
      return [...names];
    }

    async variantsOf(project) {
      const files = [];
      for (const mod of await this.modulesOf(project)) {
        const t = await this.moduleBuildFile(project, mod);
        if (t && /com\.android\.(application|library)/.test(t)) files.push(t);
      }
      let flavors = [];
      let types = ["debug", "release"];
      for (const t of files) {
        const f = this.namesInBlock(t, "productFlavors");
        if (f && f.length) flavors = uniq([...flavors, ...f]);
        const b = this.namesInBlock(t, "buildTypes");
        if (b && b.length) types = uniq([...types, ...b]);
      }
      if (!flavors.length) return types.map((t) => cap(t));
      const out = [];
      for (const f of flavors) for (const t of types) out.push(cap(f) + cap(t));
      return out;
    }

    async hasAppModule(project) {
      if ((await this.cachedTasks(project)).some((t) => /^bundle[A-Z]/.test(t.value.split(":").pop()))) return true;
      for (const mod of await this.modulesOf(project)) {
        const t = await this.moduleBuildFile(project, mod);
        if (t && /com\.android\.application/.test(t)) return true;
      }
      return false;
    }

    async cachedTasks(project) {
      const text = await this.readText(joinUrl(project.url, TASKS_CACHE));
      if (!text) return [];
      const items = [];
      for (const line of text.split("\n")) {
        const m = /^([A-Za-z:][A-Za-z0-9:_-]*) - (.*)$/.exec(line.trim());
        if (!m) continue;
        const name = normTask(m[1]);
        if (!TASK_VERB.test(name) || isInternal(name)) continue;
        items.push({ value: name, text: name, sub: m[2] });
      }
      return items;
    }

    variantNames(cached) {
      const out = new Set();
      for (const t of cached) {
        const m = /(?:assemble|bundle)([A-Z][A-Za-z0-9]*)$/.exec(t.value);
        if (!m) continue;
        if (/(AndroidTest|UnitTest|Aar|LocalLint|Test$|Lint)/.test(m[1])) continue;
        out.add(m[1]);
      }
      return [...out];
    }

    get settings() {
      let saved = {};
      try {
        saved = acode.require("settings")?.get(PLUGIN_ID) || {};
      } catch (e) {
        saved = {};
      }
      if (!saved || typeof saved !== "object" || !Object.keys(saved).length) {
        try {
          saved = JSON.parse(localStorage.getItem(PLUGIN_ID) || "{}");
        } catch (e) {
          saved = {};
        }
      }
      return { ...DEFAULTS, ...saved };
    }

    saveSetting(key, value) {
      const all = { ...this.settings, [key]: value };
      let ok = false;
      try {
        const settings = acode.require("settings");
        if (settings) {
          settings.value[PLUGIN_ID] = all;
          settings.update({ [PLUGIN_ID]: all }, false);
          ok = true;
        }
      } catch (e) {
        ok = false;
      }
      if (!ok) localStorage.setItem(PLUGIN_ID, JSON.stringify(all));
    }

    settingsList() {
      const s = this.settings;
      return [
        { key: "newProject", text: "New project", icon: "folder-add", info: "Empty Android project in the open folder", chevron: true },
        { key: "extraArgs", text: "gradlew arguments", icon: "terminal", prompt: "For example: --no-daemon --stacktrace", value: s.extraArgs, info: "Appended to the build command" },
        { key: "envDir", text: "Environment directory", icon: "folder", prompt: "ANDROID_BUILD_ENV", value: s.envDir, info: "Empty — ~/.android-build-env" },
      ];
    }

    registerCommands() {
      const commands = acode.require("commands");
      if (!commands) return;
      const defs = [
        { name: "androidbuilder.menu", description: "Gradle Android Builder: build menu", bindKey: { win: "Ctrl-Shift-B", mac: "Command-Shift-B" }, exec: () => this.openMenu() },
        { name: "androidbuilder.buildDebug", description: "Gradle Android Builder: Build Debug", exec: () => this.quick("assembleDebug") },
        { name: "androidbuilder.buildRelease", description: "Gradle Android Builder: Build Release", exec: () => this.quick("assembleRelease") },
        { name: "androidbuilder.clean", description: "Gradle Android Builder: Clean", exec: () => this.quick("clean") },
      ];
      for (const d of defs) {
        try {
          commands.addCommand(d);
          this._commands.push(d);
        } catch (e) {
          console.error("[gradle-android-builder] addCommand failed:", d.name, e);
        }
      }
    }

    async quick(task) {
      const project = this.currentProject();
      if (!project) return window.toast("Open a Gradle project folder first", 3000);
      await this.run(project, task);
    }

    async openMenu() {
      await this.refresh(false);
      if (!this.projects.length) {
        if (this._skippedNonFile) {
          acode.require("alert")("Gradle Android Builder", "The project was opened through the system picker (content://). Open the folder from the file system so the terminal can access the paths.");
          return;
        }
        return window.toast("No Gradle project in the open folders", 4000);
      }
      const select = acode.require("select");
      let project = this.currentProject();
      if (this.projects.length > 1) {
        const picked = await select(
          "Which project do you want to build?",
          this.projects.map((p) => ({ value: p.url, text: p.name, subText: p.path, icon: "android" })),
        );
        if (!picked) return;
        project = this.projects.find((p) => p.url === picked) || project;
      }
      if (!project) return;

      const action = await select(
        `Gradle Android Builder: ${project.name}`,
        MENU.map((a) => ({ value: a.value, text: a.text, icon: a.icon })),
      );
      if (!action) return;

      let task = action;
      if (action === "__variants__") task = await this.pickVariant(project);
      else if (action === "__modules__") task = await this.pickModuleTask(project);
      else if (action === "__more__") task = await this.pickMore(project);
      if (!task) return;
      await this.run(project, task);
    }

    async pickVariant(project) {
      const select = acode.require("select");
      const cached = await this.cachedTasks(project);
      const names = uniq([...this.variantNames(cached), ...(await this.variantsOf(project))]);
      const hasApp = await this.hasAppModule(project);
      const items = [];
      for (const v of names) {
        for (const verb of ["assemble", "bundle"]) {
          const name = verb + v;
          if (verb === "bundle" && !hasApp) continue;
          if (MENU_TASKS.has(name)) continue;
          items.push({ value: name, text: name, icon: verb === "bundle" ? "zip" : "play_arrow", sub: `${verb === "bundle" ? "AAB" : "APK"}, all modules` });
        }
      }
      if (!items.length) return window.toast("No variants yet — build the project once", 4000), null;
      return select("Build variants", items);
    }

    async pickModuleTask(project) {
      const select = acode.require("select");
      const modules = await this.modulesOf(project);
      if (!modules.length) return window.toast("No modules found in settings.gradle(.kts)", 4000), null;
      const mod = await select(
        "Which module?",
        modules.map((m) => ({ value: m, text: m, icon: "folder" })),
      );
      if (!mod) return null;
      const build = (await this.moduleBuildFile(project, mod)) || "";
      const isAndroid = /com\.android\.(application|library)|build-logic\.android|^\s*android\s*\{/m.test(build);
      const modTasks = (await this.cachedTasks(project)).filter((t) => t.value.startsWith(mod + ":")).map((t) => ({ ...t, name: t.value.slice(mod.length + 1) }));
      const isApp = /com\.android\.application/.test(build) || (!/com\.android\.library/.test(build) && modTasks.some((t) => /^bundle[A-Z]/.test(t.name)));
      const items = [];
      const add = (name, icon, sub) => {
        if (items.some((i) => i.value === name)) return;
        items.push({ value: name, text: name, icon, sub: sub || `${mod}:${name}` });
      };
      if (isAndroid) {
        for (const v of this.variantNames(modTasks)) {
          add(`assemble${v}`, "play_arrow");
          if (isApp) add(`bundle${v}`, "zip");
        }
        add("assembleDebug", "play_arrow");
        add("assembleRelease", "verified");
        if (isApp) add("bundleRelease", "zip");
      } else {
        add("build", "play_arrow");
      }
      add("clean", "delete");
      for (const t of modTasks) {
        if (VARIANT_TASK.test(t.name)) continue;
        add(t.name, "tune", t.sub);
      }
      add("__custom__", "edit", "for example lint or testDebugUnitTest");
      const t = await select(`Module ${mod}`, items);
      if (!t) return null;
      let name = t;
      if (t === "__custom__") {
        name = await this.customTask(`${mod}:`);
        if (!name) return null;
        name = name.startsWith(mod + ":") ? name.slice(mod.length + 1) : name;
      }
      return `${mod}:${name}`;
    }

    async pickMore(project) {
      const select = acode.require("select");
      const items = MORE_STATIC.map((i) => ({ ...i }));
      const skip = new Set([...items.map((i) => i.value), ...MENU_TASKS]);
      for (const t of await this.cachedTasks(project)) {
        if (skip.has(t.value) || t.value.includes(":") || VARIANT_TASK.test(t.value)) continue;
        items.push({ value: t.value, text: t.value, icon: "check", sub: t.sub });
        if (items.length >= 60) break;
      }
      items.push({ value: "__custom__", text: "Custom Gradle task…", icon: "edit", sub: "for example :core:app:assembleDebug or clean assembleDebug" });
      const t = await select("More", items);
      if (t === "__custom__") return this.customTask("");
      return t || null;
    }

    async customTask(prefix) {
      const prompt = acode.require("prompt");
      if (!prompt) return null;
      const v = await prompt(`Gradle task${prefix ? ` for ${prefix}` : ""}`, prefix, "text", {
        capitalize: false,
        placeholder: ":core:app:assembleDebug  or  clean assembleDebug",
        test: (value) => /^[A-Za-z0-9:. _-]+$/.test(value.trim()),
      });
      if (v === null || v === "") return null;
      return String(v).trim();
    }

    async targetFolder() {
      const folders = (Array.isArray(window.addedFolder) ? window.addedFolder : [])
        .filter((f) => f && typeof f.url === "string")
        .map((f) => (f.url.endsWith("/") ? f.url : f.url + "/"));
      const uri = editorManager.activeFile?.uri;
      if (folders.length === 1) return folders[0];
      if (folders.length > 1) {
        const hit = folders.find((d) => typeof uri === "string" && uri.startsWith(d));
        if (hit) return hit;
        const select = acode.require("select");
        if (!select) return null;
        return (await select("Create the project in which folder?", folders.map((d) => ({ value: d, text: basename(d) || d, subText: urlToPath(d) || d, icon: "folder" })))) || null;
      }
      return typeof uri === "string" && /^file:/i.test(uri) ? dirname(uri) : null;
    }

    async download(url, as = "text") {
      const res = await fetch(url);
      if (!res.ok) throw new Error(`HTTP ${res.status} ${url}`);
      return as === "binary" ? res.arrayBuffer() : res.text();
    }

    async writeTree(root, files) {
      for (const f of files) {
        const segs = f.path.split("/");
        let dir = root;
        for (const s of segs.slice(0, -1)) {
          if (!(await this.exists(joinUrl(dir, s)))) await this.fs(dir).createDirectory(s);
          dir = joinUrl(dir, s);
        }
        const name = segs[segs.length - 1];
        const fileUrl = joinUrl(dir, name);
        if (typeof f.content === "string") {
          if (await this.exists(fileUrl)) await this.fs(fileUrl).writeFile(f.content);
          else await this.fs(dir).createFile(name, f.content);
        } else {
          if (!(await this.exists(fileUrl))) await this.fs(dir).createFile(name, "");
          await this.fs(fileUrl).writeFile(f.content);
        }
      }
    }

    async newProject() {
      const prompt = acode.require("prompt");
      if (!prompt) return window.toast("Prompt API unavailable", 4000);
      const dir = await this.targetFolder();
      if (!dir) return window.toast("Open a folder first", 4000);
      if (await this.readFirst(dir, ["settings.gradle", "settings.gradle.kts"])) {
        return acode.require("alert")("Gradle Android Builder", `${urlToPath(dir) || dir} already contains a Gradle project.`);
      }
      const name = (await prompt("Project name", basename(dir) || "MyApp", "text", {
        capitalize: false,
        test: (value) => /^[A-Za-z0-9][A-Za-z0-9 ._\-]*$/.test(value.trim()),
      }))?.trim();
      if (!name) return;
      const pkg = (await prompt("Package name", `com.example.${toIdentifier(name)}`, "text", {
        capitalize: false,
        placeholder: "com.example.myapp",
        test: (value) => validPackageName(value.trim()),
      }))?.trim();
      if (!pkg) return;
      const select = acode.require("select");
      if (!select) return window.toast("Select API unavailable", 4000);
      const lang = await select("Language", [
        { value: "java", text: "Java", icon: "android" },
        { value: "kotlin", text: "Kotlin", icon: "code" },
      ]);
      if (!lang) return;
      try {
        const values = { "{{package}}": pkg, "{{name}}": name, "{{builtInKotlin}}": lang === "kotlin" };
        const files = readZip(await this.download(this.baseUrl + TEMPLATE_NAME, "binary"))
          .map((e) => {
            if ((lang === "java" ? /\.kts$/ : /\.gradle$/).test(e.path)) return null;
            const source = SOURCE_PLACEHOLDER.exec(e.path);
            if (source && source[1] !== lang) return null;
            const binary = !/\.(gradle|kts|xml|properties|java|kt|pro|gitignore)$/.test(e.path);
            let text = null;
            if (!binary) {
              text = new TextDecoder().decode(e.data);
              for (const [k, v] of Object.entries(values)) text = text.split(k).join(v);
            }
            return {
              path: source ? `app/src/main/${lang}/${pkg.replace(/\./g, "/")}/MainActivity.${lang === "kotlin" ? "kt" : "java"}` : e.path,
              content: binary ? e.data : text,
            };
          })
          .filter(Boolean);
        const existing = [];
        for (const f of files) if (await this.exists(joinUrl(dir, f.path))) existing.push(f.path);
        if (existing.length) return acode.require("alert")("Gradle Android Builder", `Folder already contains:\n${existing.join("\n")}`);
        await this.writeTree(dir, files);
        await this.refresh(true);
        window.toast(`"${name}" created`, 3000);
      } catch (e) {
        console.error("[gradle-android-builder] newProject failed:", e);
        acode.require("alert")("Gradle Android Builder", `Failed to create the project: ${e.message || e}`);
      }
    }

    async scriptPath() {
      const candidates = [];
      const fromBase = urlToPath(this.baseUrl + SCRIPT_NAME);
      if (fromBase) candidates.push(fromBase);
      try {
        if (typeof window.PLUGIN_DIR === "string" && /^file:/i.test(window.PLUGIN_DIR)) {
          const p = urlToPath(joinUrl(joinUrl(window.PLUGIN_DIR, PLUGIN_ID), SCRIPT_NAME));
          if (p) candidates.push(p);
        }
      } catch (e) {}
      for (const p of candidates) {
        try {
          if (await this.exists("file://" + encodeURI(p))) return p;
        } catch (e) {}
      }
      const target = await this.copyScriptSomewhere();
      if (target) return target;
      acode.require("alert")(
        "Gradle Android Builder",
        `Script ${SCRIPT_NAME} not found. Reinstall the plugin.`,
      );
      return null;
    }

    async copyScriptSomewhere() {
      const dirs = [];
      try {
        if (typeof window.DATA_STORAGE === "string" && /^file:/i.test(window.DATA_STORAGE)) dirs.push(window.DATA_STORAGE);
        const d = window.cordova?.file?.dataDirectory;
        if (typeof d === "string" && /^file:/i.test(d)) dirs.push(d);
      } catch (e) {}
      for (const dir of dirs) {
        try {
          const folderUrl = joinUrl(dir, "gradle-android-builder");
          const fileUrl = joinUrl(folderUrl, SCRIPT_NAME);
          const folder = this.fs(folderUrl);
          if (!(await folder.exists())) await this.fs(dir).createDirectory("gradle-android-builder");
          const res = await fetch(this.baseUrl + SCRIPT_NAME);
          if (!res.ok) throw new Error("HTTP " + res.status);
          const text = await res.text();
          const file = this.fs(fileUrl);
          if (await file.exists()) await file.writeFile(text);
          else await folder.createFile(SCRIPT_NAME, text);
          return urlToPath(fileUrl);
        } catch (e) {
          console.error("[gradle-android-builder] copyScriptSomewhere failed:", e);
        }
      }
      return null;
    }

    async getTerminal() {
      const terminal = acode.require("terminal");
      if (!terminal) {
        acode.exec("new-terminal");
        return null;
      }
      let t = this.term && terminal.get ? terminal.get(this.term.id) : null;
      this._freshTerminal = !t;
      if (!t) {
        t = await terminal.create({ name: TERM_NAME });
        this.term = t;
      } else {
        try {
          editorManager.switchFile(t.file.id);
        } catch (e) {}
      }
      return t;
    }

    async run(project, task) {
      const script = await this.scriptPath();
      if (!script) return;
      const s = this.settings;
      const parts = [];
      if (s.envDir && s.envDir.trim()) parts.push(`ANDROID_BUILD_ENV=${q(s.envDir.trim())}`);
      parts.push("sh", q(script), q(project.path), q(task));
      if (s.extraArgs && s.extraArgs.trim()) parts.push(s.extraArgs.trim());
      const cmd = parts.join(" ");

      const term = await this.getTerminal();
      if (!term) return acode.require("alert")("Gradle Android Builder", "No terminal available. Run in the terminal:\n" + cmd);

      await sleep(this._freshTerminal ? 800 : 250);
      const terminal = acode.require("terminal");
      terminal.write(term.id, "\r");
      await sleep(100);
      terminal.write(term.id, "clear\r");
      await sleep(100);
      terminal.write(term.id, cmd + "\r");
    }
  }

  if (window.acode) {
    const plugin = new AndroidBuilderPlugin();
    acode.setPluginInit(
      PLUGIN_ID,
      async (baseUrl) => {
        try {
          await plugin.init(baseUrl);
        } catch (e) {
          console.error("[gradle-android-builder] init failed:", e);
          acode.require("alert")("Gradle Android Builder", "Init failed: " + (e.message || e));
        }
      },
      {
        list: plugin.settingsList(),
        cb: (key, value) => (key === "newProject" ? plugin.newProject() : plugin.saveSetting(key, value)),
      },
    );
    acode.setPluginUnmount(PLUGIN_ID, () => plugin.destroy());
  }
})();
