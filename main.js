(function () {
  "use strict";

  const PLUGIN_ID = "com.rezvorck.gradleandroidbuilder";
  const TERM_NAME = "Gradle Android Builder";
  const SCRIPT_NAME = "android-env.sh";
  const TASKS_CACHE = ".gradle/gradle-android-builder.tasks";

  const DEFAULTS = {
    extraArgs: "",
    envDir: "",
    lspJava: true,
    lspKotlin: true,
    lspXml: true,
    lspStopOnBuild: true,
  };
  // Terminal-visible location of the environment created by android-env.sh (HOME=/public in Acode's terminal).
  const DEFAULT_ENV_DIR = "/public/.android-build-env";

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

  // Acode's LSP client applies additionalTextEdits (the import line of a completion) only to PLAIN-TEXT items; an item marked
  // as a snippet takes the snippet path and loses the edit. With snippet support declared (needed for method arguments like
  // w(${1:tag}, ${2:msg})) JDT LS and kotlin-language-server mark every item as a snippet. So completion responses are
  // rewritten on the client: an item that carries an import and whose text has no snippet syntax (a type name) becomes plain
  // text, everything else stays a snippet.
  const plainTextImports = (result) => {
    const items = Array.isArray(result) ? result : result && Array.isArray(result.items) ? result.items : null;
    if (!items) return result;
    for (const item of items) {
      if (!item || !Array.isArray(item.additionalTextEdits) || !item.additionalTextEdits.length) continue;
      const text = (item.textEdit && item.textEdit.newText) || item.textEditText || item.insertText || item.label || "";
      if (/[$]/.test(text)) continue;
      item.insertTextFormat = 1;
    }
    return result;
  };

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
      this.registerLanguageServers();
      this.setClientIdleGrace();
      this._timer = setInterval(() => this.superviseClients(), 1500); // superviseClients() catches its own errors
    }

    async destroy() {
      clearInterval(this._timer);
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
      try {
        const lsp = acode.require("lsp");
        if (lsp && lsp.servers && typeof lsp.servers.unregister === "function") for (const id of this._lspIds || []) lsp.servers.unregister(id);
      } catch (e) {}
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

    // Acode's createFile/createDirectory fail when the path appeared meanwhile (another task of this plugin or Acode's
    // own file manager): the content is then written to the existing file — the result is the same.
    async writeText(url, text) {
      if (await this.exists(url)) return this.fs(url).writeFile(text);
      try {
        await this.fs(dirname(url)).createFile(basename(url), text);
      } catch (e) {
        await this.fs(url).writeFile(text);
      }
    }
    async ensureFile(url) {
      if (await this.exists(url)) return;
      try {
        await this.fs(dirname(url)).createFile(basename(url), "");
      } catch (e) {
        if (!(await this.exists(url))) throw e;
      }
    }
    async ensureDir(url) {
      if (await this.exists(url)) return;
      try {
        await this.fs(dirname(url)).createDirectory(basename(url));
      } catch (e) {
        if (!(await this.exists(url))) throw e;
      }
    }

    // Acode's terminal has HOME=/public, bound to <dataDirectory>/public — the environment lives in <dataDirectory>/public/.android-build-env.
    async dataDir() {
      const dir = window.cordova?.file?.dataDirectory;
      return typeof dir === "string" && /^file:/i.test(dir) ? joinUrl(dir.endsWith("/") ? dir : dir + "/", "public") + "/" : null;
    }

    // Highest installed SDK platform that has android.jar: { jar, src } as terminal paths for the Eclipse .classpath.
    async findAndroidJar() {
      const dataDir = await this.dataDir();
      if (!dataDir || (this.settings.envDir && this.settings.envDir.trim())) return null;
      const env = this.envDir();
      const fsRoot = joinUrl(dataDir, ".android-build-env/android-sdk/platforms/");
      let entries;
      try {
        entries = await this.fs(fsRoot).lsDir();
      } catch (e) {
        return null;
      }
      const platforms = (Array.isArray(entries) ? entries : [])
        .map((e) => ({ name: e.name || basename(e.url || ""), url: e.url || joinUrl(fsRoot, e.name) }))
        .filter((e) => /^android-\d+(?:\.\d+)?$/.test(e.name))
        .sort((a, b) => parseFloat(b.name.slice(8)) - parseFloat(a.name.slice(8)));
      for (const p of platforms) {
        if (!(await this.exists(joinUrl(p.url.endsWith("/") ? p.url : p.url + "/", "android.jar")))) continue;
        const dir = `${env}/android-sdk/platforms/${p.name}`;
        const src = await this.exists(joinUrl(p.url.endsWith("/") ? p.url : p.url + "/", "android-stubs-src.jar")) ? `${dir}/android-stubs-src.jar` : null;
        return { jar: `${dir}/android.jar`, src };
      }
      return null;
    }

    // A fresh project (New project, git clone) has no Eclipse metadata yet, so jdt.ls would treat its files as
    // "non-project". The plugin writes a minimal .project/.classpath (source folders + android.jar with sources) and
    // kls-classpath.sh itself — no terminal needed — and restarts the servers; the full files (R.jar, dependencies)
    // come from the build scripts after the first build.
    // One run per project at a time: the file events of a project being created trigger doRefresh() -> ensureLspFiles()
    // while newProject() calls it too; two concurrent runs raced on createFile(".classpath") and Acode answered
    // "Path already exists". Concurrent callers share the running promise.
    ensureLspFiles(project) {
      if (!project) return Promise.resolve(false);
      const running = this._ensuring || (this._ensuring = new Map());
      if (running.has(project.url)) return running.get(project.url);
      const job = this._ensureLspFiles(project).finally(() => running.delete(project.url));
      running.set(project.url, job);
      return job;
    }

    async _ensureLspFiles(project) {
      const s = this.settings;
      if (!project || !(s.lspJava || s.lspKotlin)) return false;
      if (!(await this.readFirst(project.url, ["settings.gradle", "settings.gradle.kts"]))) return false;
      if (await this.exists(joinUrl(project.url, ".project"))) return false;
      const dataDir = await this.dataDir();
      if (!dataDir || !(await this.exists(joinUrl(dataDir, ".android-build-env/env.sh")))) return false; // no environment yet: the first build creates everything
      const android = s.lspJava || s.lspKotlin ? await this.findAndroidJar() : null;   // the Kotlin pre-filled cache needs android.jar too
      if (s.lspJava && !android) return false;
      const modules = await this.modulesOf(project);
      const srcs = (modules.length ? modules : [":app"]).map((m) => m.replace(/^:/, "").split(":").join("/") + "/src/main/java");
      const esc = (t) => String(t).replace(/&/g, "&amp;").replace(/</g, "&lt;").replace(/>/g, "&gt;");
      if (s.lspJava) {
        const libs = [`  <classpathentry kind="lib" path="${android.jar}"${android.src ? ` sourcepath="${android.src}"` : ""}/>`];
        const classpath = '<?xml version="1.0" encoding="UTF-8"?>\n<classpath>\n' + srcs.map((p) => `  <classpathentry kind="src" path="${p}"/>`).join("\n") + "\n" + libs.join("\n")
          + '\n  <classpathentry kind="con" path="org.eclipse.jdt.launching.JRE_CONTAINER"/>\n  <classpathentry kind="output" path=".gradle/lsp-bin"/>\n</classpath>\n';
        const proj = `<?xml version="1.0" encoding="UTF-8"?>\n<projectDescription>\n\t<name>${esc(project.name)}</name>\n\t<comment>Created by Gradle Android Builder for the Java language server (Eclipse JDT LS).</comment>\n\t<projects></projects>\n\t<buildSpec>\n\t\t<buildCommand>\n\t\t\t<name>org.eclipse.jdt.core.javabuilder</name>\n\t\t\t<arguments></arguments>\n\t\t</buildCommand>\n\t</buildSpec>\n\t<natures>\n\t\t<nature>org.eclipse.jdt.core.javanature</nature>\n\t</natures>\n</projectDescription>\n`;
        await this.writeText(joinUrl(project.url, ".classpath"), classpath);
        await this.writeText(joinUrl(project.url, ".project"), proj);
      }
      if (s.lspKotlin) {
        // kls-classpath.sh: ONE line of ':'-joined jar paths printed by the tool script (the build refreshes the cache behind it)
        await this.writeText(joinUrl(project.url, "kls-classpath.sh"), `#!/bin/sh\n# kotlin-language-server reads <project>/kls-classpath.sh: ONE line of ':'-joined jar paths (Gradle Android Builder).\nexec sh "${this.envDir()}/lsp/bin/android-env.sh" lsp-project classpath-only "$(cd "$(dirname "$0")" && pwd -P)"\n`);
        // Pre-filled classpath cache (android.jar): the script would otherwise run Gradle for a fresh project and the
        // Kotlin server, which runs the script on start, would give up with an empty classpath. The first build refreshes it.
        if (android && !(await this.exists(joinUrl(project.url, ".gradle/lsp-classpath.txt")))) {
          await this.ensureDir(joinUrl(project.url, ".gradle"));
          await this.writeText(joinUrl(project.url, ".gradle/lsp-classpath.txt"), `${android.jar}\n`);
          await this.writeText(joinUrl(project.url, ".gradle/lsp-classpath.stamp"), "");
        }
      }
      const lines = [...(s.lspJava ? [".project", ".classpath"] : []), ...(s.lspKotlin ? ["kls-classpath.sh"] : [])];   // only what was written
      // .gitignore is only ever appended to: the existing content is kept; when it cannot be read the file is left alone.
      const gi = joinUrl(project.url, ".gitignore");
      const cur = await this.readText(gi);
      if (cur !== null) {
        const missing = lines.filter((l) => !cur.split("\n").includes(l));
        if (missing.length) await this.writeText(gi, (cur ? cur.replace(/\n*$/, "\n") : "") + "\n# IDE metadata for the language servers (Gradle Android Builder)\n" + missing.join("\n") + "\n");
      }
      await this.refreshServers(project, true);
      window.toast(`Language server files created for ${project.name}`, 3000);
      return true;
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
      await this.writeKlsRoots();
      // Fresh projects (New project, git clone, a folder just opened) get their Eclipse/Kotlin metadata before the first
      // file is opened, so the shared server imports the project right away instead of starting with a rootless one.
      for (const p of this.projects) {
        if (!(await this.exists(joinUrl(p.url, ".project")))) this.ensureLspFiles(p).catch((e) => console.error("[gradle-android-builder] ensureLspFiles:", e));
      }
      this.watchActiveFile();
    }

    // kotlin-language-server's GLOBAL classpath script (~/.config/kotlin-language-server/classpath.sh, written by the
    // build script, run with the first workspace root as the working directory) prints the union of the classpaths of the
    // projects listed here: a fresh project's own kls-classpath.sh is not executable until its first build (KLS ignores
    // non-executable scripts), so without this list the Kotlin server starts without any classpath.
    async writeKlsRoots() {
      try {
        if (!this.settings.lspKotlin) return;
        const dataDir = await this.dataDir();
        if (!dataDir || !(await this.exists(joinUrl(dataDir, ".android-build-env/lsp/bin/kotlin-language-server")))) return;
        const text = this.projects.map((p) => p.path).join("\n") + (this.projects.length ? "\n" : "");
        if (text === this._klsRoots) return;
        await this.writeText(joinUrl(dataDir, ".android-build-env/lsp/kls-roots.txt"), text);
        this._klsRoots = text;
      } catch (e) {
        console.error("[gradle-android-builder] writeKlsRoots:", e);
      }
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
        // Acode renders `checkbox` as the STATE of the switch (not a flag): `checkbox: true, value: <state>` made every switch
        // show "on" after a restart whatever was stored, so the plugin looked enabled while it ran with the servers off.
        { key: "lspJava", text: "Java: Eclipse JDT LS", icon: "code", checkbox: s.lspJava, info: "Completion with auto-import, diagnostics, quick fixes; switched on = installed and registered" },
        { key: "lspKotlin", text: "Kotlin: kotlin-language-server", icon: "code", checkbox: s.lspKotlin, info: "Completion with auto-import, diagnostics, quick fixes" },
        { key: "lspXml", text: "XML: LemMinX + Android schemas", icon: "code", checkbox: s.lspXml, info: "Layout, manifest, values, drawables, menus: elements, attributes, values, validation" },
        { key: "lspStopOnBuild", text: "Stop language servers during builds", icon: "power_settings_new", checkbox: s.lspStopOnBuild, info: "Frees RAM for Gradle (large projects); the servers come back when the build is over" },
        { key: "lspRestart", text: "Restart language servers", icon: "autorenew", chevron: true, info: "Installs the servers of the switched-on languages if missing, then restarts them" },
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
      let env = null;
      if (action === "__variants__") task = await this.pickVariant(project);
      else if (action === "__modules__") task = await this.pickModuleTask(project);
      else if (action === "__more__") task = await this.pickMore(project);
      if (!task) return;
      await this.run(project, task, env);
    }

    // The terminal has no file watcher, so after the build scripts refreshed the project files (.gradle/lsp-prepared-<stamp>
    // is written when done) the servers get workspace/didChangeWatchedFiles for them — they reload the project in place.
    async whenPrepared(project, stamp, action) {
      const marker = joinUrl(project.url, `.gradle/lsp-prepared-${stamp}`);
      for (let i = 0; i < 2160 && !(await this.exists(marker)); i++) await sleep(5000); // up to 3 h (from-scratch builds of 100+ module projects take ~50 min)
      if (!(await this.exists(marker))) return;
      try {
        await this.fs(marker).delete();
      } catch (e) {}
      await action();
    }

    // After a build (the marker appeared, also on a failed one: the script's die() writes it): tell the running servers
    // about the changed project files; when servers were stopped for the build, the active file is re-attached so Acode
    // starts them again — whatever its language (Acode's built-ins were stopped too).
    async afterBuild(project, reattach = false) {
      const n = await this.refreshServers(project);
      if (!n && reattach) {
        try {
          if (typeof editorManager.restartLsp === "function") editorManager.restartLsp();
        } catch (e) {}
      } else if (!n) this.relaunchActiveFile();
    }

    // Stops a server's process and clients. Acode's servers.unregister() only drops the definition: a running instance
    // would otherwise stay in memory until its files close and the idle grace (5 min) passes.
    stopServer(id) {
      try {
        const lsp = acode.require("lsp");
        if (typeof lsp.stopManagedServer === "function") lsp.stopManagedServer(id);
        if (lsp.clientManager && typeof lsp.clientManager.disposeServer === "function") lsp.clientManager.disposeServer(id);
      } catch (e) {}
    }

    // Large projects need the RAM: every running language server (this plugin's and Acode's built-ins) is stopped before
    // the command goes to the terminal and comes back after the build (afterBuild). Acode starts a server only when a
    // file of its language is attached, so nothing restarts on its own while Gradle runs.
    async releaseServersForBuild() {
      const lsp = acode.require("lsp");
      const cm = lsp && lsp.clientManager;
      if (!cm || typeof cm.getActiveClients !== "function") return 0;
      const ids = new Set();
      for (const st of cm.getActiveClients()) if (st && st.server && st.server.id) ids.add(st.server.id);
      let n = 0;
      for (const id of ids) {
        try {
          if (typeof lsp.stopManagedServer === "function") lsp.stopManagedServer(id);
          if (typeof cm.disposeServer === "function") await cm.disposeServer(id);
          n++;
        } catch (e) {}
      }
      await this.debugLog(`released ${n} language server(s) for the build`);
      return n;
    }

    envDir() {
      const s = this.settings;
      return (s.envDir && s.envDir.trim()) || DEFAULT_ENV_DIR;
    }

    selectedLanguages() {
      const s = this.settings;
      return ["lspJava:java", "lspKotlin:kotlin", "lspXml:xml"].map((p) => p.split(":")).filter(([k]) => s[k]).map(([, v]) => v).join(" ");
    }

    registerLanguageServers() {
      const lsp = acode.require("lsp");
      if (!lsp || typeof lsp.defineServer !== "function" || typeof lsp.upsert !== "function") return 0;
      const s = this.settings;
      const bin = this.envDir() + "/lsp/bin";
      const schemas = "file://" + this.envDir() + "/lsp/schemas";
      const xmlAssociations = [
        ["**/res/layout*/*.xml", "android-layout.xsd"], ["**/AndroidManifest.xml", "android-manifest.xsd"], ["**/res/values*/*.xml", "android-values.xsd"],
        ["**/res/drawable*/*.xml", "android-drawable.xsd"], ["**/res/mipmap*/*.xml", "android-drawable.xsd"], ["**/res/color*/*.xml", "android-drawable.xsd"],
        ["**/res/anim*/*.xml", "android-anim.xsd"], ["**/res/animator*/*.xml", "android-anim.xsd"], ["**/res/menu/*.xml", "android-menu.xsd"], ["**/res/xml/*.xml", "android-xml.xsd"],
      ].map(([pattern, file]) => ({ pattern, systemId: schemas + "/" + file }));
      const defs = [
        { key: "lspJava", id: "gradle-android-builder-java", label: "Java (Android · jdt.ls)", languages: ["java"], command: bin + "/jdtls", timeout: 120000,
          init: { settings: { java: { import: { gradle: { enabled: false }, maven: { enabled: false } }, errors: { incompleteClasspath: { severity: "warning" } } } } } },
        // storagePath: kotlin-language-server keeps its symbol index (imports, workspace symbols) in a SQLite database and
        // works without it only partially — unimported classes are never suggested and the "Import …" quick fix is missing.
        { key: "lspKotlin", id: "gradle-android-builder-kotlin", label: "Kotlin (fwcd)", languages: ["kotlin"], command: bin + "/kotlin-language-server", timeout: 180000,
          init: { storagePath: this.envDir() + "/lsp/kls-db" } },
        { key: "lspXml", id: "gradle-android-builder-xml", label: "XML (Android · lemminx)", languages: ["xml"], command: bin + "/lemminx", timeout: 30000,
          init: { settings: { xml: { fileAssociations: xmlAssociations, validation: { enabled: true }, symbols: { enabled: true }, completion: { autoCloseTags: true, autoCloseRemovesContent: true }, format: { enabled: true } } } } },
      ];
      this._lspDefs = defs;
      this._lspIds = defs.map((d) => d.id);
      const state = this._lspState || (this._lspState = {});
      let n = 0;
      for (const d of defs) {
        const on = !!s[d.key];
        if (state[d.id] === on) continue; // unchanged: never re-register a running server (Acode would restart it)
        try {
          if (on) {
            lsp.upsert(this.lspDefinition(d));
            n++;
          } else if (lsp.servers && typeof lsp.servers.unregister === "function") {
            lsp.servers.unregister(d.id);
            this.stopServer(d.id);   // a switched-off language must not keep its running server in memory
          }
          state[d.id] = on;
        } catch (e) {
          console.error("[gradle-android-builder] registerLanguageServers:", d.id, e);
        }
      }
      return n;
    }

    // Event log of the language-server glue (announcements, refreshes, recoveries): <dataDir>/.android-build-env/lsp/plugin-debug.log,
    // i.e. ~/.android-build-env/lsp/plugin-debug.log in the terminal. Append-only, trimmed to the last ~40 KB.
    async debugLog(line) {
      try {
        const dataDir = await this.dataDir();
        if (!dataDir) return;
        const url = joinUrl(dataDir, ".android-build-env/lsp/plugin-debug.log");
        const prev = (await this.readText(url)) || "";
        await this.writeText(url, (prev.length > 40000 ? prev.slice(-20000) : prev) + `${new Date().toISOString()} ${line}\n`);
      } catch (e) {}
    }

    // Workspace root for the servers: the project folder containing the document (Acode only knows the folders added to
    // the sidebar; a file opened from recents without its folder would otherwise start a rootless client). Async on
    // purpose: on the very first request the project list is still loading, and a null answer would create one.
    async projectRootFor(uri, context) {
      const u = typeof uri === "string" ? uri : "";
      const root = context && typeof context.rootUri === "string" ? context.rootUri : "";
      try {
        await this.refresh(false);
        for (const d of ancestors(u)) if (await this.isAndroidProject(d)) return d;
        for (const d of ancestors(root)) if (await this.isAndroidProject(d)) return d;
      } catch (e) {
        await this.debugLog(`rootUri error: ${e && e.message ? e.message : e}`);
      }
      return root || null;
    }

    // ONE client per server for the whole app (useWorkspaceFolders: true): Acode keys the clients by server only, so all
    // open projects share one server instance per language and switching projects needs no restart. Acode sends
    // rootUri=null in this mode and the first root as workspaceFolders: kotlin-language-server and LemMinX read those
    // folders themselves, JDT LS imports only folders announced later (see superviseClients).
    lspDefinition(d) {
      const lsp = acode.require("lsp");
      return lsp.defineServer({
        id: d.id, label: d.label, languages: d.languages, enabled: true, useWorkspaceFolders: true, command: d.command, args: [],
        checkCommand: "test -x '" + d.command + "'", installer: { kind: "manual", source: "manual", executable: d.command, binaryPath: d.command },
        startupTimeout: d.timeout, initializationOptions: d.init,
        rootUri: (uri, context) => this.projectRootFor(uri, context),
      });
    }

    // After the project files changed (a build, or fresh project metadata) tell the running servers through
    // workspace/didChangeWatchedFiles — the terminal has no file watcher: JDT LS reloads .classpath/.project of the imported
    // project, kotlin-language-server re-reads kls-classpath.sh when a build file changed (android-env.sh touches it because
    // KLS caches the classpath by the build file's mtime). Then the active file is re-attached so the server sees it fresh.
    // `created` = the files were just created (fresh project): Created events make JDT LS import the folder.
    async refreshServers(project, created = false) {
      const lsp = acode.require("lsp");
      const cm = lsp && lsp.clientManager;
      if (!cm || typeof cm.getActiveClients !== "function" || !this._lspIds) return 0;
      const type = created ? 1 : 2; // 1 = Created, 2 = Changed
      const changes = [];
      for (const name of [".project", ".classpath", "build.gradle", "build.gradle.kts"]) {
        const url = joinUrl(project.url, name);
        if (await this.exists(url)) changes.push({ uri: url, type });
      }
      if (!changes.length) return 0;
      let n = 0;
      for (const st of cm.getActiveClients()) {
        if (!st || !st.client || !this._lspIds.includes(st.server?.id) || st.server.languages[0] === "xml") continue;
        try {
          st.client.notification("workspace/didChangeWatchedFiles", { changes });
          n++;
        } catch (e) {
          console.error("[gradle-android-builder] refreshServers:", st.server?.id, e);
        }
      }
      if (n) this.relaunchActiveFile();
      await this.debugLog(`refreshServers ${project.name}: notified ${n} server(s), type ${type}`);
      return n;
    }

    // Hard reset from the plugin settings ("Language servers" → Restart servers): same calls as Acode's server settings
    // page when the user flips "Enabled"
    // (the disabled update stops the managed bridge process, the override keeps the server enabled), then the clients are
    // disposed explicitly and the active file reconnects once the old bridge is gone.
    async restartServers() {
      const lsp = acode.require("lsp");
      if (!lsp || typeof lsp.upsert !== "function" || !this._lspDefs) return 0;
      const s = this.settings;
      const cm = lsp.clientManager;
      let n = 0;
      for (const d of this._lspDefs) {
        if (!s[d.key]) continue;
        try {
          if (lsp.servers && typeof lsp.servers.update === "function") {
            lsp.servers.update(d.id, (current) => ({ ...current, enabled: false }));
            lsp.servers.update(d.id, (current) => ({ ...current, enabled: true }));
          } else {
            const def = this.lspDefinition(d);
            lsp.upsert({ ...def, enabled: false });
            lsp.upsert(def);
          }
          this.setServerOverride(d.id, { enabled: true });
          n++;
        } catch (e) {
          console.error("[gradle-android-builder] restartServers:", d.id, e);
        }
      }
      if (typeof lsp.stopManagedServer === "function") for (const d of this._lspDefs) if (s[d.key]) lsp.stopManagedServer(d.id);
      if (cm && typeof cm.disposeServer === "function") for (const d of this._lspDefs) if (s[d.key]) await cm.disposeServer(d.id);
      if (n) {
        await sleep(1500); // let the stopped bridge processes go before the file reconnects
        this.relaunchActiveFile();
        window.toast(`Language servers restarted (${n})`, 3000);
      }
      return n;
    }

    // Wrap requestInner of a client (the same technique Acode uses for `initialize`): the promise of every
    // textDocument/completion request passes through plainTextImports. Applied once per client instance.
    patchCompletion(client) {
      try {
        if (typeof client.requestInner !== "function" || client.__gabImports) return;
        const orig = client.requestInner.bind(client);
        client.requestInner = (method, params, mapped) => {
          const req = orig(method, params, mapped);
          if (method === "textDocument/completion" && req && req.promise) req.promise = req.promise.then(plainTextImports, (e) => Promise.reject(e));
          return req;
        };
        client.__gabImports = true;
      } catch (e) {
        console.error("[gradle-android-builder] patchCompletion:", e);
      }
    }

    // Re-configure the language servers of the active file (Acode's own "restart LSP"): the clients are created again at
    // once, open documents are re-sent. Only for files the plugin's servers handle (optionally one language only).
    relaunchActiveFile(only = null) {
      try {
        const lang = this.languageOf(editorManager.activeFile?.uri);
        if (lang && (!only || lang === only) && typeof editorManager.restartLsp === "function") editorManager.restartLsp();
      } catch (e) {}
    }

    languageOf(uri) {
      if (typeof uri !== "string") return null;
      return { java: "java", kt: "kotlin", xml: "xml" }[uri.split(".").pop()] || null;
    }

    // Acode disposes an idle client (and stops its server) 15 s after the last of its files closed; with the shared
    // per-language servers a longer grace keeps them warm while the user switches projects and files.
    setClientIdleGrace() {
      try {
        const cm = acode.require("lsp")?.clientManager;
        if (cm && typeof cm.setOptions === "function") cm.setOptions({ clientIdleGracePeriodMs: 5 * 60 * 1000 });
      } catch (e) {}
    }

    // Safety net for a client that never comes up. Typical case: Acode's own LSP dialog "Restart server" stops the
    // bridge process and immediately re-attaches the file — the new client connects to the dying bridge, then keeps
    // reconnecting to its dead port and stays "pending" until the 120 s startup timeout (no server until the project is
    // reopened). Detected by: the active file has no client of its server 60 s (Kotlin: 90 s) after activation AND the
    // bridge port from the axs port file does not answer. Then the stuck client is aborted (disposeServer) and the
    // file re-attached, which starts a fresh bridge. Checked every 5 s while the file stays active; once per URI per 5 min.
    watchActiveFile() {
      const uri = editorManager.activeFile?.uri;
      const lang = this.languageOf(uri);
      if (!lang || !this.settings["lsp" + cap(lang)]) return;
      const now = Date.now();
      this._watched = this._watched || new Map();
      if ((this._watched.get(uri) || 0) + 5 * 60 * 1000 > now) return;
      this._watched.set(uri, now);
      const id = "gradle-android-builder-" + lang;
      const need = lang === "kotlin" ? 90000 : 60000;
      const t0 = Date.now();
      const timer = setInterval(async () => {
        if (editorManager.activeFile?.uri !== uri) return clearInterval(timer);
        const cm = acode.require("lsp")?.clientManager;
        if (!cm || typeof cm.getActiveClients !== "function") return clearInterval(timer);
        if (cm.getActiveClients().some((st) => st && st.server?.id === id)) return clearInterval(timer);
        if (Date.now() - t0 < need) return;
        clearInterval(timer);
        let dead = false;
        try {
          dead = await this.bridgeDead(lang, id);
        } catch (e) {}
        if (!dead) return; // bridge answers: still initializing legitimately (startupTimeout applies)
        await this.debugLog(`${lang}: no client ${Math.round((Date.now() - t0) / 1000)} s after activation, bridge port dead -> abort the stuck client and re-attach`);
        try {
          if (typeof cm.disposeServer === "function") await cm.disposeServer(id);
        } catch (e) {}
        this.relaunchActiveFile();
      }, 5000);
    }

    // JDT LS does NOT import the folders of initialize.workspaceFolders (only rootUri, which Acode clears in this mode),
    // but it imports folders announced through workspace/didChangeWorkspaceFolders — and Acode sends that itself only
    // for folders added after the start. So as soon as a Java client is up, the plugin re-announces every folder the
    // client knows (client.workspace.getWorkspaceFolders(); duplicates are ignored by JDT LS). A document opened
    // BEFORE the import stays bound to the fallback project even after didChange, so the active Java file is re-opened
    // (editorManager.restartLsp) once the import is done. kotlin-language-server and LemMinX read the initial folders
    // themselves. Polled every 1.5 s; also patches the Java/Kotlin clients for the import fix (plainTextImports).
    superviseClients() {
      try {
        const cm = acode.require("lsp")?.clientManager;
        if (!cm || typeof cm.getActiveClients !== "function") return;
        this._folders = this._folders || new WeakMap(); // java client -> folders already announced
        this._patched = this._patched || new WeakSet(); // clients whose completion responses are rewritten
        for (const st of cm.getActiveClients()) {
          if (!st || !st.client) continue;
          const id = st.server?.id || "";
          if (/-(java|kotlin)$/.test(id) && !this._patched.has(st.client)) {
            this._patched.add(st.client);
            this.patchCompletion(st.client);
          }
          if (id !== "gradle-android-builder-java") continue;
          const ws = st.client.workspace;
          const folders = (ws && typeof ws.getWorkspaceFolders === "function" && ws.getWorkspaceFolders()) || [];
          let known = this._folders.get(st.client);
          if (!known) this._folders.set(st.client, (known = new Set()));
          const fresh = folders.filter((f) => f && !known.has(f));
          if (!fresh.length) continue;
          for (const f of fresh) known.add(f);
          st.client.notification("workspace/didChangeWorkspaceFolders", { event: { added: fresh.map((uri) => ({ uri, name: basename(uri) || uri })), removed: [] } });
          this.debugLog(`java client: announced workspace folders ${fresh.join(", ")}`);
          setTimeout(() => this.relaunchActiveFile("java"), 2500);
        }
      } catch (e) {
        console.error("[gradle-android-builder] superviseClients:", e);
      }
    }

    // The axs bridge of a server answers GET /status on the port written to <dataDir>/public/.axs/lsp_ports/<binary>_<serverId>
    // (Acode's own server stats use the same endpoint). No port file = never started (nothing stuck); a port that does
    // not answer = the bridge is gone while a client may still be trying it.
    async bridgeDead(lang, id) {
      const dataDir = await this.dataDir();
      if (!dataDir) return false;
      const bin = { java: "jdtls", kotlin: "kotlin-language-server", xml: "lemminx" }[lang];
      const port = ((await this.readText(joinUrl(dataDir, `.axs/lsp_ports/${bin}_${id}`))) || "").trim();
      if (!/^\d+$/.test(port)) return false;
      try {
        const ctl = new AbortController();
        const timer = setTimeout(() => ctl.abort(), 1500);
        const res = await fetch(`http://127.0.0.1:${port}/status`, { signal: ctl.signal });
        clearTimeout(timer);
        return !res.ok;
      } catch (e) {
        return true;
      }
    }

    setServerOverride(id, partial) {
      try {
        const settings = acode.require("settings");
        if (!settings || !settings.value) return false;
        const lsp = { ...(settings.value.lsp || {}) };
        lsp.servers = { ...(lsp.servers || {}) };
        lsp.servers[id] = { ...(lsp.servers[id] || {}), ...partial };
        settings.value.lsp = lsp;
        settings.update({ lsp }, false);
        return true;
      } catch (e) {
        return false;
      }
    }

    enabledLanguages() {
      const s = this.settings;
      return ["lspJava:java", "lspKotlin:kotlin", "lspXml:xml"].map((p) => p.split(":")).filter(([k]) => s[k]).map(([, v]) => v);
    }

    // Languages (of the given keys, default: the switched-on ones) whose server binary is missing in the environment.
    // Unknown when the environment is not reachable from the app's file API (custom directory): treated as installed.
    async missingLanguages(keys) {
      const map = { lspJava: "java", lspKotlin: "kotlin", lspXml: "xml" };
      const s = this.settings;
      if (!keys) keys = Object.keys(map).filter((k) => s[k]);
      if (s.envDir && s.envDir.trim()) return [];
      const dir = window.cordova?.file?.dataDirectory;
      if (typeof dir !== "string" || !/^file:/i.test(dir)) return [];
      const bin = { java: "jdtls", kotlin: "kotlin-language-server", xml: "lemminx" };
      const missing = [];
      for (const k of keys) {
        const lang = map[k];
        if (!lang || missing.includes(lang)) continue;
        if (!(await this.exists(joinUrl(dir, `.android-build-env/lsp/bin/${bin[lang]}`)))) missing.push(lang);
      }
      return missing;
    }

    // Installs the given languages in the terminal (the `lsp` pseudo-task of android-env.sh) and calls onPrepared once the
    // script reports readiness; false when nothing to install or no project is open (then the next build installs).
    async installLanguages(langs, onPrepared) {
      if (!langs || !langs.length) return false;
      const project = this.currentProject();
      if (!project) {
        window.toast(`The ${langs.join(", ")} language server${langs.length > 1 ? "s" : ""} will be installed on the next build`, 4000);
        return false;
      }
      window.toast(`Installing the ${langs.join(", ")} language server${langs.length > 1 ? "s" : ""} in the terminal…`, 4000);
      await this.run(project, "lsp", { ANDROID_LSP: langs.join(" ") }, onPrepared);
      return true;
    }

    // A language switch changed: on = the server is registered (and installed when missing, restart after that),
    // off = the server is unregistered (stopped); the remaining enabled servers are restarted in both cases.
    async languageServerToggled(key, on) {
      this.registerLanguageServers();
      const restart = () => this.restartServers();
      if (!on) return restart();
      const missing = await this.missingLanguages([key]);
      if (!missing.length) return restart();
      await this.installLanguages(missing, restart);
    }

    // Settings → "Restart language servers": install what the switched-on languages lack, then restart them.
    async restartLanguageServers() {
      const keys = ["lspJava", "lspKotlin", "lspXml"].filter((k) => this.settings[k]);
      if (!keys.length) return window.toast("Switch on a language first", 3000);
      const missing = await this.missingLanguages(keys);
      if (missing.length) return this.installLanguages(missing, () => this.restartServers());
      return this.restartServers();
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
          await this.ensureDir(joinUrl(dir, s));
          dir = joinUrl(dir, s);
        }
        const name = segs[segs.length - 1];
        const fileUrl = joinUrl(dir, name);
        if (typeof f.content === "string") {
          await this.writeText(fileUrl, f.content);
        } else {
          await this.ensureFile(fileUrl);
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
        // The project is complete at this point; the language server metadata is a bonus and must never be reported as a failed creation.
        await this.ensureLspFiles({ url: dir, path: urlToPath(dir), name }).catch((e) => console.error("[gradle-android-builder] ensureLspFiles:", e));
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

    async run(project, task, env = {}, onPrepared = null) {
      const script = await this.scriptPath();
      if (!script) return;
      const s = this.settings;
      const parts = [];
      if (s.envDir && s.envDir.trim()) parts.push(`ANDROID_BUILD_ENV=${q(s.envDir.trim())}`);
      const stamp = String(Date.now());
      env = { ...(env || {}), ANDROID_LSP_STAMP: stamp };
      if (!(env || {}).ANDROID_LSP_REMOVE) env.ANDROID_LSP = env.ANDROID_LSP || this.selectedLanguages(); // builds install what is missing
      // ANDROID_LSP is passed even when empty (every language switched off): then the script leaves the project files alone
      for (const [k, v] of Object.entries(env)) if (v !== undefined && v !== null && (`${v}`.trim() || k === "ANDROID_LSP")) parts.push(`${k}=${q(`${v}`.trim())}`);
      parts.push("sh", q(script), q(project.path), q(task));
      if (s.extraArgs && s.extraArgs.trim()) parts.push(s.extraArgs.trim());
      const cmd = parts.join(" ");
      const released = s.lspStopOnBuild && !(env || {}).ANDROID_LSP_REMOVE ? await this.releaseServersForBuild() : 0;
      this.whenPrepared(project, stamp, onPrepared || (() => this.afterBuild(project, released > 0)));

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
        cb: (key, value) => {
          if (key === "newProject") return plugin.newProject();
          if (key === "lspRestart") return plugin.restartLanguageServers();
          plugin.saveSetting(key, value);
          if (/^lsp(Java|Kotlin|Xml)$/.test(key)) return plugin.languageServerToggled(key, value);
        },
      },
    );
    acode.setPluginUnmount(PLUGIN_ID, () => plugin.destroy());
  }
})();
