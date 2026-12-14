import type { Account, LoginProvider, ProviderSettings } from '../api';

// What the providers page knows about each extension that answers models,
// mirroring the TUI's /login tables (cli/internal/tui/login_provider.go):
// how a provider is named, and how a new setup (a daemon profile) for it is
// made. The daemon validates everything; this only words and pre-fills.

export type Profile = ProviderSettings['profiles'][string];

/** A way to connect a provider: a sign-in the daemon offers, or a key form. */
export type ConnectOption = {
  id: string;
  label: string;
  detail: string;
  extension: string;
  /** Profile name the first setup gets. */
  name: string;
  /** The daemon runs this sign-in (`GET /auth` provider id). */
  login?: string;
  /** Key forms: the endpoint to start from; absent when the extension knows its own. */
  endpoint?: string;
  /** Fixed wire protocol; absent lets the person choose (OpenAI-compatible). */
  protocol?: 'responses' | 'chat_completions';
  api?: 'messages' | 'converse';
  /** The key may stay empty: the daemon host's environment supplies one. */
  optional?: boolean;
  /** Asks for a cloud project and location instead of a key. */
  scoped?: boolean;
  /**
   * An external agent runs the setup's turns: its form starts from this, and
   * asks for no key or endpoint because the agent signs in by itself.
   */
  agent?: {
    command: string[];
    flavor: 'antigravity' | null;
    models: string[];
  };
};

const labels: Record<string, string> = {
  honcho: 'Honcho',
  colab: 'Google Colab',
  claude: 'Claude',
  codex: 'ChatGPT',
  antigravity: 'Gemini',
  openai: 'OpenAI-compatible',
  'anthropic-api': 'Anthropic-compatible',
  'opencode-go': 'OpenCode Go',
  'opencode-zen': 'OpenCode Zen',
  mistral: 'Mistral',
  perplexity: 'Perplexity',
  bedrock: 'Amazon Bedrock',
  vertex: 'Google Vertex AI',
  'github-copilot': 'GitHub Copilot',
  'google-ai-studio': 'Google AI Studio',
  acp: 'Coding agent',
};

export const providerLabel = (extension: string, declared?: string) =>
  Object.hasOwn(labels, extension) ? labels[extension] : declared || extension;

/**
 * The sign-in services the accounts page leads with, in this order: what a
 * service is called and which models it brings. One table, so the wording is
 * easy to change; it matches the TUI's (cli/internal/tui).
 */
export const services: { extension: string; label: string; blurb: string }[] = [
  { extension: 'claude', label: 'Claude', blurb: 'Opus, Sonnet, Haiku' },
  { extension: 'codex', label: 'ChatGPT', blurb: 'Astra, Sol, Terra, Luna' },
  {
    extension: 'antigravity',
    label: 'Gemini',
    blurb: 'Gemini 4 Carbon, Argon, Hydrogen',
  },
];

/** Extensions whose API keys are saved as accounts rather than on the profile. */
export const keyAccountExtensions = new Set([
  'openai',
  'anthropic-api',
  'opencode-go',
  'perplexity',
  'mistral',
  'google-ai-studio',
]);

/** Generic extensions always show their setups by name: each is a different service. */
export const generic = (extension: string) =>
  extension === 'openai' || extension === 'anthropic-api';

const keyForms: ConnectOption[] = [
  {
    id: 'anthropic-api',
    label: 'Anthropic-compatible',
    detail: 'any endpoint, with your own bearer token',
    extension: 'anthropic-api',
    name: 'anthropic-api',
    endpoint: 'https://api.anthropic.com/v1',
    protocol: 'chat_completions',
  },
  {
    id: 'anthropic',
    label: 'Anthropic API',
    detail: 'API key · Claude models',
    extension: 'claude',
    name: 'anthropic',
    protocol: 'chat_completions',
  },
  {
    id: 'openrouter',
    label: 'OpenRouter',
    detail: 'models from many providers',
    extension: 'openai',
    name: 'openrouter',
    endpoint: 'https://openrouter.ai/api/v1',
    protocol: 'chat_completions',
  },
  {
    id: 'opencode-go-key',
    label: 'OpenCode Go',
    detail: 'API key · Qwen, GLM, Kimi, DeepSeek',
    extension: 'opencode-go',
    name: 'opencode-go',
    endpoint: 'https://opencode.ai/inference/go/v1',
    protocol: 'chat_completions',
  },
  {
    id: 'opencode-zen',
    label: 'OpenCode Zen',
    detail: 'free models need no key',
    extension: 'opencode-zen',
    name: 'opencode-zen',
    endpoint: 'https://opencode.ai/zen/v1',
    protocol: 'chat_completions',
    optional: true,
  },
  {
    id: 'mistral-key',
    label: 'Mistral',
    detail: 'API key · Mistral, Devstral, Magistral',
    extension: 'mistral',
    name: 'mistral',
    endpoint: 'https://api.mistral.ai/v1',
    protocol: 'chat_completions',
  },
  {
    id: 'perplexity',
    label: 'Perplexity',
    detail: 'agent API and web search',
    extension: 'perplexity',
    name: 'perplexity',
    endpoint: 'https://api.perplexity.ai/v1',
    protocol: 'responses',
  },
  {
    id: 'ollama',
    label: 'Ollama Cloud',
    detail: 'ollama.com cloud models',
    extension: 'openai',
    name: 'ollama-cloud',
    endpoint: 'https://ollama.com/v1',
    protocol: 'chat_completions',
  },
  {
    id: 'alibaba',
    label: 'Alibaba',
    detail: 'Qwen, DeepSeek, GLM',
    extension: 'openai',
    name: 'alibaba',
    endpoint:
      'https://token-plan.ap-southeast-1.maas.aliyuncs.com/compatible-mode/v1',
    protocol: 'chat_completions',
  },
  {
    id: 'bedrock',
    label: 'Amazon Bedrock',
    detail: 'AWS credentials on the daemon host',
    extension: 'bedrock',
    name: 'bedrock',
    protocol: 'chat_completions',
    optional: true,
  },
  {
    id: 'google-ai-studio',
    label: 'Google AI Studio',
    detail: 'API key · Gemini models',
    extension: 'google-ai-studio',
    name: 'google-ai-studio',
    endpoint: 'https://generativelanguage.googleapis.com/v1beta',
    protocol: 'chat_completions',
    optional: true,
  },
  {
    id: 'vertex',
    label: 'Google Vertex AI',
    detail: 'application default credentials',
    extension: 'vertex',
    name: 'vertex',
    protocol: 'chat_completions',
    scoped: true,
  },
  {
    id: 'openai',
    label: 'OpenAI-compatible',
    detail: 'any endpoint, with your own API key',
    extension: 'openai',
    name: 'openai',
    endpoint: 'https://api.openai.com/v1',
  },
];

/**
 * The external agents a setup can start. agy's model ids are the ones it
 * listed when this was written: they fill a new setup's list so its first
 * model can be picked, and the model picker shows what the agent reports
 * once it has run a turn.
 */
const agentForms: ConnectOption[] = [
  {
    id: 'agy',
    label: 'Antigravity CLI',
    detail: 'agy runs the turns · signs in by itself',
    extension: 'acp',
    name: 'agy',
    protocol: 'responses',
    agent: {
      command: ['agy', 'acp'],
      flavor: 'antigravity',
      models: [
        'gemini-4-neon',
        'gemini-4-carbon',
        'gemini-4-hydrogen',
        'gemini-pro-orchestrator-neon',
        'gemini-pro-orchestrator',
        'gemini-pro-orchestrator-argon',
        'claude-opus-5-5',
        'claude-sonnet-5-5',
      ],
    },
  },
  {
    id: 'acp',
    label: 'ACP agent',
    detail: 'any agent that speaks the Agent Client Protocol',
    extension: 'acp',
    name: 'agent',
    protocol: 'responses',
    agent: { command: [], flavor: null, models: [] },
  },
];

/** Sign-ins first (what most people want), then key forms, then agents; service sign-ins are not providers. */
export function connectOptions(providers: LoginProvider[]): ConnectOption[] {
  const signIns = providers
    .filter(
      (provider) =>
        provider.kind === 'model' &&
        provider.flows.some((flow) => flow === 'browser' || flow === 'manual'),
    )
    .map((provider): ConnectOption => ({
      id: `login:${provider.id}`,
      label: providerLabel(provider.id, provider.label),
      detail: provider.detail || 'sign in',
      extension: provider.id,
      name: provider.id,
      login: provider.id,
      protocol: provider.id === 'codex' ? 'responses' : 'chat_completions',
    }));
  return [...signIns, ...keyForms, ...agentForms];
}

/** The first free profile name starting from `base`: claude, claude-2, … */
export function freeName(base: string, taken: Iterable<string>): string {
  const used = new Set(taken);
  if (!used.has(base)) return base;
  for (let n = 2; ; n++) if (!used.has(`${base}-${n}`)) return `${base}-${n}`;
}

export const validName = (name: string) =>
  /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/.test(name);

/** The accounts a setup may use: its extension's, and for key accounts the same endpoint. */
export function accountsFor(profile: Profile, accounts: Account[]): Account[] {
  return accounts.filter(
    (account) =>
      account.provider === profile.extension &&
      (account.kind !== 'key' ||
        !account.endpoint ||
        !profile.endpoint ||
        account.endpoint === profile.endpoint),
  );
}

/** How a setup chooses its account, in the page's words. */
export type AccountUse =
  | { kind: 'auto' }
  | { kind: 'pin'; id: string }
  | { kind: 'rotate'; ids: string[] };

export function accountUse(profile: Profile): AccountUse {
  if (profile.account_ids?.length)
    return { kind: 'rotate', ids: profile.account_ids };
  if (profile.account_id) return { kind: 'pin', id: profile.account_id };
  return { kind: 'auto' };
}

/** What Automatic resolves to: the profile's own key, else the provider's first account. */
export function automatic(profile: Profile, accounts: Account[]): string {
  if (profile.has_key) return 'the key saved on this setup';
  const first = accountsFor(profile, accounts)[0];
  return first ? first.label : 'no account yet';
}
