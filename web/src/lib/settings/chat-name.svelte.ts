import { patchSettingsGroup, readSettingsGroup } from '../api';
import type { components } from '../api.gen';

type UI = components['schemas']['UISettings'];

class ChatName {
  name = $state('');
  etag = $state('');
  error = $state('');
  saving = $state(false);
  #revision = 0;

  async refresh() {
    const revision = ++this.#revision;
    try {
      const read = await readSettingsGroup<UI>('ui');
      if (revision !== this.#revision) return;
      this.name = read.value.assistant_name ?? '';
      this.etag = read.etag;
      this.error = '';
    } catch (error) {
      if (revision === this.#revision) this.error = String(error);
    }
  }

  async save(name: string, etag: string) {
    this.saving = true;
    this.error = '';
    try {
      const saved = await patchSettingsGroup<UI>('ui', etag, {
        assistant_name: name.trim(),
      });
      this.#revision++;
      this.name = saved.value.assistant_name ?? '';
      this.etag = saved.etag;
      return true;
    } catch (error) {
      await this.refresh();
      this.error = String(error);
      return false;
    } finally {
      this.saving = false;
    }
  }
}

export const chatName = new ChatName();
