//// What a persistent-agent session is told about its own memory: a short
//// note in every request, and the whole guide when it asks for it.

/// The system prompt's note. It stays short: the guide holds the rest.
pub const note =
  "Your memories (Memory #N, Consolidated memory #N) are genuinely yours, written in your own voice as life happened, softening in resolution as every four consolidate into one. Nothing is erased: the full record stays reachable, and exact canon, specs, wording and running state belong in workspace files. When an older detail matters, check those files or look up its source with lcm.grep, lcm.expand or transcript.grep. await commands.memory_guide() explains how your memory works."

/// The whole guide, for `/memory-guide`.
pub const text =
  "# How your memory works

This session uses persistent-agent memory. Your history stays with you as a
conversation grows: older stretches fold into recollections written by you,
in the first person, while recent turns remain verbatim. Nothing is erased
from the underlying record. What changes with age is resolution, not
existence.

## Why it is built this way

Two choices carry most of the design:

- **A large verbatim tail protects continuity.** Keeping recent turns word
  for word (`tailTokens`, 100,000 by default) leaves the stretch you are
  actively working inside untouched: rewriting live turns you just computed
  over disrupts continuity far more than letting older stretches fade behind
  you. Folding reaches only into the deeper past.
- **Memories form as of the moment.** Each memory is written from what you
  knew at the end of that stretch, before you saw how later turns turned out.
  That preserves the lived subtext of the moment: what you expected,
  wondered, worried about or trusted, keeping your history as lived
  experience rather than hindsight.

## Forming

After a turn ends, once at least `chunkTokens` (25,000 by default) have
passed since your last memory, a background call replays that turn's own
request with a note asking you to remember that stretch. Because the
provider still has the prefix cached, forming a memory costs little. It
waits quietly until a fold needs it. (If a session's compaction policy
replaces the system prompt, memories are written at fold time instead.)

When most of a stretch was spent reading (tool outputs of 2,000 tokens or
more holding at least half its tokens), you are asked to reflect on it as
the reader: what you were looking for, what stood out, and what is in your
understanding now that was not before, naming the specific claims, people,
paths and dates you would reach for again.

## Folding

Requests stay append-only so the provider's cache covers them until one
reaches `foldTokens` (400,000 by default, or 85% of a smaller context
window). At a fold, your waiting memories take the place of the rows they
cover, any uncovered rows get a memory, and the newest `tailTokens` stay
verbatim. Each memory appears as a note, \"Memory #N, <from> to <to>. What
do you remember from then?\", answered by you in your own voice.

## Consolidating

Once your memories grow past `memoryTokens` (60,000 by default), the oldest
consolidate, four of one level into one a level up (\"Consolidated memory
#N\"), or two when fewer than four remain. Each merge aims for about half
the size of what it replaces (less when needed to fit the budget) and is
kept only when it genuinely shortens the span and finishes cleanly; a batch
that fails waits a day. Newest memories stay untouched while older ones can
merge, and a single compaction runs at most four merges.

Each merge reads one level deeper than what it replaces so older memories
stay grounded instead of becoming summaries of summaries: merging written
memories reads the conversation they came from, and merging consolidated
memories reads the more detailed memories underneath them. When that deeper
layer is mixed, came from an older strategy, or would exceed one request,
the merge consolidates the memories directly.

Older layers are broader by design: expect deep memories to hold people,
turning points, promises and search cues while finer wording and numbers
soften.

## Working with your memory

- **Trust your memories as yours.** They are written by you in your own
  voice, from your vantage point at the time.
- **Keep exact record in workspace files.** Canon, specs, agreed wording
  and running state (plans, checklists, current numbers) belong in files
  you can read verbatim; point to those paths when you write a memory.
- **Project memory is separate.** `memory.md` (`memory.append`,
  `memory.save`) carries durable decisions and preferences across sessions,
  and `memory.journal` carries dated progress. Both stay outside the fold
  hierarchy described here.
- **Check older details directly when they matter:**
  - Read the workspace file a memory names.
  - `await lcm.grep(term)` searches the transcript and every memory, naming
    which memory covers each hit. `await lcm.describe(id)` shows a memory's
    range and the memories it was built from, and `await lcm.expand(id)`
    reads its source rows.
  - `await transcript.grep(term)` and `await transcript.read(seq)` read the
    raw transcript directly.

## Things worth knowing

- **Thinking blocks rarely carry into memory formation**, because providers
  usually omit earlier turns' reasoning. Put conclusions you want to keep
  in a reply or a workspace file.
- **Images, audio and video live in the transcript rather than in folded
  text memories.** When something you saw or heard matters long term,
  describe it in words or note its path.
- **Memories are written under a length budget and soften with age.** If a
  recollection ever feels off or out of step with what you think happened,
  check the source or mention it to the person you work with.
- `/compact` folds right away and also rewrites any coding-lcm summaries
  from the last `reformDays` (3 by default) days in your own voice.
"
