import type { FileUpload, ImageUpload } from '../api';

// Images in the composer, as the terminal client keeps them
// (cli/internal/tui/attachments.go): each attached image puts a numbered
// marker in the text at the cursor, deleting the marker drops the image, and
// sending numbers the images still marked 1..n in reading order.
// Generic files are cards beside the prose and never put text in it, so any
// `[File #n: name]` a person types stays their words.

export const MAX_IMAGES = 10;
export const MAX_FILES = 10;
export const MAX_BYTES = 20 * 1024 * 1024;
// The daemon's ceiling on one picture. A picture over it in bytes, edge or
// area is fitted before it is sent, so it never costs a message more than this.
export const MAX_IMAGE_BYTES = 5 * 1024 * 1024;
export const MAX_IMAGE_EDGE = 16384;
export const MAX_IMAGE_PIXELS = 40_000_000;
const MARKER = /\[(?:Image|Audio|Video) #(\d+)\]/g;
const TYPES = ['image/png', 'image/jpeg', 'image/webp'];
const CLIPS = [
  'audio/wav',
  'audio/mpeg',
  'audio/aac',
  'audio/flac',
  'audio/ogg',
  'audio/mp4',
  'video/mp4',
  'video/webm',
];
// the daemon wants its own type names. browser aliases map to them
// an audio-only browser recording is still webm. audio/webm is video/webm
const CLIP_ALIASES: Record<string, string> = {
  'audio/x-wav': 'audio/wav',
  'audio/wave': 'audio/wav',
  'audio/vnd.wave': 'audio/wav',
  'audio/mp3': 'audio/mpeg',
  'audio/x-flac': 'audio/flac',
  'audio/x-m4a': 'audio/mp4',
  'audio/m4a': 'audio/mp4',
  'audio/webm': 'video/webm',
};

export interface Attached extends ImageUpload {
  /** A data URL, for the thumbnail. */
  preview: string;
  name?: string;
  size?: number;
}

export interface AttachedFile extends FileUpload {
  size: number;
}

export interface AttachmentSelection {
  imageCount: number;
  fileCount: number;
  bytes: number;
}

export const REMOTE_FILES_NOTICE =
  'files need a local workspace; images still work here';

/** What a send would carry: the images the text still marks, and every file card. */
export function attachmentSelection(
  text: string,
  images: Map<number, Attached>,
  files: Map<number, AttachedFile>,
): AttachmentSelection {
  const marked = referenced(text, images);
  return {
    imageCount: marked.length,
    fileCount: files.size,
    bytes:
      marked.reduce((sum, n) => sum + attachmentSize(images.get(n)!), 0) +
      [...files.values()].reduce((sum, file) => sum + file.size, 0),
  };
}

/** Deleting an image tile frees its bytes; file cards own their bytes until removed. */
export function collectAttachments(
  text: string,
  images: Map<number, Attached>,
  files: Map<number, AttachedFile>,
): AttachmentSelection {
  const marked = new Set(referenced(text, images));
  for (const n of images.keys()) if (!marked.has(n)) images.delete(n);
  return attachmentSelection(text, images, files);
}

/**
 * Why a selection cannot be sent as one message, or null. A restored draft can
 * hold more than one message allows; its bytes stay until the person removes some.
 */
export function attachmentProblem(
  selection: AttachmentSelection,
): string | null {
  if (selection.imageCount > MAX_IMAGES)
    return `${selection.imageCount} images attached. remove some to send at most ${MAX_IMAGES}.`;
  if (selection.fileCount > MAX_FILES)
    return `${selection.fileCount} files attached. remove some to send at most ${MAX_FILES}.`;
  if (selection.bytes > MAX_BYTES)
    return `attachments total ${formatSize(selection.bytes)}. remove some to get to 20 MiB or less.`;
  return null;
}

/** Admission uses browser metadata; reading the accepted file happens later. */
export function chooseAttachment(
  file: Pick<File, 'name' | 'type' | 'size'>,
  selected: AttachmentSelection,
  remote = false,
): { kind: 'image' | 'file' } | { problem: string } {
  const image = attachable(file);
  if (!image && remote) return { problem: REMOTE_FILES_NOTICE };
  const count = image ? selected.imageCount : selected.fileCount;
  const limit = image ? MAX_IMAGES : MAX_FILES;
  if (count >= limit)
    return {
      problem: `this message already has the maximum of ${limit} ${image ? 'images' : 'files'}.`,
    };
  // an image is fitted under the picture cap before it is sent, so that is
  // all it can cost the message.
  const charge = image ? Math.min(file.size, MAX_IMAGE_BYTES) : file.size;
  if (selected.bytes + charge > MAX_BYTES)
    return {
      problem: `"${file.name}" would put attachments over 20 MiB.`,
    };
  if (
    !image &&
    (!file.name ||
      file.name === '.' ||
      file.name === '..' ||
      new TextEncoder().encode(file.name).length > 255 ||
      /[/\\\0\r\n]/.test(file.name))
  ) {
    return {
      problem: `${file.name || 'this file'} needs a plain filename of at most 255 bytes, with no path separators or newlines`,
    };
  }
  return { kind: image ? 'image' : 'file' };
}

/** Keep a short extension visible while a long filename's stem ellipsizes. */
export function filenameParts(name: string): {
  stem: string;
  extension: string;
} {
  const dot = name.lastIndexOf('.');
  return dot > 0 && name.length - dot <= 17
    ? { stem: name.slice(0, dot), extension: name.slice(dot) }
    : { stem: name, extension: '' };
}

/** Exact decoded bytes, also for an image restored without browser metadata. */
export function attachmentSize(file: { data: string; size?: number }): number {
  return (
    file.size ??
    Math.floor((file.data.length * 3) / 4) -
      (file.data.endsWith('==') ? 2 : file.data.endsWith('=') ? 1 : 0)
  );
}

export function formatSize(size: number): string {
  if (size < 1024) return `${size.toLocaleString()} B`;
  const scale = size < 1024 * 1024 ? 1024 : 1024 * 1024;
  return `${(size / scale).toLocaleString(undefined, { maximumFractionDigits: 1 })} ${scale === 1024 ? 'KiB' : 'MiB'}`;
}

export function attachmentBytes(image: Attached): Blob {
  return new Blob([Uint8Array.from(atob(image.data), (c) => c.charCodeAt(0))]);
}

export function marker(n: number, mime?: string): string {
  const kind = clipKind(mime);
  const word =
    kind === 'audio' ? 'Audio' : kind === 'video' ? 'Video' : 'Image';
  return `[${word} #${n}]`;
}

function renumber(found: string, n: number): string {
  return found.replace(/\d+/, String(n));
}

export function attachable(file: Pick<File, 'type'>): boolean {
  return TYPES.includes(file.type) || CLIPS.includes(clipType(file.type));
}

export const ACCEPTED = [...TYPES, ...CLIPS, ...Object.keys(CLIP_ALIASES)].join(
  ',',
);

export function clipKind(mime: string | undefined): 'audio' | 'video' | null {
  if (mime?.startsWith('audio/')) return 'audio';
  if (mime?.startsWith('video/')) return 'video';
  return null;
}

function clipType(mime: string): string {
  return CLIP_ALIASES[mime] ?? mime;
}

function readDataURL(file: Blob): Promise<{ preview: string; data: string }> {
  return new Promise((resolve, reject) => {
    const reader = new FileReader();
    reader.onload = () => {
      const result = reader.result;
      // Accommodate an empty-file representation without treating a malformed
      // nonempty result as its own base64 payload.
      if (file.size === 0 && result === 'data:') {
        resolve({
          preview: `data:${file.type || 'application/octet-stream'};base64,`,
          data: '',
        });
        return;
      }
      if (typeof result !== 'string') {
        reject(new Error('file reader did not return a data URL'));
        return;
      }
      const separator = result.indexOf(',');
      if (
        separator < 0 ||
        !/^data:[^,]*;base64$/i.test(result.slice(0, separator))
      ) {
        reject(new Error('file reader returned a malformed data URL'));
        return;
      }
      const data = result.slice(separator + 1);
      const padding = data.indexOf('=');
      if (
        data.length % 4 ||
        /[^A-Za-z0-9+/=]/.test(data) ||
        (padding >= 0 && !/^={1,2}$/.test(data.slice(padding))) ||
        attachmentSize({ data }) !== file.size
      ) {
        reject(new Error('file reader returned incomplete or invalid bytes'));
        return;
      }
      resolve({ preview: result, data });
    };
    reader.onerror = () => reject(reader.error);
    reader.onabort = () => reject(new Error('file read was cancelled'));
    reader.readAsDataURL(file);
  });
}

/** A picture's format and dimensions, read from its header. */
export interface Picture {
  type: 'image/png' | 'image/jpeg' | 'image/webp';
  width: number;
  height: number;
}

/** How one re-encode of a picture should be drawn and written. */
export interface PictureFit {
  width: number;
  height: number;
  type: 'image/png' | 'image/jpeg';
  quality?: number;
}

/** Re-encodes a picture at the size it is asked for. */
export type PictureEncoder = (source: Blob, fit: PictureFit) => Promise<Blob>;

/**
 * A picture's format and dimensions from its header, the way the daemon's
 * own validation reads them; null for bytes it cannot measure.
 */
export function pictureSize(bytes: Uint8Array): Picture | null {
  return pngSize(bytes) ?? jpegSize(bytes) ?? webpSize(bytes);
}

function pngSize(bytes: Uint8Array): Picture | null {
  const signature = [0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];
  if (
    bytes.length < 24 ||
    !signature.every((byte, i) => bytes[i] === byte) ||
    ascii(bytes, 12, 4) !== 'IHDR'
  )
    return null;
  return {
    type: 'image/png',
    width: be32(bytes, 16),
    height: be32(bytes, 20),
  };
}

function jpegSize(bytes: Uint8Array): Picture | null {
  if (bytes.length < 4 || bytes[0] !== 0xff || bytes[1] !== 0xd8) return null;
  let at = 2;
  while (at + 8 < bytes.length) {
    if (bytes[at] !== 0xff) return null;
    // a marker may be padded with extra 0xff fill bytes; the last one starts it.
    if (bytes[at + 1] === 0xff) {
      at += 1;
      continue;
    }
    const marker = bytes[at + 1];
    if (
      marker === 0xd8 ||
      marker === 0x01 ||
      (marker >= 0xd0 && marker <= 0xd7)
    ) {
      at += 2;
      continue;
    }
    const length = be16(bytes, at + 2);
    if (length < 2) return null;
    // 0xc4, 0xc8 and 0xcc share the range but carry no frame header.
    const frame =
      marker >= 0xc0 && marker <= 0xcf && ![0xc4, 0xc8, 0xcc].includes(marker);
    if (frame) {
      return {
        type: 'image/jpeg',
        height: be16(bytes, at + 5),
        width: be16(bytes, at + 7),
      };
    }
    if (marker === 0xda || marker === 0xd9) return null;
    at += 2 + length;
  }
  return null;
}

function webpSize(bytes: Uint8Array): Picture | null {
  if (
    bytes.length < 16 ||
    ascii(bytes, 0, 4) !== 'RIFF' ||
    ascii(bytes, 8, 4) !== 'WEBP' ||
    le32(bytes, 4) + 8 !== bytes.length
  )
    return null;
  for (let at = 12; at + 8 <= bytes.length;) {
    const tag = ascii(bytes, at, 4);
    const size = le32(bytes, at + 4);
    const body = at + 8;
    if (size > bytes.length - body) return null;
    if (tag === 'VP8X' && size >= 10) {
      return {
        type: 'image/webp',
        width: le24(bytes, body + 4) + 1,
        height: le24(bytes, body + 7) + 1,
      };
    }
    if (tag === 'VP8L' && size >= 5 && bytes[body] === 0x2f) {
      const bits = le32(bytes, body + 1);
      return {
        type: 'image/webp',
        width: (bits & 0x3fff) + 1,
        height: ((bits >>> 14) & 0x3fff) + 1,
      };
    }
    if (
      tag === 'VP8 ' &&
      size >= 10 &&
      bytes[body + 3] === 0x9d &&
      bytes[body + 4] === 0x01 &&
      bytes[body + 5] === 0x2a
    ) {
      const width = ((bytes[body + 6] | (bytes[body + 7] << 8)) & 0x3fff) | 0;
      const height = ((bytes[body + 8] | (bytes[body + 9] << 8)) & 0x3fff) | 0;
      return width && height ? { type: 'image/webp', width, height } : null;
    }
    at = body + size + (size & 1);
  }
  return null;
}

function ascii(bytes: Uint8Array, at: number, length: number): string {
  return String.fromCharCode(...bytes.subarray(at, at + length));
}

function be32(bytes: Uint8Array, at: number): number {
  return ((be16(bytes, at) << 16) | be16(bytes, at + 2)) >>> 0;
}

function be16(bytes: Uint8Array, at: number): number {
  return (bytes[at] << 8) | bytes[at + 1];
}

function le16(bytes: Uint8Array, at: number): number {
  return bytes[at] | (bytes[at + 1] << 8);
}

function le24(bytes: Uint8Array, at: number): number {
  return bytes[at] | (bytes[at + 1] << 8) | (bytes[at + 2] << 16);
}

function le32(bytes: Uint8Array, at: number): number {
  return (le16(bytes, at) | (le16(bytes, at + 2) << 16)) >>> 0;
}

/** The factor that brings a picture under the edge and pixel ceilings, never enlarging it. */
export function fitScale({ width, height }: Picture): number {
  return Math.min(
    1,
    MAX_IMAGE_EDGE / Math.max(width, height),
    Math.sqrt(MAX_IMAGE_PIXELS / (width * height)),
  );
}

// jpeg qualities tried in turn until one lands under the byte budget.
const QUALITIES = [0.9, 0.85, 0.8, 0.75, 0.7, 0.6, 0.5];

/**
 * Fits a picture under the daemon's picture ceiling: the sized-down canvas
 * keeps a screenshot as a lossless png when it can, steps jpeg quality when it
 * cannot, and shrinks the dimensions when neither lands. A picture already
 * inside every limit is handed back untouched.
 */
export async function fitPicture(
  source: Blob,
  encode: PictureEncoder = canvasPicture,
): Promise<Blob> {
  if (!TYPES.includes(source.type)) return source;
  const size = pictureSize(new Uint8Array(await source.arrayBuffer()));
  if (!size) return source;
  if (
    source.size <= MAX_IMAGE_BYTES &&
    size.width <= MAX_IMAGE_EDGE &&
    size.height <= MAX_IMAGE_EDGE &&
    size.width * size.height <= MAX_IMAGE_PIXELS
  )
    return source;
  let { width, height } = fittedSize(size);
  for (let round = 0; round < 6; round++) {
    // a png written back at its own size costs what it already does; only a
    // smaller canvas can bring it under the byte budget.
    if (
      size.type === 'image/png' &&
      (width !== size.width || height !== size.height)
    ) {
      const png = await encode(source, { width, height, type: 'image/png' });
      if (png.size <= MAX_IMAGE_BYTES) return png;
    }
    for (const quality of QUALITIES) {
      const jpeg = await encode(source, {
        width,
        height,
        type: 'image/jpeg',
        quality,
      });
      if (jpeg.size <= MAX_IMAGE_BYTES) return jpeg;
    }
    width = Math.max(1, Math.round(width * 0.75));
    height = Math.max(1, Math.round(height * 0.75));
  }
  throw new Error(
    `could not fit the picture under ${formatSize(MAX_IMAGE_BYTES)}`,
  );
}

/** The size a picture is fitted to, with its aspect kept. */
function fittedSize(size: Picture): { width: number; height: number } {
  const scale = fitScale(size);
  let width = Math.max(1, Math.round(size.width * scale));
  let height = Math.max(1, Math.round(size.height * scale));
  // rounding both sides up can still leave the area over its ceiling.
  if (width * height > MAX_IMAGE_PIXELS) {
    const shrink = Math.sqrt(MAX_IMAGE_PIXELS / (width * height));
    width = Math.max(1, Math.floor(width * shrink));
    height = Math.max(1, Math.floor(height * shrink));
  }
  return { width, height };
}

/** Draws the picture onto a canvas of the requested size and writes it back. */
async function canvasPicture(source: Blob, fit: PictureFit): Promise<Blob> {
  const bitmap = await createImageBitmap(source);
  try {
    const canvas = document.createElement('canvas');
    canvas.width = fit.width;
    canvas.height = fit.height;
    const context = canvas.getContext('2d');
    if (!context) throw new Error('this browser cannot resize images');
    context.imageSmoothingQuality = 'high';
    context.drawImage(bitmap, 0, 0, fit.width, fit.height);
    return await new Promise<Blob>((resolve, reject) =>
      canvas.toBlob(
        (blob) =>
          blob
            ? resolve(blob)
            : reject(new Error('the browser could not encode the picture')),
        fit.type,
        fit.quality,
      ),
    );
  } finally {
    bitmap.close();
  }
}

export async function readImage(file: File): Promise<Attached> {
  const picture = await fitPicture(file);
  const image = await readDataURL(picture);
  return {
    mime_type: clipType(picture.type) as ImageUpload['mime_type'],
    ...image,
    name: file.name,
    size: picture.size,
  };
}

/** The numbers of the images the text still marks, in reading order, each once. */
export function referenced(
  text: string,
  images: Map<number, Attached>,
): number[] {
  const numbers: number[] = [];
  for (const match of text.matchAll(MARKER)) {
    const n = Number(match[1]);
    if (images.has(n) && !numbers.includes(n)) numbers.push(n);
  }
  return numbers;
}

export async function readFile(file: File): Promise<AttachedFile> {
  const encoded = await readDataURL(file);
  return { name: file.name, data: encoded.data, size: file.size };
}

/** Renumbers the marked images 1..n and returns the text to match with the images in order. */
export function resolve(
  text: string,
  images: Map<number, Attached>,
): { text: string; images: Attached[] } {
  const numbers = referenced(text, images);
  const renumbered = new Map(numbers.map((n, index) => [n, index + 1]));
  return {
    text: text.replace(MARKER, (found, n) =>
      renumbered.has(Number(n))
        ? renumber(found, renumbered.get(Number(n))!)
        : found,
    ),
    images: numbers.map((n) => images.get(n)!),
  };
}

/** The text with every image marker (and the space before it) taken out, for text kept without its images. */
export function withoutMarkers(text: string): string {
  return text.replaceAll(new RegExp(` ?${MARKER.source}`, 'g'), '');
}

/** A canvas note carries the prose; the images it marks stay in the composer. */
export function splitForNote(
  text: string,
  images: Map<number, Attached>,
): { note: string; text: string } {
  const retained = new Set<string>();
  const note = text.replaceAll(
    new RegExp(` ?${MARKER.source}`, 'g'),
    (found, n) => {
      if (!images.has(Number(n))) return found;
      retained.add(found.trim());
      return '';
    },
  );
  const markers = [...retained];
  return { note, text: markers.join(' ') + (markers.length ? ' ' : '') };
}

/** The text without one image's markers. */
export function unmark(text: string, n: number): string {
  const tile = `\\[(?:Image|Audio|Video) #${n}\\]`;
  // At the start of the draft the spacing belongs after the tile, not before it.
  return text.replace(new RegExp(`^${tile} ?| ?${tile}`, 'g'), '');
}

/** The text with each image marker it backs renumbered; other text is left alone. */
export function remapMarkers(
  text: string,
  images: Map<number, number>,
): string {
  return text.replace(MARKER, (found, n) =>
    images.has(Number(n)) ? renumber(found, images.get(Number(n))!) : found,
  );
}
