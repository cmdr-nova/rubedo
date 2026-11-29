// An artifact's page in a browser that reached its daemon by pairing. `albedo
// web` serves these pages itself, from /frame/. A static site cannot, so the
// app frames /artifact-frame/, sandboxed, and answers that document's
// requests for the artifact's files here (robot-docs/artifacts.md).
import { apiFetch } from './transport';

/**
 * The static document that shows an artifact's page, at a folder's address.
 * Cloudflare Pages moves `/name.html` to `/name` and then applies the
 * site-wide headers, which forbid framing; a folder's address is final on
 * every host (robot-docs/web.md#deploy-the-static-site).
 */
export const FRAME_SHELL = '/artifact-frame/';

/** `/frame/{id}.{key}/`: every file of one artifact is below it. */
export function frameRoot(artifact: { id: string; key: string }): string {
  return `/frame/${artifact.id}.${artifact.key}/`;
}

/**
 * The daemon address for a request an artifact's page makes, or null when the
 * page may not make it. The page is untrusted: it reads its own files and
 * saves its own state and errors, as `albedo web` allows, and reaches nothing
 * else on the daemon.
 */
export function frameRequest(
  root: string,
  method: string,
  path: unknown,
): string | null {
  if (typeof path !== 'string' || !path.startsWith(root)) return null;
  const pathname = path.split('?')[0];
  // No segment may step out of the artifact's folder, written plainly or escaped.
  if (/%(2e|2f|5c)/i.test(pathname) || pathname.includes('\\')) return null;
  const segments = pathname.slice(root.length).split('/');
  if (segments.some((segment) => segment === '.' || segment === '..'))
    return null;
  if (segments.slice(0, -1).includes('')) return null;
  const saves = /\/\.albedo\/(state|errors)$/.test(pathname);
  if (method !== 'GET' && method !== 'HEAD' && !(method === 'POST' && saves))
    return null;
  // The connection to the daemon takes no `#`, `?`, or `%` in a path, even
  // escaped (native/iroh/src/routes.rs). A file whose name holds one is read
  // by name from the daemon's file selector instead, with each segment
  // decoded once. The page's own query is dropped, so it cannot add a name.
  const [version, ...name] = segments;
  if (name.length && name[0] !== '.albedo') {
    let decoded: string[];
    try {
      decoded = name.map((segment) => decodeURIComponent(segment));
    } catch {
      return null;
    }
    if (decoded.some((segment) => /[#?%]/.test(segment))) {
      if (decoded.some((segment) => /[/\\]/.test(segment))) return null;
      const file = decoded.join('/');
      const query = new URLSearchParams({
        name: file.endsWith('/') ? `${file}index.html` : file,
      });
      // A space as %20, which every query decoder reads the same way.
      return `/api/extensions/artifacts${root}${version}/.albedo/file?${String(query).replaceAll('+', '%20')}`;
    }
  }
  // The connection to the daemon takes these characters of a file name only
  // when they are escaped (native/iroh/src/routes.rs).
  const escaped = pathname.replace(
    /[!$&'()*,;=[\]]/g,
    (character) =>
      `%${character.charCodeAt(0).toString(16).toUpperCase().padStart(2, '0')}`,
  );
  // A folder means its index.html, as the daemon reads it. The connection
  // takes no address that ends in a slash.
  const file = escaped.endsWith('/') ? `${escaped}index.html` : escaped;
  return `/api/extensions/artifacts${file}${path.slice(pathname.length)}`;
}

type Ask = { id: number; method: string; path: unknown; body?: ArrayBuffer };

/** Answers the page's requests on `port` until it is closed. */
export function serveFrame(port: MessagePort, root: string) {
  port.onmessage = async (event: MessageEvent<Ask>) => {
    const { id, path, body } = event.data;
    const method = String(event.data.method);
    const target = frameRequest(root, method, path);
    let status = 403;
    let type = 'text/plain';
    let bytes = new ArrayBuffer(0);
    if (target) {
      try {
        const response = await apiFetch(target, {
          method,
          body: method === 'POST' ? body : undefined,
        });
        status = response.status;
        type = response.headers.get('content-type') ?? type;
        bytes = await response.arrayBuffer();
      } catch {
        status = 502;
      }
    }
    port.postMessage({ id, status, type, body: bytes }, [bytes]);
  };
}
