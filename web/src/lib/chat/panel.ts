import type { ChangeScope as Scope } from '../api/workspaces';

/** What the full-screen chat opens in the panel beside it. */
export type Panel =
  | { kind: 'artifact'; id: string; version: number; title: string }
  | {
      kind: 'display';
      entryId: string;
      index: number;
      title: string;
      description?: string;
      detail?: string;
    }
  | { kind: 'job'; job: string }
  | { kind: 'command'; commandId: string }
  | {
      kind: 'review';
      turnId: string;
      from: number;
      scope: Scope;
      jump?: { path: string; at: number };
    }
  | { kind: 'terminal' }
  /** The agent's browser, as the board's browser window shows it. */
  | {
      kind: 'browser';
      browserId?: string | null;
      /** The tab picked from the session's browser list, shown once the view connects. */
      targetId?: string | null;
      locked?: boolean;
    };
