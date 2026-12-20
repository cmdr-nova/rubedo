import type { components } from '../api.gen';

export type LiveOutput = components['schemas']['LiveOutput'];

/** What the daemon uses when the ui settings never chose. */
export const DEFAULT_LIVE_OUTPUT: LiveOutput = 'capped';

/** The three paces, each with the line that explains it. */
export const LIVE_OUTPUTS: {
  value: LiveOutput;
  label: string;
  help: string;
}[] = [
  { value: 'stream', label: 'stream', help: 'every frame' },
  {
    value: 'capped',
    label: 'capped',
    help: 'slow preview past 200 tok/s',
  },
  {
    value: 'off',
    label: 'off',
    help: 'replies appear when they finish, tool progress stays live',
  },
];

export type SessionLiveOutputChoice = {
  value: LiveOutput | null;
  label: string;
  help: string;
};

/** A session's choices: null follows the settings and names the value it follows. */
export function sessionLiveOutputChoices(
  global: LiveOutput,
): SessionLiveOutputChoice[] {
  return [
    {
      value: null,
      label: `default (${global})`,
      help: 'follow the settings',
    },
    ...LIVE_OUTPUTS,
  ];
}

/**
 * What /live-output answered, as one line: a read returns the configuration
 * and a change returns it as its resource. A choice of null may be left out.
 */
export function liveOutputAnswer(result: unknown, global: LiveOutput): string {
  type Configuration = { live_output?: LiveOutput | null };
  const record = result as
    (Configuration & { resource?: { value?: Configuration } }) | null;
  const configuration = record?.resource?.value ?? record;
  return describeLiveOutput(configuration?.live_output, global);
}

/** The one line a session's choice reads as, such as `off for this session`. */
export function describeLiveOutput(
  choice: LiveOutput | null | undefined,
  global: LiveOutput,
): string {
  const value = choice ?? global;
  const help = LIVE_OUTPUTS.find((item) => item.value === value)?.help ?? '';
  const source = choice ? 'for this session' : 'from the settings';
  return `live output: ${value} ${source} (${help})`;
}
