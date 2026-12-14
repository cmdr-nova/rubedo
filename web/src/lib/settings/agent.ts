import type { ProviderSettings, ProviderSettingsPatch } from '../api';

// A setup whose turns an external agent runs (the `acp` extension): how its
// form reads and writes the profile's `agent`. The daemon validates all of
// it; this only turns what a person types into the patch and back. It
// mirrors the TUI's form (cli/internal/tui/login_agent.go).

export type Agent = NonNullable<ProviderSettings['profiles'][string]['agent']>;
export type AgentChange = NonNullable<
  NonNullable<NonNullable<ProviderSettingsPatch['profiles']>[string]>['agent']
>;

/** The form's fields, each as the text a person edits. */
export type AgentDraft = {
  command: string;
  flavor: '' | 'antigravity';
  /** One `KEY=value` or `KEY=$VAR` per line. */
  environment: string;
  mode: string;
  /** Model ids separated by spaces, commas or lines. */
  models: string;
  fallback: string;
};

/** Where an agent's credentials come from, since no field asks for any. */
export const agentSignIn =
  'The agent signs in by itself: for agy, run `agy login` in a terminal once. Albedo keeps no key or account for it.';

const variableName = /^[A-Za-z_][A-Za-z0-9_]*$/;

const quote = (arg: string) =>
  arg !== '' && !/[\s'"\\]/.test(arg)
    ? arg
    : `'${arg.replaceAll("'", `'\\''`)}'`;

/** A command line split on spaces, honouring quotes and backslashes, without a shell. */
export function splitCommand(line: string): string[] | null {
  const args: string[] = [];
  let current = '';
  let inArg = false;
  let quoted = '';
  let escaped = false;
  for (const char of line) {
    if (escaped) {
      current += char;
      escaped = false;
    } else if (char === '\\' && quoted !== "'") {
      escaped = inArg = true;
    } else if (quoted) {
      if (char === quoted) quoted = '';
      else current += char;
    } else if (char === "'" || char === '"') {
      quoted = char;
      inArg = true;
    } else if (/\s/.test(char)) {
      if (inArg) args.push(current);
      current = '';
      inArg = false;
    } else {
      current += char;
      inArg = true;
    }
  }
  if (quoted || escaped) return null;
  if (inArg) args.push(current);
  return args;
}

/** The form for `agent`: a saved one, or what a new setup starts from. */
export function agentDraft(agent?: Partial<Agent> | null): AgentDraft {
  return {
    command: (agent?.command ?? []).map(quote).join(' '),
    flavor: agent?.flavor ?? '',
    environment: Object.entries(agent?.environment ?? {})
      .sort(([a], [b]) => a.localeCompare(b))
      .map(([name, value]) =>
        value.source === 'env'
          ? `${name}=$${value.value}`
          : `${name}=${value.value}`,
      )
      .join('\n'),
    mode: agent?.mode ?? '',
    models: (agent?.models ?? []).join(' '),
    fallback: agent?.fallback ?? '',
  };
}

/** The model ids a draft lists, in order, each once. */
export const draftModels = (draft: AgentDraft): string[] => [
  ...new Set(draft.models.split(/[\s,]+/).filter(Boolean)),
];

/**
 * The change that makes the saved agent hold what the form does: an empty
 * field is removed, and so is a variable `saved` holds that the form no
 * longer names. A string is what is wrong with the form.
 */
export function agentChange(
  draft: AgentDraft,
  saved?: Agent | null,
): AgentChange | string {
  const command = splitCommand(draft.command);
  if (!command?.length || !command[0].trim())
    return 'Enter the command that starts the agent, such as agy acp.';
  const environment: NonNullable<AgentChange['environment']> = {};
  for (const name of Object.keys(saved?.environment ?? {}))
    environment[name] = null;
  for (const line of draft.environment.split('\n')) {
    const entry = line.trim();
    if (!entry) continue;
    const at = entry.indexOf('=');
    const name = at < 0 ? '' : entry.slice(0, at).trim();
    if (!variableName.test(name))
      return 'Write the environment as KEY=value or KEY=$VAR, one per line.';
    const value = entry.slice(at + 1);
    environment[name] =
      value.startsWith('$') && variableName.test(value.slice(1))
        ? { source: 'env', value: value.slice(1) }
        : { source: 'literal', value };
  }
  const models = draftModels(draft);
  return {
    command,
    environment,
    mode: draft.mode.trim() || null,
    flavor: draft.flavor || null,
    models: models.length ? models : null,
    fallback: draft.fallback || null,
  };
}

/** The setups an agent setup may fall back to: every other one no agent runs. */
export const fallbacksFor = (
  profiles: ProviderSettings['profiles'],
  name: string,
): string[] =>
  Object.keys(profiles)
    .filter((other) => other !== name && !profiles[other].agent)
    .sort();
