/** Effective display value for a declared Boolean setting and its optional draft. */
export function effectiveBoolean(
  saved: unknown,
  fallback: unknown,
  hasDraft: boolean,
  draft: boolean | null | undefined,
): boolean {
  if (hasDraft) return draft ?? fallback === true;
  return typeof saved === 'boolean' ? saved : fallback === true;
}
