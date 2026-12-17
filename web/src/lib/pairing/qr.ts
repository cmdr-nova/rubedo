import { encode } from 'uqr';

/** Light modules the standard requires on every side of a code. */
export const quietZone = 4;

/** A QR code drawn as one SVG path of its dark modules, in module units. */
export type QrCode = {
  /** Modules on each side, the quiet zone included. */
  size: number;
  /** The dark modules, as a path for a `0 0 size size` view box. */
  path: string;
};

/**
 * `text` as a QR code in byte mode at error correction level M, or undefined
 * when it is too long for any QR code. The code is drawn here, in the
 * browser: the pairing link carries a secret, so it must never go to a
 * service to be drawn.
 *
 * Level M survives glare and moiré on a screen at the cost of a slightly
 * larger symbol than level L, which the CLI uses because a terminal has less
 * room.
 */
export function qrCode(text: string): QrCode | undefined {
  let modules: boolean[][];
  try {
    // Bytes, not a string, so the encoder always picks byte mode.
    ({ data: modules } = encode([...new TextEncoder().encode(text)], {
      ecc: 'M',
      border: quietZone,
    }));
  } catch {
    return undefined;
  }
  // One rectangle per run of dark modules in a row.
  let path = '';
  modules.forEach((row, y) => {
    for (let x = 0; x < row.length; x++) {
      if (!row[x]) continue;
      const start = x;
      while (row[x + 1]) x++;
      path += `M${start} ${y}h${x + 1 - start}v1h-${x + 1 - start}z`;
    }
  });
  return { size: modules.length, path };
}
