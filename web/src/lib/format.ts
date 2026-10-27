const units: [Intl.RelativeTimeFormatUnit, number][] = [
  ['year', 31536000],
  ['month', 2592000],
  ['week', 604800],
  ['day', 86400],
  ['hour', 3600],
  ['minute', 60],
];

/** "4m", "2h", "3d": short enough for a list row. */
export function ago(iso: string | null, now = Date.now()): string {
  if (!iso) return '';
  const seconds = Math.max(0, (now - Date.parse(iso)) / 1000);
  if (seconds < 45) return 'now';
  for (const [unit, size] of units) {
    if (seconds >= size) return `${Math.floor(seconds / size)}${unit === 'month' ? 'mo' : unit[0]}`;
  }
  return `${Math.round(seconds / 60)}m`;
}

/** The workspace's last folder, with home shown as ~ and a remote host before it. */
export function place(workspace: string): string {
  const remote = /^(?:[^/@]+@)?([^/:~][^/:]*):(\/.*)$/.exec(workspace);
  if (remote) return `${remote[1]}:${place(remote[2])}`;
  const trimmed = workspace.replace(/\/+$/, '');
  if (/^\/(Users|home)\/[^/]+$/.test(trimmed)) return '~';
  return trimmed.split('/').pop() || trimmed;
}

/** The full path with the home folder shortened to ~. */
export function homePath(workspace: string): string {
  return workspace.replace(/^\/(Users|home)\/[^/]+(?=\/|$)/, '~');
}

export type MatchRank = [number, number, number];

export function compareRank(a: MatchRank, b: MatchRank): number {
  return b[0] - a[0] || b[1] - a[1] || b[2] - a[2];
}

export function searchKey(s: string): string {
  return s.toLowerCase().replace(/[\s\-_.:/]+/g, '');
}

/** Splits a query into lowercase separator-folded search words. */
export function searchWords(query: string): string[] {
  return query
    .trim()
    .split(/\s+/)
    .map(searchKey)
    .filter(Boolean);
}

interface Token {
  start: number;
  text: string;
}

function tokensOf(field: string): Token[] {
  const out: Token[] = [];
  const re = /[a-z0-9]+/g;
  let m: RegExpExecArray | null;
  while ((m = re.exec(field)) !== null) {
    out.push({ start: m.index, text: m[0] });
  }
  return out;
}

function matchWord(qw: string, rawField: string): { rank: MatchRank; hits: number[] } | null {
  const fl = rawField.toLowerCase();
  const tokens = tokensOf(fl);
  if (!tokens.length) return null;
  const spaceWords = fl.trim().split(/\s+/).filter(Boolean).length;
  const folded = tokens.map((t) => t.text).join('');
  const foldedHits: number[] = [];
  for (const t of tokens) {
    for (let i = 0; i < t.text.length; i++) foldedHits.push(t.start + i);
  }

  // Tier 5: Exact match on whole folded field.
  if (folded === qw) {
    return { rank: [5, 2, 100], hits: foldedHits };
  }

  // Tier 4: Prefix of whole folded field, or exact/prefix of a single token.
  if (folded.startsWith(qw)) {
    return { rank: [4, 2, 100], hits: foldedHits.slice(0, qw.length) };
  }
  for (let wi = 0; wi < tokens.length; wi++) {
    const { start, text } = tokens[wi];
    if (text === qw) {
      return {
        rank: [4, wi === 0 ? 2 : 1, 95 - wi],
        hits: Array.from({ length: qw.length }, (_, i) => start + i),
      };
    }
    if (text.startsWith(qw)) {
      return {
        rank: [4, wi === 0 ? 2 : 1, 85 - wi],
        hits: Array.from({ length: qw.length }, (_, i) => start + i),
      };
    }
  }

  // Tier 3: Contiguous word-prefix chain / initials across tokens of an
  // identifier/path (spaceWords === 1) or a 2-word label (spaceWords === 2).
  if (spaceWords <= 2 && qw.length >= 2 && tokens.length >= 2) {
    const maxSkip = spaceWords === 1 && tokens.length <= 5 ? 1 : 0;
    const chain = (startTi: number, qi: number, ti: number, skips: number): { score: number; hits: number[] } | null => {
      if (qi === qw.length) return { score: 78 - startTi * 2 - skips * 8, hits: [] };
      if (ti >= tokens.length) return null;
      const { start, text } = tokens[ti];
      let best: { score: number; hits: number[] } | null = null;
      const maxL = Math.min(text.length, qw.length - qi);
      for (let L = maxL; L >= 1; L--) {
        if (text.slice(0, L) === qw.slice(qi, qi + L)) {
          const rest = chain(startTi, qi + L, ti + 1, skips);
          if (rest) {
            const curHits = Array.from({ length: L }, (_, i) => start + i).concat(rest.hits);
            best = { score: rest.score + (L - 1) * 3, hits: curHits };
            break;
          }
        }
      }
      if (skips < maxSkip) {
        const skipRes = chain(startTi, qi, ti + 1, skips + 1);
        if (skipRes && (!best || skipRes.score > best.score)) best = skipRes;
      }
      return best;
    };

    let bestAc: { score: number; hits: number[] } | null = null;
    for (let st = 0; st < tokens.length; st++) {
      if (tokens[st].text[0] === qw[0]) {
        const res = chain(st, 0, st, 0);
        if (res && (!bestAc || res.score > bestAc.score)) bestAc = res;
      }
    }
    if (bestAc) {
      return {
        rank: [3, bestAc.hits[0] === tokens[0].start ? 1 : 0, bestAc.score],
        hits: bestAc.hits,
      };
    }
  }

  // Tier 2: Mid-word substring inside a token.
  for (const { start, text } of tokens) {
    const at = text.indexOf(qw);
    if (at >= 0) {
      return {
        rank: [2, 0, 65 - Math.min(start + at, 40)],
        hits: Array.from({ length: qw.length }, (_, i) => start + at + i),
      };
    }
  }

  // Tier 1: Intra-word subsequence / abbreviation inside a single token starting with qw[0].
  if (qw.length >= 2) {
    let bestWord: { score: number; hits: number[] } | null = null;
    for (let wi = 0; wi < tokens.length; wi++) {
      const { start, text } = tokens[wi];
      if (text[0] !== qw[0] || text.length < qw.length) continue;
      let pos = 0;
      let gaps = 0;
      let prev = -1;
      let ok = true;
      const hits: number[] = [];
      for (const ch of qw) {
        const idx = text.indexOf(ch, pos);
        if (idx < 0) {
          ok = false;
          break;
        }
        if (prev >= 0) gaps += idx - prev - 1;
        prev = idx;
        pos = idx + 1;
        hits.push(start + idx);
      }
      if (ok) {
        const score = 55 - gaps * 3 - wi;
        if (!bestWord || score > bestWord.score) {
          bestWord = { score, hits };
        }
      }
    }
    if (bestWord) {
      return { rank: [1, 0, bestWord.score], hits: bestWord.hits };
    }
  }

  return null;
}

/**
 * Ranks a row's fields against the search words (mirroring `cli/internal/tui/model_search.go`):
 * every word must match at least one field, and `hits` are the matched character
 * indices in `fields[0]`.
 */
export function matchFields(words: string[], ...fields: string[]): { rank: MatchRank; hits: number[] } | null {
  if (!words.length) return { rank: [0, 0, 0], hits: [] };
  const whole = words.join('');
  let exactWhole = 0;
  if (whole && fields.some((f) => whole === searchKey(f))) {
    exactWhole = 1;
  }
  let tierSum = 0;
  let scoreSum = 0;
  const hitSet = new Set<number>();

  for (const word of words) {
    let best: { rank: MatchRank; hits: number[]; fieldIndex: number } | null = null;
    for (let i = 0; i < fields.length; i++) {
      const m = matchWord(word, fields[i]);
      if (!m) continue;
      const adjRank: MatchRank = [m.rank[0], m.rank[1], m.rank[2] - i * 2];
      if (!best || compareRank(adjRank, best.rank) < 0) {
        best = { rank: adjRank, hits: i === 0 ? m.hits : [], fieldIndex: i };
      }
    }
    if (!best) return null;
    tierSum += best.rank[0] * 4 + best.rank[1];
    scoreSum += best.rank[2];
    for (const h of best.hits) hitSet.add(h);
  }

  return {
    rank: [exactWhole, tierSum, scoreSum],
    hits: [...hitSet].sort((a, b) => a - b),
  };
}

/** Splits `text` into plain and highlighted segments from matched character indices. */
export function splitSegments(text: string, hits: Set<number> | number[]): { text: string; hit: boolean }[] {
  const set = hits instanceof Set ? hits : new Set(hits);
  if (!set.size || !text.length) return [{ text, hit: false }];
  const out: { text: string; hit: boolean }[] = [];
  let start = 0;
  let marked = set.has(0);
  for (let i = 1; i < text.length; i++) {
    const m = set.has(i);
    if (m !== marked) {
      out.push({ text: text.slice(start, i), hit: marked });
      start = i;
      marked = m;
    }
  }
  out.push({ text: text.slice(start), hit: marked });
  return out;
}

/** Whether `query` matches `fields` under the unified matcher. */
export function matches(query: string, ...fields: string[]): boolean {
  const words = searchWords(query);
  if (!words.length) return true;
  return matchFields(words, ...fields) !== null;
}

/** The entries that fit the query, best first; ties keep their order. */
export function rank<T>(entries: T[], query: string, fields: (entry: T) => string | string[]): T[] {
  const words = searchWords(query);
  if (!words.length) return [...entries];
  return entries
    .map((entry) => {
      const f = fields(entry);
      const list = Array.isArray(f) ? f : [f];
      return { entry, matched: matchFields(words, ...list) };
    })
    .filter((item): item is { entry: T; matched: { rank: MatchRank; hits: number[] } } => item.matched !== null)
    .sort((a, b) => compareRank(a.matched.rank, b.matched.rank))
    .map(({ entry }) => entry);
}
