// The same files serve two ways. `albedo web` marks the page it serves, and
// that page talks to the daemon behind it. Served from anywhere else, the page
// reaches a daemon by pairing.
export const hosted =
  typeof document !== 'undefined' &&
  !document.querySelector('meta[name="albedo-gateway"]');
