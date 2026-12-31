import type { CatalogCandidate } from '../api';
import { providerLabel } from './providers';

// The rules a global or session extension choice follows, shared by
// `manage extensions` (ExtensionsView) and the switch on each extension's own
// settings page (ExtensionSwitch), so both ask the same question and send the
// same choice.

export type Scope = 'global' | 'session';

/** On for new sessions unless explicitly turned off. */
export const globalOn = (item: CatalogCandidate) =>
  item.global_preference !== false;

/** A memory strategy: choosing one switches away from the others. */
export const strategy = (item: CatalogCandidate) =>
  !!item.extension?.plugins.includes('compaction');

export const shelfOf = (item: CatalogCandidate) =>
  item.extension?.shelf ?? 'builtins';

export const displayName = (item: CatalogCandidate) =>
  item.title && item.title !== item.id ? item.title : providerLabel(item.id);

/** The confirmation a choice asks before it is saved. */
export function choiceQuestion(
  item: CatalogCandidate,
  scope: Scope,
  value: boolean | null,
  candidates: CatalogCandidate[],
): string {
  const where = scope === 'global' ? 'for all sessions' : 'for this session';
  const active = (candidate: CatalogCandidate) =>
    scope === 'global' ? globalOn(candidate) : candidate.effective_enabled;
  const replaces = (id: string) =>
    item.id !== id && candidates.some((c) => c.id === id && active(c));
  let question =
    value === null
      ? `follow all sessions for ${displayName(item)} again?`
      : `${value ? 'enable' : 'disable'} ${displayName(item)} ${where}?`;
  if (strategy(item) && value) {
    question = `switch memory to ${displayName(item)} ${where}?`;
    if (replaces('coding-lcm'))
      question +=
        " coding-lcm's summaries stay readable through the lcm tools.";
  }
  if (value && item.id === 'idle-compact' && replaces('warm'))
    question += ' this disables cache warming.';
  if (value && item.id === 'warm' && replaces('idle-compact'))
    question += ' this disables idle compaction.';
  if (!value && value !== null && shelfOf(item) === 'builtins')
    question += ' this also turns off extensions that need it.';
  question +=
    scope === 'session'
      ? ' this reloads the session.'
      : ' reload open sessions to apply it.';
  return question;
}
