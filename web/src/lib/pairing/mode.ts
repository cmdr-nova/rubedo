// The same files serve two ways. `albedo web` marks the page it serves, and
// that page talks to the daemon behind it. Served from anywhere else, the page
// reaches a daemon by pairing.
/** True on a page that `albedo web` did not serve, before and after it pairs. */
export const paired =
  typeof document !== 'undefined' &&
  !document.querySelector('meta[name="albedo-gateway"]');
