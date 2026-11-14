import { observeSettingsRevisions } from '../api';

/** Validators observed by this browser, so mounted consumers can refresh after saves. */
export const settingsRevisions = $state<Record<string, string>>({});

observeSettingsRevisions((group, etag) => {
  settingsRevisions[group] = etag;
});
