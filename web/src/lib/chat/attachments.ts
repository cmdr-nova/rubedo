import type { FileUpload, ImageUpload } from '../api';

// Image tiles keep numbered references internally so editing a tile also
// edits its attachment. Files belong to the draft cards, independently of prose.
// Named file labels remain a wire/history format, never editable marker text.

export const MAX_IMAGES = 10;
export const MAX_FILES = 10;
export const MAX_BYTES = 20 * 1024 * 1024;
const MARKER = /\[Image #(\d+)\]/g;
const FILE_MARKER = /\[File #(\d+)(?:: ([^\]\n]*))?\]/g;
const TYPES = ['image/png', 'image/jpeg', 'image/gif', 'image/webp'];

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

/** Deleting an image tile frees its bytes; file cards own their bytes until removed. */
export function collectAttachments(
  text: string,
  images: Map<number, Attached>,
  files: Map<number, AttachedFile>,
): AttachmentSelection {
  const keptImages = new Set(referenced(text, images));
  for (const n of images.keys()) if (!keptImages.has(n)) images.delete(n);
  return {
    imageCount: keptImages.size,
    fileCount: files.size,
    bytes:
      [...keptImages].reduce(
        (sum, n) => sum + attachmentSize(images.get(n)!),
        0,
      ) + [...files.values()].reduce((sum, file) => sum + file.size, 0),
  };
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
      problem: `this message is full — up to ${limit} ${image ? 'images' : 'files'} at a time`,
    };
  if (selected.bytes + file.size > MAX_BYTES)
    return {
      problem: `${file.name} won't fit — keep attachments at 20 MiB or less`,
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

export function fileMarker(n: number, name?: string): string {
  return `[File #${n}${name ? `: ${name.replace(/[\[\]\r\n]/g, '_')}` : ''}]`;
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

export function marker(n: number): string {
  return `[Image #${n}]`;
}

/** Whether a file is an image the daemon accepts. */
export function attachable(file: Pick<File, 'type'>): boolean {
  return TYPES.includes(file.type);
}

function readDataURL(file: File): Promise<{ preview: string; data: string }> {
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

export async function readImage(file: File): Promise<Attached> {
  const image = await readDataURL(file);
  return {
    mime_type: file.type as ImageUpload['mime_type'],
    ...image,
    name: file.name,
    size: file.size,
  };
}

/** The numbers of the images the text still marks, in reading order, each once. */
export function referenced<T>(
  text: string,
  images: Map<number, T>,
  pattern = MARKER,
): number[] {
  const numbers: number[] = [];
  for (const match of text.matchAll(pattern)) {
    const n = Number(match[1]);
    if (images.has(n) && !numbers.includes(n)) numbers.push(n);
  }
  return numbers;
}

export async function readFile(file: File): Promise<AttachedFile> {
  const encoded = await readDataURL(file);
  return { name: file.name, data: encoded.data, size: file.size };
}

/** The wire labels preserve filenames in history; the editor contains only prose. */
export function resolveFiles(
  text: string,
  files: Map<number, AttachedFile>,
): { text: string; files: AttachedFile[] } {
  const attached = [...files.values()];
  const labels = attached
    .map((file, index) => fileMarker(index + 1, file.name))
    .join('\n');
  return {
    text: labels ? `${text}${text.trim() ? '\n\n' : ''}${labels}` : text,
    files: attached,
  };
}

/** Turn wire/history attachment references into cards, keeping unbacked image examples as prose. */
export function displayAttachments(
  text: string,
  imageCount: number,
): { text: string; files: { name: string }[] } {
  const names = new Map<number, string>();
  for (const match of text.matchAll(FILE_MARKER)) {
    const n = Number(match[1]);
    if (n > 0 && n <= MAX_FILES && match[2] && !names.has(n))
      names.set(n, match[2]);
  }
  return {
    text: text
      .replaceAll(
        new RegExp(` ?(?:${MARKER.source}|${FILE_MARKER.source})`, 'g'),
        (found, image, file) =>
          (image !== undefined &&
            Number(image) > 0 &&
            Number(image) <= imageCount) ||
          names.has(Number(file))
            ? ''
            : found,
      )
      .trimEnd(),
    files: [...names.values()].map((name) => ({ name })),
  };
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
      renumbered.has(Number(n)) ? marker(renumbered.get(Number(n))!) : found,
    ),
    images: numbers.map((n) => images.get(n)!),
  };
}

/** The text with every image marker (and the space before it) taken out, for text kept without its images. */
export function withoutMarkers(text: string): string {
  return text.replaceAll(
    new RegExp(` ?(?:${MARKER.source}|${FILE_MARKER.source})`, 'g'),
    '',
  );
}

/** A canvas note carries prose; its actual attachments stay in the composer. */
export function splitForNote(
  text: string,
  images: Map<number, Attached>,
  files: Map<number, AttachedFile>,
): { note: string; text: string } {
  const retained: string[] = [];
  const note = text.replaceAll(
    new RegExp(` ?(?:${MARKER.source}|${FILE_MARKER.source})`, 'g'),
    (found, imageNumber, fileNumber) => {
      const image = Number(imageNumber);
      const file = Number(fileNumber);
      if (images.has(image)) retained.push(marker(image));
      else if (!files.has(file)) return found;
      return '';
    },
  );
  const markers = [...new Set(retained)];
  return { note, text: markers.join(' ') + (markers.length ? ' ' : '') };
}

/** The text without one image's markers. */
export function unmark(text: string, n: number): string {
  return text.replaceAll(` ${marker(n)}`, '').replaceAll(marker(n), '');
}

/** Restore image tiles with fresh IDs and strip backed file labels back out of prose. */
export function remapMarkers(
  text: string,
  images: Map<number, number>,
  files: Map<number, number>,
): string {
  return text
    .replaceAll(
      new RegExp(` ?(?:${MARKER.source}|${FILE_MARKER.source})`, 'g'),
      (found, image, file) => {
        if (image !== undefined && images.has(Number(image)))
          return found.replace(MARKER, marker(images.get(Number(image))!));
        if (file !== undefined && files.has(Number(file))) return '';
        return found;
      },
    )
    .trimEnd();
}
