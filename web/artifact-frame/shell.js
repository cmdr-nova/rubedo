// The artifact document: shows an artifact's page in a browser that reached
// its daemon by pairing. `albedo web` serves artifact pages itself, from
// /frame/. A static site has no server to do that, so the app frames this
// document, sandboxed, and answers its requests for the artifact's files over
// the paired connection (robot-docs/artifacts.md).
//
// The web build bundles this file with its module lexer into one classic
// script and writes it inline into `artifact-frame/index.html`
// (vite.config.ts). A frame inside the page loads that same script again, so
// it keeps no other dependency and loads nothing else.
//
// The page's own addresses mean nothing here: this document's address is the
// site's, not the artifact's. So every way a page names one of its files is
// answered from the app instead: markup, attributes set later, stylesheets,
// module imports, fetch and XMLHttpRequest.
import { init as lexer, parse } from 'es-module-lexer/minimal/js';

// This script's own text, which a frame inside the page runs as well.
const SOURCE = document.currentScript?.textContent ?? '';
// The one-use token this document shows its parent to be served: written on
// the script by the shell that made a frame inside a page, or put after `#`
// in the address by the app.
const TOKEN =
  document.currentScript?.dataset.albedoSetup ?? location.hash.slice(1);

/** A token no other document can guess. */
function fresh() {
  const bytes = crypto.getRandomValues(new Uint8Array(16));
  return Array.from(bytes, (byte) => byte.toString(16).padStart(2, '0')).join(
    '',
  );
}

function shell() {
  'use strict';
  // The sandbox gives this document an origin of its own. Without it the
  // artifact would run as the app, so do nothing.
  if (window.origin !== 'null' || window.parent === window || !TOKEN) return;

  // A made-up origin to resolve the artifact's references against.
  const ORIGIN = 'https://artifact.invalid';
  // Where the browser resolves this document's relative addresses.
  const HOST = new URL('.', document.baseURI);
  /** The attributes that name a file to load. */
  const NAMES = ['src', 'href', 'poster', 'data', 'srcset'];
  const SELECTOR = NAMES.map((name) => `[${name}]`).join(',');
  const calls = new Map();
  let port;
  let count = 0;
  /** `/frame/{id}.{key}/`: every file of this artifact is below it. */
  let root = '';
  /** The folder of the page shown, which its relative references start from. */
  let folder = '';

  function ask(method, path, body) {
    return new Promise((resolve) => {
      const id = ++count;
      calls.set(id, resolve);
      port.postMessage({ id, method, path, body });
    });
  }

  /** The artifact file a reference names, or null for any other address. */
  function artifactPath(reference, from = folder) {
    if (typeof reference !== 'string' || !reference) return null;
    if (reference.startsWith('#')) return null;
    let url;
    try {
      if (!/^[a-z][a-z0-9+.-]*:/i.test(reference)) {
        url = new URL(reference, ORIGIN + from);
      } else {
        // An address the page built from this document's own, such as
        // `new URL('./x', location.href)`.
        const built = new URL(reference);
        if (
          built.origin !== HOST.origin ||
          !built.pathname.startsWith(HOST.pathname)
        )
          return null;
        const rest = built.pathname.slice(HOST.pathname.length);
        url = built.pathname.startsWith(root)
          ? new URL(built.pathname + built.search, ORIGIN)
          : new URL(rest + built.search, ORIGIN + from);
      }
    } catch {
      return null;
    }
    if (url.origin !== ORIGIN || !url.pathname.startsWith(root)) return null;
    return url.pathname + url.search;
  }

  const folderOf = (path) => path.replace(/[^/]*(\?.*)?$/, '');
  const text = (reply) => new TextDecoder().decode(reply.body);

  // Each file is fetched once and kept as an address this document can load.
  // The page may still use any address it was given, so none is let go
  // while the document lives, and past these limits a file is refused
  // instead. A version holds up to 2,000 files and 64 MiB, and a file can be
  // kept both as itself and rewritten as a stylesheet or module, so a page
  // that loads all of its files fits.
  const CACHE = { entries: 4096, bytes: 128 * 1024 * 1024 };
  const loads = new Map();
  let kept = 0;
  const addresses = [];
  function once(kind, path, make) {
    const key = kind + ' ' + path;
    if (!loads.has(key)) {
      if (loads.size >= CACHE.entries) return Promise.resolve(null);
      loads.set(key, make());
    }
    return loads.get(key);
  }
  /** A blob address for bytes this document keeps, or null past the limit. */
  function address(body, type) {
    const size = typeof body === 'string' ? body.length * 3 : body.byteLength;
    if (kept + size > CACHE.bytes) return null;
    kept += size;
    const url = URL.createObjectURL(new Blob([body], { type }));
    addresses.push(url);
    return url;
  }

  function fileUrl(path) {
    return once('file', path, async () => {
      const reply = await ask('GET', path);
      return reply.status === 200 ? address(reply.body, reply.type) : null;
    });
  }

  // An @import of a quoted address or of url(), and any other url() around
  // a quoted or bare address.
  const STYLE_REFERENCES =
    /@import\s+(?:url\(\s*(?:"([^"]*)"|'([^']*)'|([^'")\s]+))\s*\)|"([^"]*)"|'([^']*)')|url\(\s*(?:"([^"]*)"|'([^']*)'|([^'")\s]+))\s*\)/g;

  /**
   * Which file waits for which, for files that get their address only once
   * the files they import have theirs. An import that closes a cycle would
   * wait for itself, so `depend` refuses it.
   */
  const waits = new Map();
  function reaches(from, to, seen = new Set()) {
    if (from === to) return true;
    if (seen.has(from)) return false;
    seen.add(from);
    for (const next of waits.get(from) ?? [])
      if (reaches(next, to, seen)) return true;
    return false;
  }
  /** Records that `file` waits for `on`, or false when that would be a cycle. */
  function depend(file, on) {
    if (reaches(on, file)) return false;
    if (!waits.has(file)) waits.set(file, new Set());
    waits.get(file).add(on);
    return true;
  }

  /**
   * Stylesheet text with the artifact files it names loaded. `sheet` is the
   * file the text came from, or null for a style element or attribute.
   */
  async function styles(source, from, sheet = null) {
    const found = [...source.matchAll(STYLE_REFERENCES)];
    const loaded = await Promise.all(
      found.map((match) => {
        const imported = match.slice(1, 6).find((one) => one !== undefined);
        const path = artifactPath(
          imported ?? match.slice(6).find((one) => one !== undefined),
          from,
        );
        if (!path) return null;
        if (imported === undefined) return fileUrl(path);
        // The browser ignores an import that closes a cycle. So does this.
        if (sheet && !depend('style ' + sheet, 'style ' + path)) return null;
        return stylesheetUrl(path);
      }),
    );
    let at = 0;
    return source.replace(STYLE_REFERENCES, (whole) => {
      const url = loaded[at++];
      if (!url) return whole;
      return whole.startsWith('@') ? `@import url("${url}")` : `url("${url}")`;
    });
  }

  function stylesheetUrl(path) {
    return once('style', path, async () => {
      const reply = await ask('GET', path);
      if (reply.status !== 200) return null;
      return address(
        await styles(text(reply), folderOf(path), path),
        'text/css',
      );
    });
  }

  // Modules. A module's blob address exists only once its text is final, so
  // a module whose text names another module's blob address waits for that
  // one, and two modules that import each other could never both be made.
  // Instead each module names the others by a made-up address of its own
  // file, and an import map, written into the page before any module runs,
  // sends each made-up address to that module's blob. A module's text is
  // then final before those it imports are loaded, so modules may import
  // each other in any order, in a cycle too.
  //
  // A page can have only one import map in some browsers, and a map cannot
  // change once modules use it. A module first loaded after the page was
  // written is not in it, so its text names the blob addresses of the modules
  // it imports that the map lacks. Those it waits for, and an import that
  // would close a cycle among them is left as written and fails to load.

  /** The made-up address a module is imported by. */
  const moduleKey = (path) => ORIGIN + path.replaceAll("'", '%27');
  /** Each module path the page's import map names, with its blob address. */
  const mapped = new Map();
  /** Whether the page and its import map are written. */
  let written = false;
  /** Modules loading before the page is written, which it waits for. */
  const early = new Set();

  /** A specifier that names a file rather than a name an import map gives. */
  const named = (specifier) =>
    /^\.{0,2}\//.test(specifier) || /^[a-z][a-z0-9+.-]*:/i.test(specifier);

  /**
   * Module text with the artifact files it imports loaded. `module` is the
   * file the text came from, or null for a module in the page.
   */
  async function modules(source, from, module = null) {
    let imports;
    try {
      [imports] = parse(source);
    } catch {
      // The browser reports the syntax error when it runs the module.
      return source;
    }
    const edits = await Promise.all(
      imports.map(async (entry) => {
        // `import.meta`, and an import whose specifier is computed.
        if (entry.d === -2 || entry.n === undefined || !named(entry.n))
          return null;
        const path = artifactPath(entry.n, from);
        if (!path) return null;
        let target;
        if (entry.a !== -1) {
          // An import with attributes reads a file that imports nothing:
          // a stylesheet for `type: 'css'`, the file itself otherwise.
          const css = /\btype\s*:\s*(['"])css\1/.test(
            source.slice(entry.a, entry.se),
          );
          target = await (css ? stylesheetUrl(path) : fileUrl(path));
        } else if (!written || mapped.has(path)) {
          void moduleUrl(path);
          target = moduleKey(path);
        } else {
          if (module && !depend('module ' + module, 'module ' + path))
            return null;
          target = await moduleUrl(path);
        }
        if (!target) return null;
        // A dynamic import's range holds the quotes of its string.
        const replacement = entry.d === -1 ? target : JSON.stringify(target);
        return [entry.s, entry.e, replacement];
      }),
    );
    let result = source;
    for (const edit of edits.filter(Boolean).reverse())
      result = result.slice(0, edit[0]) + edit[2] + result.slice(edit[1]);
    return result;
  }

  function moduleUrl(path) {
    return once('module', path, () => {
      const made = (async () => {
        const reply = await ask('GET', path);
        if (reply.status !== 200) return null;
        const source = await modules(text(reply), folderOf(path), path);
        return address(source, 'text/javascript');
      })();
      if (!written) {
        early.add(made);
        made.finally(() => early.delete(made));
      }
      return made;
    });
  }

  /**
   * The page's import map: each module loaded so far under its made-up
   * address, and the page's own maps, whose entries that name its files point
   * at their blob addresses. Removes the page's own maps from `parsed`,
   * since some browsers take only the first map of a page.
   */
  async function importMap(parsed) {
    const imports = {};
    const scopes = {};
    const integrity = {};
    for (const element of parsed.querySelectorAll(
      'script[type="importmap" i]',
    )) {
      element.remove();
      let own;
      try {
        own = JSON.parse(element.textContent);
      } catch {
        continue;
      }
      const targets = async (entries) => {
        const out = {};
        for (const [name, target] of Object.entries(entries ?? {})) {
          const path = typeof target === 'string' && artifactPath(target);
          out[name] = path ? ((await moduleUrl(path)) ?? target) : target;
        }
        return out;
      };
      Object.assign(imports, await targets(own.imports));
      // A scope names the address of a module that imports. The page's own
      // modules have blob addresses, so a scope of the page's folders
      // never applies.
      for (const [prefix, entries] of Object.entries(own.scopes ?? {}))
        if (!artifactPath(prefix)) scopes[prefix] = await targets(entries);
      Object.assign(integrity, own.integrity ?? {});
    }
    while (early.size) await Promise.all([...early]);
    for (const [key, made] of loads)
      if (key.startsWith('module ')) {
        const url = await made;
        if (url) mapped.set(key.slice('module '.length), url);
      }
    for (const [path, url] of mapped) imports[moduleKey(path)] = url;
    if (!Object.keys(imports).length && !Object.keys(scopes).length) return;
    const map = parsed.createElement('script');
    map.type = 'importmap';
    map.textContent = JSON.stringify({ imports, scopes, integrity });
    parsed.head.prepend(map);
  }

  /**
   * Where each candidate's address lies in a `srcset` value, as [start, end]
   * offsets. It follows the HTML grammar: an address runs to the next
   * whitespace and may hold commas, a comma that ends it is not part of it,
   * and a comma ends a candidate's descriptors outside parentheses.
   */
  function srcset(value) {
    const found = [];
    const space = (at) => ' \t\n\f\r'.includes(value[at]);
    let at = 0;
    while (at < value.length) {
      while (at < value.length && (space(at) || value[at] === ',')) at++;
      if (at === value.length) break;
      const start = at;
      while (at < value.length && !space(at)) at++;
      let end = at;
      while (end > start && value[end - 1] === ',') end--;
      if (end > start) found.push([start, end]);
      // An address that ended in a comma has no descriptors.
      if (end < at) continue;
      let inside = false;
      for (; at < value.length; at++) {
        if (value[at] === '(') inside = true;
        else if (value[at] === ')') inside = false;
        else if (value[at] === ',' && !inside) break;
      }
    }
    return found;
  }

  /** A `srcset` value with each artifact file it names loaded. */
  async function candidates(value) {
    const ranges = srcset(value);
    const urls = await Promise.all(
      ranges.map(([start, end]) => {
        const path = artifactPath(value.slice(start, end));
        return path ? fileUrl(path) : null;
      }),
    );
    let written = value;
    for (let index = ranges.length - 1; index >= 0; index--) {
      const [start, end] = ranges[index];
      if (urls[index])
        written = written.slice(0, start) + urls[index] + written.slice(end);
    }
    return written;
  }

  // The browser's own setters, kept before the page can reach them.
  const setAttribute = Element.prototype.setAttribute;

  /**
   * The page each frame inside the page is to show, by the one-use token its
   * document carries. A frame keeps its window when it navigates, so a
   * document from anywhere can come to be in it. Only the document this
   * shell wrote there knows its token. A frame in parsed markup is a new
   * element once the page is written, so the token, not the element, is
   * the key.
   */
  const nested = new Map();

  /** A frame that shows another file of the artifact, as this document does. */
  function nest(frame, path) {
    // A token for the document the frame had is no longer needed.
    const before = /data-albedo-setup="(\w+)"/.exec(
      frame.getAttribute('srcdoc') ?? '',
    );
    if (before) nested.delete(before[1]);
    const token = fresh();
    nested.set(token, path);
    frame.removeAttribute('src');
    setAttribute.call(
      frame,
      'srcdoc',
      `<!doctype html><script data-albedo-setup="${token}">${SOURCE}<\/script>`,
    );
  }

  /** The newest assignment the page made to each element's attributes. */
  const assigned = new WeakMap();

  /**
   * Loads the artifact file an attribute names and points the attribute at
   * it. False when the value names something else, which the browser loads
   * itself.
   *
   * The page's own assignment (`explicit`) installs its result. A change
   * seen afterwards, such as markup added later or the result of an earlier
   * rewrite, is only reconciled: the attribute is written when the result
   * differs from it and it still holds the value that was rewritten. A
   * `srcset` with a missing candidate keeps that candidate, so writing it
   * back regardless would be seen as another change, without end.
   */
  function point(element, name, value, explicit) {
    if (!NAMES.includes(name) || typeof value !== 'string') return false;
    // A link goes somewhere when followed. It loads nothing now.
    if (element.matches('a, area')) return false;
    let result;
    if (name === 'srcset') {
      if (
        !srcset(value).some(([start, end]) =>
          artifactPath(value.slice(start, end)),
        )
      )
        return false;
      result = candidates(value);
    } else {
      const path = artifactPath(value);
      if (!path) return false;
      if (element.matches('iframe, frame')) {
        nest(element, path);
        return true;
      }
      const load = element.matches('link[rel~="stylesheet" i]')
        ? stylesheetUrl
        : element.matches(
              'script[type="module" i], link[rel~="modulepreload" i]',
            )
          ? moduleUrl
          : fileUrl;
      result = load(path);
    }
    const names = assigned.get(element) ?? new Map();
    assigned.set(element, names);
    const turn = {};
    if (explicit) names.set(name, turn);
    result.then((written) => {
      // A file that is missing or refused fails to load, as it would from a
      // server, so the page hears of it.
      if (written == null && explicit) written = 'about:invalid';
      if (written == null) return;
      if (explicit) {
        // A later assignment to the same attribute wins.
        if (names.get(name) === turn) setAttribute.call(element, name, written);
        return;
      }
      const now = element.getAttribute(name);
      if (now === value && written !== now)
        setAttribute.call(element, name, written);
    });
    return true;
  }

  /** Points every reference in a piece of markup at its file. */
  function pointAll(scope) {
    const elements = [
      ...(scope.matches?.(SELECTOR) ? [scope] : []),
      ...scope.querySelectorAll(SELECTOR),
    ];
    for (const element of elements)
      for (const name of NAMES)
        if (element.hasAttribute(name))
          point(element, name, element.getAttribute(name), false);
  }

  // A page also names files after it loads: `image.src = './x.png'`.
  Element.prototype.setAttribute = function (name, value) {
    if (point(this, String(name).toLowerCase(), String(value), true)) return;
    return setAttribute.call(this, name, value);
  };
  for (const key of Object.getOwnPropertyNames(window)) {
    if (!/^(HTML|SVG)\w*Element$/.test(key)) continue;
    const prototype = window[key]?.prototype;
    if (!prototype) continue;
    for (const name of NAMES) {
      const property = Object.getOwnPropertyDescriptor(prototype, name);
      if (!property?.set) continue;
      Object.defineProperty(prototype, name, {
        ...property,
        set(value) {
          if (!point(this, name, String(value), true))
            property.set.call(this, value);
        },
      });
    }
  }

  /**
   * Sends a request the page made for one of its files through the app, the
   * same for fetch and XMLHttpRequest. `sent` is any body either one takes.
   */
  async function forward(method, path, sent) {
    const body =
      sent == null || method === 'GET' || method === 'HEAD'
        ? undefined
        : await (sent instanceof Request
            ? sent.arrayBuffer()
            : new Response(sent).arrayBuffer());
    const reply = await ask(method, path, body);
    // A reply to these has no body, whatever the bytes say.
    const empty = [204, 205, 304].includes(reply.status) || method === 'HEAD';
    return { ...reply, body: empty ? new ArrayBuffer(0) : reply.body };
  }

  const nativeFetch = window.fetch.bind(window);
  window.fetch = async (input, init = {}) => {
    const request = input instanceof Request ? input : null;
    const path = artifactPath(request ? request.url : String(input));
    if (!path) return nativeFetch(input, init);
    const method = String(
      init.method ?? request?.method ?? 'GET',
    ).toUpperCase();
    const sent = init.body ?? (request && method !== 'GET' ? request : null);
    const reply = await forward(method, path, sent);
    const empty = [204, 205, 304].includes(reply.status) || method === 'HEAD';
    return new Response(empty ? null : reply.body, {
      status: reply.status,
      headers: { 'content-type': reply.type },
    });
  };

  // An XMLHttpRequest for one of the page's files goes through `forward`
  // too. The reply's bytes are then loaded from a blob by the browser's own
  // request, so the page's response type, events, and progress behave as
  // usual. The reply's status and headers stand in for the blob's.
  const XHR = XMLHttpRequest.prototype;
  const open = XHR.open;
  const send = XHR.send;
  const abort = XHR.abort;
  const readyState = Object.getOwnPropertyDescriptor(XHR, 'readyState').get;
  /** The page's own method and file for a request it opened. */
  const opened = new WeakMap();
  /** Requests sent and not yet answered, which `abort` or `open` cancels. */
  const waiting = new WeakMap();
  /** The reply each request is showing. */
  const replied = new WeakMap();
  XHR.open = function (method, url, ...rest) {
    waiting.get(this)?.cancel();
    replied.delete(this);
    // A synchronous request cannot wait for the app, so it is left alone.
    const path = rest[0] === false ? null : artifactPath(String(url));
    opened.set(
      this,
      path ? { method: String(method).toUpperCase(), path } : null,
    );
    // Opened now, so the page can set a response type before it sends.
    return open.call(this, method, path ? 'data:,' : url, ...rest);
  };
  XHR.send = function (body) {
    const request = opened.get(this);
    if (!request) return send.call(this, body);
    let cancelled = false;
    const turn = { cancel: () => (cancelled = true) };
    waiting.set(this, turn);
    forward(request.method, request.path, body).then((reply) => {
      if (cancelled) return;
      waiting.delete(this);
      // Let go once read, so it is not kept.
      const url = URL.createObjectURL(
        new Blob([reply.body], { type: reply.type }),
      );
      open.call(this, 'GET', url, true);
      replied.set(this, reply);
      this.addEventListener('loadend', () => URL.revokeObjectURL(url), {
        once: true,
      });
      send.call(this);
    });
  };
  XHR.abort = function () {
    const turn = waiting.get(this);
    if (!turn) return abort.call(this);
    // The browser never sent it, so it would report nothing.
    turn.cancel();
    waiting.delete(this);
    abort.call(this);
    for (const type of ['abort', 'loadend'])
      this.dispatchEvent(new ProgressEvent(type));
  };
  /** Replaces a reading of the request with the reply's, once it shows. */
  function stand(name, read) {
    const native = Object.getOwnPropertyDescriptor(XHR, name);
    const own = native.get ? 'get' : 'value';
    Object.defineProperty(XHR, name, {
      ...native,
      [own]: function (...args) {
        const reply = replied.get(this);
        const shown = reply && readyState.call(this) >= 2;
        const original = native.get ?? native.value;
        return shown ? read(reply, ...args) : original.apply(this, args);
      },
    });
  }
  stand('status', (reply) => reply.status);
  stand('statusText', () => '');
  stand('responseURL', () => '');
  stand('getResponseHeader', (reply, name) =>
    String(name).toLowerCase() === 'content-type' ? reply.type : null,
  );
  stand('getAllResponseHeaders', (reply) => `content-type: ${reply.type}\r\n`);

  /** A link to another page of the artifact asks for that page instead. */
  function follow(event) {
    if (event.defaultPrevented || event.button !== 0) return;
    if (event.metaKey || event.ctrlKey || event.shiftKey || event.altKey)
      return;
    const link = event.target?.closest?.('a[href], area[href]');
    if (!link || (link.target && link.target !== '_self')) return;
    const path = artifactPath(link.getAttribute('href'));
    if (!path) return;
    event.preventDefault();
    window.parent.postMessage({ type: 'albedo-artifact-open', path }, '*');
  }

  /** Answers a frame this page holds, the way the app answers this document. */
  function answer(event) {
    const frame = [...document.querySelectorAll('iframe, frame')].find(
      (one) => one.contentWindow === event.source,
    );
    if (!frame) return;
    const data = event.data;
    if (data?.type === 'albedo-artifact-open') {
      if (artifactPath(data.path)) nest(frame, data.path);
      return;
    }
    if (data?.type !== 'albedo-artifact-ready') return;
    const page = nested.get(data.token);
    const reply = event.ports[0];
    if (page === undefined || !reply) return;
    nested.delete(data.token);
    reply.onmessage = async ({ data: request }) => {
      const answered = await ask(request.method, request.path, request.body);
      reply.postMessage({ ...answered, id: request.id }, [answered.body]);
    };
    reply.postMessage({ type: 'albedo-artifact', page });
  }

  /**
   * An entry that is not a page. The browser shows it as it shows any file
   * it is handed, so nothing here depends on what kind it is. What a browser
   * cannot show in place is offered as a download.
   */
  function showFile(page, reply) {
    const url = address(reply.body, reply.type);
    if (!url) {
      document.body.textContent = 'This page could not be loaded.';
      return;
    }
    const file = document.createElement('object');
    file.type = reply.type;
    file.style.cssText = 'max-width:100%;max-height:100%';
    const link = document.createElement('a');
    link.href = url;
    link.download = decodeURIComponent(page.split('?')[0].split('/').pop());
    link.textContent = 'download ' + link.download;
    file.append(link);
    file.addEventListener('load', () => (file.dataset.shown = ''));
    file.data = url;
    document.documentElement.style.height = '100%';
    document.body.style.cssText =
      'margin:0;height:100%;display:grid;place-items:center';
    document.body.append(file);
  }

  async function show(page) {
    const [reply] = await Promise.all([ask('GET', page), lexer()]);
    if (reply.status !== 200) {
      document.body.textContent = 'This page could not be loaded.';
      return;
    }
    if (!/^text\/html\b/i.test(reply.type)) return showFile(page, reply);
    const parsed = new DOMParser().parseFromString(text(reply), 'text/html');
    const jobs = [];
    // Scripts and stylesheets are in place before the page is written, so
    // they run and apply in the page's own order.
    for (const element of parsed.querySelectorAll(SELECTOR)) {
      if (element.matches('a, area')) continue;
      for (const name of NAMES) {
        if (!element.hasAttribute(name)) continue;
        const value = element.getAttribute(name);
        if (element.matches('iframe, frame')) {
          const inner = artifactPath(value);
          if (inner) nest(element, inner);
          continue;
        }
        if (name === 'srcset') {
          jobs.push(
            candidates(value).then((set) =>
              setAttribute.call(element, name, set),
            ),
          );
          continue;
        }
        const path = artifactPath(value);
        if (!path) continue;
        const load = element.matches('link[rel~="stylesheet" i]')
          ? stylesheetUrl
          : element.matches(
                'script[type="module" i], link[rel~="modulepreload" i]',
              )
            ? moduleUrl
            : fileUrl;
        jobs.push(
          load(path).then((url) => {
            if (url) setAttribute.call(element, name, url);
          }),
        );
      }
    }
    for (const element of parsed.querySelectorAll('style'))
      jobs.push(
        styles(element.textContent, folder).then((source) => {
          element.textContent = source;
        }),
      );
    for (const element of parsed.querySelectorAll('[style*="url(" i]'))
      jobs.push(
        styles(element.getAttribute('style'), folder).then((source) =>
          setAttribute.call(element, 'style', source),
        ),
      );
    for (const element of parsed.querySelectorAll(
      'script[type="module" i]:not([src])',
    ))
      jobs.push(
        modules(element.textContent, folder).then((source) => {
          element.textContent = source;
        }),
      );
    await Promise.all(jobs);
    await importMap(parsed);
    written = true;
    const html =
      (parsed.doctype ? '<!doctype html>' : '') +
      parsed.documentElement.outerHTML;
    // Writing the page into this document runs its scripts in order, as a
    // load would. Opening the document drops its listeners, so they are
    // added after. What was set on the window above stays.
    document.open();
    document.addEventListener('click', follow);
    window.addEventListener('message', answer);
    window.addEventListener('pagehide', () => {
      for (const url of addresses.splice(0)) URL.revokeObjectURL(url);
    });
    new MutationObserver((records) => {
      for (const record of records) {
        if (record.type === 'attributes')
          point(
            record.target,
            record.attributeName,
            record.target.getAttribute(record.attributeName) ?? undefined,
            false,
          );
        for (const node of record.addedNodes)
          if (node.nodeType === Node.ELEMENT_NODE) pointAll(node);
      }
    }).observe(document, {
      subtree: true,
      childList: true,
      attributes: true,
      attributeFilter: NAMES,
    });
    document.write(html);
    document.close();
  }

  // This document makes the channel and hands one end to its parent with its
  // token, so what answers on it is the parent that wrote this document.
  const channel = new MessageChannel();
  port = channel.port1;
  let page = null;
  port.onmessage = ({ data }) => {
    if (page === null) {
      if (data?.type !== 'albedo-artifact') return;
      page = String(data.page);
      root = page.split('/').slice(0, 3).join('/') + '/';
      folder = folderOf(page);
      void show(page);
      return;
    }
    const done = calls.get(data.id);
    calls.delete(data.id);
    done?.(data);
  };
  window.parent.postMessage(
    { type: 'albedo-artifact-ready', token: TOKEN },
    '*',
    [channel.port2],
  );
}

shell();
