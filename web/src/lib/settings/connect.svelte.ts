import {
  providerModels,
  saveKeyAccount,
  type Account,
  type Model,
  type ProviderSettings,
} from '../api';
import { agentDraft, draftModels, type AgentDraft } from './agent';
import {
  freeName,
  keyAccountExtensions,
  type ConnectOption,
} from './providers';

const message = (error: unknown) =>
  error instanceof Error ? error.message : String(error);

// The steps of connecting a provider (ConnectProvider.svelte). A key save
// or model listing can still be pending when the user presses Back, chooses
// another provider or closes the wizard. Each of those starts a new attempt,
// and a reply that belongs to an older one changes nothing here: otherwise
// an OpenRouter key saved late lands on the Ollama Cloud setup chosen since,
// which the daemon accepts because both are openai accounts.
export class ConnectFlow {
  option = $state<ConnectOption | null>(null);
  step = $state<'choose' | 'credentials' | 'model'>('choose');
  account = $state<string | null>(null);
  form = $state({
    endpoint: '',
    protocol: 'chat_completions',
    key: '',
    project: '',
    location: '',
  });
  /** The agent form, for an option an external agent runs. */
  agent = $state<AgentDraft | null>(null);
  list = $state<Model[] | null | undefined>(undefined);
  pick = $state({ model: '', effort: '', name: '', start: false });
  busy = $state(false);
  problem = $state('');
  #attempt = 0;
  #settings: () => ProviderSettings;
  #reloadAuth: () => Promise<void>;

  constructor(
    settings: () => ProviderSettings,
    reloadAuth: () => Promise<void>,
  ) {
    this.#settings = settings;
    this.#reloadAuth = reloadAuth;
  }

  #begin() {
    this.#attempt++;
    this.busy = false;
  }

  choose(next: ConnectOption) {
    this.#begin();
    this.option = next;
    this.problem = '';
    this.account = null;
    this.form = {
      endpoint: next.endpoint ?? '',
      protocol: next.protocol ?? 'chat_completions',
      key: '',
      project: '',
      location: '',
    };
    this.agent = next.agent ? agentDraft(next.agent) : null;
    this.step = 'credentials';
  }

  back() {
    this.#begin();
    this.step = 'choose';
  }

  /** The wizard is gone: nothing still pending may act for it. */
  close() {
    this.#begin();
  }

  /** An account signed in but unused: straight to its model. */
  preset(option: ConnectOption, account: string, endpoint?: string | null) {
    this.choose(option);
    this.form.endpoint = endpoint ?? this.form.endpoint;
    this.account = account;
    this.toModel();
  }

  async credentials() {
    const option = this.option;
    if (!option) return;
    const attempt = this.#attempt;
    this.problem = '';
    if (keyAccountExtensions.has(option.extension) && this.form.key.trim()) {
      this.busy = true;
      try {
        const saved = await saveKeyAccount(
          option.extension,
          this.form.endpoint.trim(),
          this.form.key.trim(),
          option.label,
        );
        // The account exists whatever the user has moved on to; show it.
        await this.#reloadAuth();
        if (attempt !== this.#attempt) return;
        this.account = saved.id;
      } catch (error) {
        if (attempt === this.#attempt) this.problem = message(error);
        return;
      } finally {
        if (attempt === this.#attempt) this.busy = false;
      }
    }
    this.toModel();
  }

  signedIn(accounts: Account[]) {
    this.account = accounts[0]?.id ?? null;
    this.#reloadAuth();
    this.toModel();
  }

  async toModel() {
    const option = this.option;
    if (!option) return;
    const attempt = this.#attempt;
    const settings = this.#settings();
    this.step = 'model';
    this.list = undefined;
    this.pick = {
      model: '',
      effort: '',
      name: freeName(option.name, Object.keys(settings.profiles)),
      start: !settings.default_profile,
    };
    if (this.agent) {
      // An agent's own list is known once it has opened a conversation; until
      // then the choice is among the ids the form lists, or typed.
      this.list = null;
      this.pick.model = draftModels(this.agent)[0] ?? '';
      return;
    }
    try {
      const models = await providerModels(
        option.extension,
        option.login ? undefined : this.form.endpoint.trim() || undefined,
      );
      if (attempt !== this.#attempt) return;
      this.list = models;
      if (models.length) this.chooseModel(models[0].id);
    } catch {
      if (attempt === this.#attempt) this.list = null;
    }
  }

  chooseModel(id: string) {
    this.pick.model = id;
  }
}
