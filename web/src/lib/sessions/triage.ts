import type { Session } from '../api';

// What the phone's session list puts first: the chats waiting on you, then
// the ones at work. A chat waits on you when it is blocked (a sign-in, a
// refusal), when its last answer ends in a question, or when a reply arrived
// while you were away. Only the session summary is read, so the list knows
// this without opening a single transcript.

/** Why a chat waits on you, with the words to show for it. */
export type Need =
  | { kind: 'blocked'; text: string }
  | { kind: 'question'; text: string }
  | { kind: 'reply'; text: string };

/** A question this old is history, not something still waiting on you. */
export const STALE_MS = 3 * 24 * 60 * 60_000;

/**
 * Whether an answer ends by asking you something: its last line, past any
 * closing quote, bracket or emphasis, ends in a question mark. A question
 * buried earlier in the answer, before more prose, does not count, since the
 * agent went on past it.
 */
export function asks(text: string): boolean {
  const line = text.trimEnd().split('\n').at(-1) ?? '';
  const end = line.replace(/[\s)\]}"'`*_~»”’]*$/u, '');
  return /[?？]$/u.test(end);
}

/** The answer's last words as the summary keeps them: the trailing run of the agent's own lines. */
export function lastWords(session: Session): string {
  const lines = session.activity?.lines ?? [];
  const words: string[] = [];
  for (let at = lines.length - 1; at >= 0; at--) {
    const line = lines[at];
    if (line.kind !== 'assistant') {
      if (words.length || line.text.trim()) break;
      continue;
    }
    if (line.text.trim()) words.unshift(line.text.trim());
  }
  return words.join('\n');
}

function idle(session: Session): boolean {
  return (session.status?.phase ?? 'idle') === 'idle';
}

/** Why `session` waits on you, if it does; `unread` says a reply came while you were away. */
export function needOf(
  session: Session,
  unread = false,
  now = Date.now(),
): Need | null {
  const blocked = session.status?.blocking_reason;
  if (blocked) return { kind: 'blocked', text: blocked.detail || blocked.code };
  if (!idle(session) || session.moved) return null;
  const words = lastWords(session);
  const at = Date.parse(session.activity_at ?? '') || 0;
  if (session.activity?.latest_answer && asks(words) && now - at < STALE_MS)
    return { kind: 'question', text: words };
  if (unread) return { kind: 'reply', text: words };
  return null;
}

export interface Triage {
  needs: { session: Session; need: Need }[];
  working: Session[];
  rest: Session[];
}

const newest = (a: Session, b: Session) =>
  (Date.parse(b.activity_at ?? '') || 0) -
  (Date.parse(a.activity_at ?? '') || 0);

/** Splits the list into what waits on you, what is at work, and the rest, each newest first but the rest, which keeps its order. */
export function triage(
  sessions: Session[],
  unread: ReadonlySet<string> = new Set(),
  now = Date.now(),
): Triage {
  const needs: Triage['needs'] = [];
  const working: Session[] = [];
  const rest: Session[] = [];
  for (const session of sessions) {
    const need = needOf(session, unread.has(session.id), now);
    if (need) needs.push({ session, need });
    else if (!idle(session)) working.push(session);
    else rest.push(session);
  }
  needs.sort((a, b) => newest(a.session, b.session));
  working.sort(newest);
  return { needs, working, rest };
}

/** The one line a working chat shows under its name: what it is doing now. */
export function doing(session: Session): string {
  const progress = session.current_progress?.at(-1);
  if (progress?.title) return progress.title;
  if (session.activity?.latest_progress)
    return session.activity.latest_progress;
  const line = session.activity?.lines?.findLast((found) => found.text.trim());
  return line?.text.trim() ?? '';
}
