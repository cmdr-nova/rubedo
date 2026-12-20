import { patchSettingsGroup, readSettingsGroup } from '../api';
import type { components } from '../api.gen';
import { DEFAULT_LIVE_OUTPUT, type LiveOutput } from './live-output';

type UI = components['schemas']['UISettings'];
type UIPatch = components['schemas']['UISettingsPatch'];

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
