// Stands in for the pairing bindings (native/iroh) in probe.mjs, which builds
// web/dist with ALBEDO_IROH_WEB pointing here. No relay or daemon runs. Every
// request answers 503 and no socket opens, which leaves the workspace showing
// what this browser saved. Calls are counted on `window.fakeIroh`.
const calls = (globalThis.fakeIroh = { inspected: [], paired: 0 });
const endpoint = 'ab'.repeat(32);

export default async function start() {}

function refuse(name) {
  return Object.assign(new Error(name), { name });
}

// An invitation names the computer it was made on. Here the code is the name;
// a code starting with `bad` is malformed.
export function inspect_invitation(code) {
  calls.inspected.push(code);
  if (code.startsWith('bad')) throw refuse('IrohInvitationInvalid');
  return JSON.stringify({ endpoint_id: endpoint, name: code.slice(0, 24) });
}

export function invitation_host(code) {
  return JSON.stringify({ endpoint_id: endpoint, name: code.slice(0, 24) });
}

export async function pair() {
  calls.paired++;
}

const never = () => new Promise(() => {});

export async function connect() {
  return {
    request() {
      return {
        response: async () => JSON.stringify({ status: 503, headers: [] }),
        read: async () => undefined,
        cancel() {},
      };
    },
    socket() {
      return {
        ready: never,
        read: never,
        send: async () => {},
        close() {},
      };
    },
    closed: never,
    close() {},
  };
}
