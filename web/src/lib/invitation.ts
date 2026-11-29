export type InvitationTarget = {
  endpointID: string;
  name?: string;
  expiresAt?: number;
};

export function takeInvitation(): string | null {
  const fragment = new URLSearchParams(location.hash.slice(1));
  if (!fragment.has('pair')) return null;
  history.replaceState(history.state, '', location.pathname + location.search);
  return fragment.get('pair');
}

/**
 * The part of a computer's ID people compare across two screens, grouped in
 * fours. `albedo pair` prints the same grouping.
 */
export function computerID(endpointID: string): string {
  return endpointID.slice(0, 12).replace(/(.{4})(?=.)/g, '$1 ');
}

/** The invitation in pasted text: a whole link, or the part after `#`. */
export function pastedInvitation(text: string): string | null {
  const pasted = text.trim();
  const fragment = pasted.includes('#')
    ? pasted.slice(pasted.indexOf('#') + 1)
    : pasted;
  return new URLSearchParams(fragment).get('pair') || null;
}

// These display labels identify a browser and OS without retaining its raw user agent.
export function browserGrantName(agent: string): string | undefined {
  const browsers: [RegExp, string][] = [
    [/Edg(?:A|iOS)?\//, 'Edge'],
    [/Firefox\/|FxiOS\//, 'Firefox'],
    [/Chrome\/|CriOS\//, 'Chrome'],
    [/Safari\//, 'Safari'],
  ];
  const platforms: [RegExp, string][] = [
    [/iPad/, 'iPad'],
    [/iPhone/, 'iPhone'],
    [/Android/, 'Android'],
    [/Windows/, 'Windows'],
    [/Macintosh/, 'Mac'],
    [/CrOS/, 'ChromeOS'],
    [/Linux/, 'Linux'],
  ];
  const family = browsers.find(([pattern]) => pattern.test(agent))?.[1];
  const platform = platforms.find(([pattern]) => pattern.test(agent))?.[1];
  return family && platform ? `${family} on ${platform}` : family;
}
