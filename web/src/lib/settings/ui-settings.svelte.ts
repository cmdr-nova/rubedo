import { patchSettingsGroup, readSettingsGroup } from '../api';
import type { components } from '../api.gen';

type UI = components['schemas']['UISettings'];
type UIPatch = components['schemas']['UISettingsPatch'];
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

/** The daemon's ui settings every client shares, under one validator. */
class UISettings {
  name = $state('');
  liveOutput = $state<LiveOutput>(DEFAULT_LIVE_OUTPUT);
  etag = $state('');
  error = $state('');
  saving = $state(false);
  #revision = 0;

  #take(value: UI, etag: string) {
    this.name = value.assistant_name ?? '';
    this.liveOutput = value.live_output ?? DEFAULT_LIVE_OUTPUT;
    this.etag = etag;
  }

  async refresh() {
    const revision = ++this.#revision;
    try {
      const read = await readSettingsGroup<UI>('ui');
      if (revision !== this.#revision) return;
      this.#take(read.value, read.etag);
      this.error = '';
    } catch (error) {
      if (revision === this.#revision) this.error = String(error);
    }
  }

  /** Saves against `etag`; on failure reads the group again and returns false. */
  async save(patch: UIPatch, etag = this.etag) {
    this.saving = true;
    this.error = '';
    try {
      const saved = await patchSettingsGroup<UI>('ui', etag, patch);
      this.#revision++;
      this.#take(saved.value, saved.etag);
      return true;
    } catch (error) {
      await this.refresh();
      this.error = String(error);
      return false;
    } finally {
      this.saving = false;
    }
  }

  saveName(name: string, etag: string) {
    return this.save({ assistant_name: name.trim() }, etag);
  }
}

export const uiSettings = new UISettings();
