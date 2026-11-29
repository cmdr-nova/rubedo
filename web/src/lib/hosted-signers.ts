// IndexedDB structured-clones the non-extractable key. Web Storage holds only
// public signer IDs and pending invitation metadata.
type Signer = { host: string; key: CryptoKey };

export const hostedPairingKey = 'albedo.iroh.signer';
export const pendingPairingKey = 'albedo.iroh.signer.pending';
const storeName = 'signers';

async function database(): Promise<IDBDatabase> {
  return new Promise((resolve, reject) => {
    const request = indexedDB.open('albedo.hosted', 1);
    request.onupgradeneeded = () => request.result.createObjectStore(storeName);
    request.onerror = () => reject(request.error);
    request.onsuccess = () => resolve(request.result);
  });
}

async function transaction<T>(
  mode: IDBTransactionMode,
  request: (store: IDBObjectStore) => IDBRequest<T>,
): Promise<T> {
  const db = await database();
  try {
    return await new Promise((resolve, reject) => {
      const write = db.transaction(storeName, mode);
      const result = request(write.objectStore(storeName));
      write.onabort = () => reject(write.error);
      write.oncomplete = () => resolve(result.result);
    });
  } finally {
    db.close();
  }
}

// Call under the pairing lock. The previous active key stays available until
// the new pairing is committed.
export async function prepareSigner(host: string): Promise<string> {
  const pair = await crypto.subtle.generateKey('Ed25519', false, [
    'sign',
    'verify',
  ]);
  const publicKey = new Uint8Array(
    await crypto.subtle.exportKey('raw', pair.publicKey),
  );
  const id = Array.from(publicKey, (byte) =>
    byte.toString(16).padStart(2, '0'),
  ).join('');
  await transaction('readwrite', (store) =>
    store.put({ host, key: pair.privateKey } satisfies Signer, id),
  );
  return id;
}

export async function readSigner(id: string) {
  const signer: Signer | undefined = /^[a-f0-9]{64}$/.test(id)
    ? await transaction('readonly', (store) => store.get(id))
    : undefined;
  if (
    !signer ||
    signer.key.type !== 'private' ||
    signer.key.extractable ||
    signer.key.algorithm.name !== 'Ed25519'
  ) {
    throw Object.assign(
      new Error('The signing key is missing from this browser profile.'),
      {
        name: 'IrohCredentialInvalid',
      },
    );
  }
  return {
    host: signer.host,
    sign: async (message: Uint8Array<ArrayBuffer>) =>
      new Uint8Array(await crypto.subtle.sign('Ed25519', signer.key, message)),
  };
}

export async function retainSigners(active: string | null) {
  const keys = await transaction('readonly', (store) => store.getAllKeys());
  for (const key of keys) {
    if (key !== active)
      await transaction('readwrite', (store) => store.delete(key));
  }
}

/** Removes this browser's saved connection and key. `reload` restarts the page. */
export async function forgetHostedPairing(
  expected = localStorage.getItem(hostedPairingKey),
  reload = true,
) {
  await navigator.locks.request(hostedPairingKey, async () => {
    if (localStorage.getItem(hostedPairingKey) === expected) {
      await retainSigners(null);
      localStorage.removeItem(hostedPairingKey);
      localStorage.removeItem(pendingPairingKey);
    }
    // The hosted page closes the connection on pagehide.
    if (reload) location.reload();
  });
}
