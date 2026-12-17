import type { Session } from '../api';

// A board can read a title before the session stream starts. Keep the records
// independent of boards and the controller that observes their open chats.
class SessionRecords {
  list = $state.raw<Session[]>([]);
  // Agents a window shows: they are not in the list, which holds only the
  // sessions a person started, so a window of one keeps its record here.
  agents = $state.raw(new Map<string, Session>());
  byId = $derived(
    new Map([
      ...this.agents,
      ...this.list.map((session): [string, Session] => [session.id, session]),
    ]),
  );
}

export const sessionRecords = new SessionRecords();
