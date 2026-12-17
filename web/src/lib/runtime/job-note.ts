// A background job or cell that finishes posts a note with one display line
// each: "job finished[ on host] (outcome, duration): command" from
// python/albedo_plugins/run.py and remote.py, and "cell finished (status=...,
// ran Ns): summary" from the kernel's cell announcement. The transcript shows
// such a note as one summary row. cli/internal/tui/chat/jobnote/note.go reads the same
// lines, and apps/albedo/test/fixtures/job-notes/cases.json holds both to one
// result.

interface JobLine {
  cell: boolean;
  host: string;
  outcome: string;
  command: string;
  failed: boolean;
}

const commandCap = 48;

function cut(text: string, separator: string): [string, string] | null {
  const at = text.indexOf(separator);
  return at < 0 ? null : [text.slice(0, at), text.slice(at + separator.length)];
}

function parseLine(line: string): JobLine | null {
  const cell = line.startsWith('cell finished');
  if (!cell && !line.startsWith('job finished')) return null;
  let rest = line.slice((cell ? 'cell finished' : 'job finished').length);
  let host = '';
  if (!cell && rest.startsWith(' on ')) {
    const parts = cut(rest.slice(' on '.length), ' (');
    if (!parts) return null;
    host = parts[0].trim();
    rest = ` (${parts[1]}`;
  }
  if (!rest.startsWith(' (')) return null;
  const parts = cut(rest.slice(' ('.length), '): ');
  if (!parts) return null;
  const notes: string[] = [];
  let duration = '';
  let failed = false;
  for (const raw of parts[0].split(',')) {
    const part = raw.trim();
    if (
      !part ||
      part === 'exit_code=0' ||
      part === 'status=ok' ||
      part === 'unknown duration'
    )
      continue;
    if (part.startsWith('exit_code=')) {
      failed = true;
      notes.push(`exit ${part.slice('exit_code='.length)}`);
    } else if (part.startsWith('status=')) {
      failed = true;
      notes.push(part.slice('status='.length));
    } else if (part === 'timed out') {
      failed = true;
      notes.push(part);
    } else if (part.startsWith('ran ')) duration = part.slice('ran '.length);
    else if (/^\d+(\.\d+)?s$/.test(part)) duration = part;
    else notes.push(part);
  }
  if (duration) notes.push(duration);
  const fields = parts[1].split(/\s+/).filter(Boolean);
  if (!cell && fields[0]?.includes('/'))
    fields[0] = fields[0].replace(/\/+$/, '').split('/').pop() || '/';
  let command = fields.join(' ');
  const characters = Array.from(command);
  if (characters.length > commandCap)
    command = `${characters.slice(0, commandCap - 1).join('')}…`;
  return { cell, host, outcome: notes.join(' · '), command, failed };
}

/**
 * The one-row summary of a note made only of job and cell completion lines,
 * or null for any other note.
 */
export function summarizeJobNote(text: string): string | null {
  const items: JobLine[] = [];
  for (const raw of text.split('\n')) {
    const line = raw.trim();
    if (!line) continue;
    const item = parseLine(line);
    if (!item) return null;
    items.push(item);
  }
  if (items.length === 0) return null;
  if (items.length === 1) {
    const [item] = items;
    const head = item.cell ? 'cell' : item.host ? `job on ${item.host}` : 'job';
    return [head, item.command, item.outcome].filter(Boolean).join(' · ');
  }
  const failed = items.filter((item) => item.failed).length;
  const cells = items.filter((item) => item.cell).length;
  const noun =
    cells === 0 ? 'jobs' : cells === items.length ? 'cells' : 'jobs and cells';
  let label = `${items.length} ${noun} finished`;
  if (failed > 0) label += ` (${failed} failed)`;
  if (items[0].command)
    label += ` · ${items[0].command} (+${items.length - 1})`;
  return label;
}
