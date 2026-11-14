export function effortName(level: string): string {
  if (level === 'xhigh') return 'Extra high';
  return level.charAt(0).toUpperCase() + level.slice(1);
}

export function profileOverride(
  level: string | null | undefined,
): string | null {
  return level && level !== 'inherit' && level !== 'default' ? level : null;
}

/** Only real levels; retain a provider-default row when its level is unknown. */
export function effortChoices(
  levels: readonly string[],
  current: string | null,
  modelDefault?: string | null,
  profile?: string | null,
): string[] {
  const defaultLevel = effectiveEffort(
    current === 'default' ? 'default' : 'inherit',
    modelDefault,
    profile,
  );
  const choices = [...levels];
  if (defaultLevel && !choices.includes(defaultLevel))
    choices.push(defaultLevel);
  if (!defaultLevel) choices.unshift('inherit');
  if (
    current &&
    current !== 'inherit' &&
    current !== 'default' &&
    !choices.includes(current)
  )
    choices.push(current);
  return choices;
}

export function choiceForLevel(
  level: string,
  current: string | null,
  modelDefault?: string | null,
  profile?: string | null,
): string {
  const mode = current === 'default' ? 'default' : 'inherit';
  return level === 'inherit' ||
    level === effectiveEffort(mode, modelDefault, profile)
    ? mode
    : level;
}

export function effectiveEffort(
  choice: string | null,
  modelDefault: string | null | undefined,
  profile: string | null | undefined,
): string | null {
  if (choice === null) return null;
  if (choice === 'inherit')
    return profileOverride(profile) ?? modelDefault ?? null;
  return choice === 'default' ? (modelDefault ?? null) : choice;
}
