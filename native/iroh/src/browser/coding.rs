//! zstd content coding for paired responses. The bindings ask the daemon for
//! zstd, so a reply crosses the relay compressed, and decode it here, since no
//! browser decodes zstd through `DecompressionStream`. The page sees the
//! decoded representation, as it would from `fetch`.

use ruzstd::decoding::{BlockDecodingStrategy, FrameDecoder};

/// The largest window a frame may declare; the decoder holds that much
/// history for the response. The daemon compresses with a 64 KiB window
/// (`zstd_params` in `albedo_http_api.erl`), and a daemon from before that
/// limit declared level 1's 512 KiB. This is the CLI's cap
/// (`cli/internal/daemon/coding.go`), so both clients refuse the same frames.
pub const MAX_WINDOW: u64 = 8 << 20;

/// The largest block the format allows. A block header that claims more is
/// corrupt, so the decoder never buffers more than one such block of input.
const MAX_BLOCK: usize = 128 << 10;

const FRAME_MAGIC: u32 = 0xFD2F_B528;
const BLOCK_HEADER: usize = 3;
const CHECKSUM: usize = 4;

/// The longest `Accept` value the daemon parses; it refuses a longer one.
const MAX_ACCEPT: usize = 8192;

/// Adds `accept-encoding: zstd` to a request's headers unless the caller set
/// that header or the daemon could answer with an event stream. The decoder
/// releases the last window of a frame only when the frame ends, so a coded
/// event stream would hold its newest events back.
///
/// The daemon picks an event stream only when `Accept` gives
/// `text/event-stream` a quality above zero, through that type, `text/*`, or
/// `*/*` (`negotiate_accept` and `accepts_media` in the SDK's `http_api`).
/// Which routes can stream is the daemon's business, so any such `Accept`
/// is asked for as identity, and so is one the daemon would refuse. A request
/// with no `Accept` asks for zstd: the page names `text/event-stream` on every
/// event stream it opens.
pub fn ask(headers: &mut Vec<(String, String)>) {
    let mut accepts = headers
        .iter()
        .filter(|(name, _)| name.eq_ignore_ascii_case("accept"));
    let identity = headers
        .iter()
        .any(|(name, _)| name.eq_ignore_ascii_case("accept-encoding"))
        || accepts.any(|(_, value)| events_quality(value).is_none_or(|quality| quality > 0));
    if !identity {
        headers.push(("accept-encoding".into(), "zstd".into()));
    }
}

/// The quality, in thousandths, that an `Accept` value gives
/// `text/event-stream`, read as the daemon's `albedo_web/accept` reads it:
/// the best quality among the most specific matching ranges. `None` when the
/// daemon would refuse the value as malformed.
fn events_quality(value: &str) -> Option<u16> {
    if value.len() > MAX_ACCEPT {
        return None;
    }
    let mut best = None::<(u8, u16)>;
    for element in value.split(',').map(str::trim).filter(|e| !e.is_empty()) {
        let (name, quality) = media_range(element)?;
        let specificity = match name.as_str() {
            "text/event-stream" => 2,
            "text/*" => 1,
            "*/*" => 0,
            _ => continue,
        };
        best = match best {
            Some((found, _)) if found > specificity => best,
            Some((found, q)) if found == specificity => Some((found, q.max(quality))),
            _ => Some((specificity, quality)),
        };
    }
    Some(best.map_or(0, |(_, quality)| quality))
}

/// One element of an `Accept` value: its lowercase range and its quality.
/// Only a `q` parameter is read; a second one, an empty range, or a quality
/// that is not `0` to `1` with at most three decimals refuses the element.
fn media_range(element: &str) -> Option<(String, u16)> {
    // ASCII case folding names the same three ranges as Unicode folding.
    let element = element.to_ascii_lowercase();
    let mut parts = element.split(';');
    let name = parts.next().unwrap_or_default().trim().to_owned();
    let mut qualities = parts.filter_map(|parameter| match parameter.trim().split_once('=') {
        Some(("q", value)) => Some(value.trim()),
        _ => None,
    });
    let quality = match (qualities.next(), qualities.next()) {
        (None, _) => 1000,
        (Some(value), None) => quality(value)?,
        (Some(_), Some(_)) => return None,
    };
    (!name.is_empty()).then_some((name, quality))
}

fn quality(value: &str) -> Option<u16> {
    match value {
        "1" => Some(1000),
        "0" => Some(0),
        _ => {
            if let Some(zeros) = value.strip_prefix("1.") {
                (zeros.len() <= 3 && zeros.bytes().all(|b| b == b'0')).then_some(1000)
            } else {
                let digits = value.strip_prefix("0.")?;
                if digits.is_empty()
                    || digits.len() > 3
                    || !digits.bytes().all(|b| b.is_ascii_digit())
                {
                    return None;
                }
                // Thousandths: "0.5" is 500.
                Some((0..3).fold(0, |quality, at| {
                    let digit = digits.as_bytes().get(at).map_or(0, |b| b - b'0');
                    quality * 10 + u16::from(digit)
                }))
            }
        }
    }
}

/// Whether a response's body is zstd, which is when its `content-encoding`
/// fields, read in order as one list, name zstd and nothing else. When it is,
/// drops `content-encoding` and the `content-length` of the coded bytes, so
/// the headers describe the body the decoder yields. Any other coding list
/// leaves the body and every header as they arrived, as `fetch` does with a
/// coding it cannot decode, so the page never sees partly decoded bytes
/// labeled as decoded.
pub fn coded(headers: &mut Vec<(String, String)>) -> bool {
    let mut codings = headers
        .iter()
        .filter(|(name, _)| name.eq_ignore_ascii_case("content-encoding"))
        .flat_map(|(_, value)| value.split(','))
        .map(str::trim)
        .filter(|coding| !coding.is_empty());
    let zstd = codings
        .next()
        .is_some_and(|coding| coding.eq_ignore_ascii_case("zstd"))
        && codings.next().is_none();
    if zstd {
        headers.retain(|(name, _)| {
            !name.eq_ignore_ascii_case("content-encoding")
                && !name.eq_ignore_ascii_case("content-length")
        });
    }
    zstd
}

/// What reading a response body needs from the stream beneath it.
pub trait Source {
    type Error;
    /// The next bytes as they crossed the connection, or `None` at its end.
    async fn receive(&mut self) -> Result<Option<Vec<u8>>, Self::Error>;
    /// Whether the request was canceled.
    fn canceled(&self) -> bool;
    /// Lets the page run before more decoding.
    async fn pause(&mut self);
}

/// Decoding steps between pauses. Each frame header, block, or skipped piece
/// is one step, so a run of tiny blocks cannot keep the page busy.
const PAUSE_STEPS: u32 = 256;

/// Decoded bytes between pauses, so large blocks also share the page.
const PAUSE_BYTES: usize = 1 << 20;

/// The decoding done since the last pause.
#[derive(Default)]
struct Work {
    steps: u32,
    bytes: usize,
}

/// Why a body read stopped short of the body's end.
#[derive(Debug)]
pub enum Stop<E> {
    /// The request was canceled.
    Canceled,
    /// The coded body is not one the decoder accepts.
    Invalid,
    /// The stream beneath failed.
    Source(E),
    /// An earlier read already stopped.
    Failed,
}

/// A response body as the page reads it: the bytes as they arrive, or
/// decoded when the response is zstd. The bindings read every paired body
/// through this, and so do the helper's tests.
pub struct Body {
    state: State,
    work: Work,
}

enum State {
    Identity,
    Zstd(Box<Decoder>),
    Ended,
    Failed,
}

impl Body {
    /// The body of a response with `headers`, which [`coded`] adjusts.
    pub fn new(headers: &mut Vec<(String, String)>) -> Self {
        let state = if coded(headers) {
            State::Zstd(Box::new(Decoder::new()))
        } else {
            State::Identity
        };
        Self {
            state,
            work: Work::default(),
        }
    }

    /// The next bytes of the body, or `None` at its end. Decoded output is
    /// never empty. Once the request is canceled, every read fails. The
    /// decoder is dropped as soon as the body ends, fails, or is canceled.
    /// Decoding pauses every [`PAUSE_STEPS`] steps or [`PAUSE_BYTES`] bytes,
    /// counted across reads.
    pub async fn read<S: Source>(
        &mut self,
        source: &mut S,
    ) -> Result<Option<Vec<u8>>, Stop<S::Error>> {
        let result = self.next(source).await;
        match &result {
            Ok(Some(_)) => {}
            Ok(None) => self.state = State::Ended,
            Err(_) => self.state = State::Failed,
        }
        result
    }

    async fn next<S: Source>(&mut self, source: &mut S) -> Result<Option<Vec<u8>>, Stop<S::Error>> {
        if source.canceled() {
            return Err(Stop::Canceled);
        }
        let Self { state, work } = self;
        let decoder = match state {
            State::Identity => return source.receive().await.map_err(Stop::Source),
            State::Zstd(decoder) => decoder,
            State::Ended => return Ok(None),
            State::Failed => return Err(Stop::Failed),
        };
        loop {
            if work.steps >= PAUSE_STEPS || work.bytes >= PAUSE_BYTES {
                *work = Work::default();
                source.pause().await;
            }
            if source.canceled() {
                return Err(Stop::Canceled);
            }
            match decoder.next() {
                Ok(Some(bytes)) => {
                    work.steps += 1;
                    work.bytes += bytes.len();
                    if !bytes.is_empty() {
                        return Ok(Some(bytes));
                    }
                    continue;
                }
                Ok(None) => {}
                Err(Invalid) => return Err(Stop::Invalid),
            }
            match source.receive().await.map_err(Stop::Source)? {
                Some(bytes) => decoder.push(&bytes),
                None => {
                    return decoder
                        .finish()
                        .map(|()| None)
                        .map_err(|Invalid| Stop::Invalid);
                }
            }
        }
    }
}

/// A coded body that is not a zstd stream this decoder accepts: corrupt,
/// truncated, empty, failing its checksum or declared size, or declaring a
/// window larger than [`MAX_WINDOW`].
#[derive(Debug)]
pub struct Invalid;

enum Step {
    /// Between frames: the next bytes are a frame header.
    Frame,
    /// Inside a skippable frame, with this many bytes left to discard.
    Skip { remaining: u32 },
    /// Inside a frame.
    Block,
}

/// What the current frame's header declared, and what it has produced.
#[derive(Default)]
struct Frame {
    checksum: bool,
    size: Option<u64>,
    produced: u64,
}

/// Decodes a zstd stream that arrives in pieces of any size. Feed input with
/// [`push`](Self::push) and take output with [`next`](Self::next), which
/// decodes at most one block per call. The format allows a block 128 KiB of
/// output, but ruzstd checks a compressed block's output only while it runs
/// sequences: its literals may claim up to the 20-bit size field's 1 MiB, and
/// its sequences may add 128 KiB more. The decoder therefore holds at most the
/// frame's window, one block of input, and about 1.1 MiB of one block's
/// output, and one call returns at most the window and that output.
pub struct Decoder {
    frames: FrameDecoder,
    /// Input received and not yet decoded starts at `start`.
    input: Vec<u8>,
    start: usize,
    step: Step,
    frame: Frame,
    /// Whether a zstd frame has begun. A coded body holds at least one.
    started: bool,
}

impl Default for Decoder {
    fn default() -> Self {
        Self::new()
    }
}

impl Decoder {
    pub fn new() -> Self {
        let mut frames = FrameDecoder::new();
        frames.set_max_window_size(MAX_WINDOW);
        Self {
            frames,
            input: Vec::new(),
            start: 0,
            step: Step::Frame,
            frame: Frame::default(),
            started: false,
        }
    }

    fn rest(&self) -> &[u8] {
        &self.input[self.start..]
    }

    pub fn push(&mut self, bytes: &[u8]) {
        // Compact once per refill rather than once per block.
        self.input.drain(..self.start);
        self.start = 0;
        self.input.extend_from_slice(bytes);
    }

    /// Decodes the next frame header or block. `Ok(None)` means the input
    /// holds no complete one yet; `Ok(Some(bytes))` may be empty, since the
    /// decoder keeps the frame's last window until the frame ends.
    pub fn next(&mut self) -> Result<Option<Vec<u8>>, Invalid> {
        match self.step {
            Step::Frame => self.frame(),
            Step::Skip { remaining } => Ok(self.skip(remaining)),
            Step::Block => self.block(),
        }
    }

    /// Checks the end of the stream: it must end between frames, after at
    /// least one frame. A frame that decodes to nothing counts.
    pub fn finish(&self) -> Result<(), Invalid> {
        match (&self.step, self.rest().is_empty(), self.started) {
            (Step::Frame, true, true) => Ok(()),
            _ => Err(Invalid),
        }
    }

    fn frame(&mut self) -> Result<Option<Vec<u8>>, Invalid> {
        let Some(magic) = self.rest().first_chunk::<4>() else {
            return Ok(None);
        };
        let magic = u32::from_le_bytes(*magic);
        if magic & 0xFFFF_FFF0 == 0x184D_2A50 {
            // A skippable frame: a length, then that many bytes to ignore,
            // discarded as they arrive.
            let Some(&[a, b, c, d]) = self.rest().get(4..8) else {
                return Ok(None);
            };
            self.start += 8;
            self.step = Step::Skip {
                remaining: u32::from_le_bytes([a, b, c, d]),
            };
            return Ok(Some(Vec::new()));
        }
        if magic != FRAME_MAGIC {
            return Err(Invalid);
        }
        let Some(&descriptor) = self.rest().get(4) else {
            return Ok(None);
        };
        let single_segment = descriptor & 0x20 != 0;
        let content_size = match descriptor >> 6 {
            0 => usize::from(single_segment),
            1 => 2,
            2 => 4,
            _ => 8,
        };
        let dictionary = [0, 1, 2, 4][usize::from(descriptor & 3)];
        let length = 5 + usize::from(!single_segment) + dictionary + content_size;
        if self.rest().len() < length {
            return Ok(None);
        }
        self.frames
            .reset(&self.input[self.start..][..length])
            .map_err(|_| Invalid)?;
        self.start += length;
        self.step = Step::Block;
        self.started = true;
        self.frame = Frame {
            checksum: descriptor & 4 != 0,
            size: (content_size > 0).then(|| self.frames.content_size()),
            produced: 0,
        };
        Ok(Some(Vec::new()))
    }

    fn skip(&mut self, remaining: u32) -> Option<Vec<u8>> {
        let count = self.rest().len().min(remaining as usize);
        if count == 0 && remaining > 0 {
            return None;
        }
        self.start += count;
        let remaining = remaining - count as u32;
        self.step = if remaining == 0 {
            Step::Frame
        } else {
            Step::Skip { remaining }
        };
        Some(Vec::new())
    }

    fn block(&mut self) -> Result<Option<Vec<u8>>, Invalid> {
        let Some(header) = self.rest().first_chunk::<BLOCK_HEADER>() else {
            return Ok(None);
        };
        let header = u32::from_le_bytes([header[0], header[1], header[2], 0]);
        let last = header & 1 != 0;
        let size = (header >> 3) as usize;
        let body = match (header >> 1) & 3 {
            0 | 2 => size,
            1 => 1,
            _ => return Err(Invalid),
        };
        if size > MAX_BLOCK {
            return Err(Invalid);
        }
        let checksum = last && self.frame.checksum;
        let length = BLOCK_HEADER + body + if checksum { CHECKSUM } else { 0 };
        if self.rest().len() < length {
            return Ok(None);
        }
        let mut source = &self.input[self.start..][..length];
        self.frames
            .decode_blocks(&mut source, BlockDecodingStrategy::UptoBlocks(1))
            .map_err(|_| Invalid)?;
        if !source.is_empty() {
            return Err(Invalid);
        }
        self.start += length;
        let output = self.frames.collect().unwrap_or_default();
        self.frame.produced += output.len() as u64;
        if self
            .frame
            .size
            .is_some_and(|size| self.frame.produced > size)
        {
            return Err(Invalid);
        }
        if last {
            // The last block's output includes the frame's held window, so
            // the whole frame has now passed through the checksum.
            if checksum
                && self.frames.get_calculated_checksum() != self.frames.get_checksum_from_data()
            {
                return Err(Invalid);
            }
            if self
                .frame
                .size
                .is_some_and(|size| self.frame.produced != size)
            {
                return Err(Invalid);
            }
            self.step = Step::Frame;
        }
        Ok(Some(output))
    }
}

#[cfg(test)]
mod tests {
    use super::{
        Body, Decoder, Invalid, MAX_BLOCK, MAX_WINDOW, PAUSE_BYTES, PAUSE_STEPS, Source, State,
        Stop, ask, coded,
    };
    use crate::testgen::{self, Rng};
    use ruzstd::encoding::{CompressionLevel, compress_to_vec};

    /// The most one block decodes to: 1 MiB of literals and a block of
    /// sequence output, as the decoder's documentation states.
    const MAX_BLOCK_OUTPUT: usize = (1 << 20) + MAX_BLOCK;

    /// The window, in bytes, that a frame's window descriptor declares.
    fn window(descriptor: u8) -> usize {
        let base = 1usize << (10 + (descriptor >> 3));
        base + base / 8 * usize::from(descriptor & 7)
    }

    /// One frame of `content` in raw and RLE blocks of arbitrary sizes, as a
    /// streaming encoder writes it when it flushes after each block, with no
    /// checksum and declaring content size `size`, if any. Returns the frame
    /// and, for each block, where it ends in the frame and how much content
    /// precedes that point.
    fn flushed_frame(
        rng: &mut Rng,
        content: &[u8],
        descriptor: u8,
        size: Option<u64>,
    ) -> (Vec<u8>, Vec<(usize, usize)>) {
        let mut frame = 0xFD2F_B528u32.to_le_bytes().to_vec();
        frame.push(if size.is_some() { 0xC0 } else { 0 });
        frame.push(descriptor);
        if let Some(size) = size {
            frame.extend_from_slice(&size.to_le_bytes());
        }
        let largest = MAX_BLOCK.min(window(descriptor));
        let mut ends = Vec::new();
        let mut at = 0;
        loop {
            let size = rng.below(content.len() - at + 1).min(largest);
            let piece = &content[at..at + size];
            at += size;
            let last = at == content.len() && rng.chance(1, 2);
            let rle = !piece.is_empty() && piece.iter().all(|byte| *byte == piece[0]);
            let header = u32::from(last) | u32::from(rle) << 1 | (size as u32) << 3;
            frame.extend_from_slice(&header.to_le_bytes()[..3]);
            if rle {
                frame.push(piece[0]);
            } else {
                frame.extend_from_slice(piece);
            }
            ends.push((frame.len(), at));
            if last {
                return (frame, ends);
            }
        }
    }

    /// Text that compresses, with runs that become RLE blocks.
    fn content(rng: &mut Rng) -> Vec<u8> {
        let mut bytes = Vec::new();
        for _ in 0..rng.below(8) {
            match rng.below(3) {
                0 => bytes.extend(std::iter::repeat_n(b'x', rng.below(3 * MAX_BLOCK))),
                1 => bytes.extend_from_slice(rng.text(400).as_bytes()),
                _ => {
                    let word = rng.text(12);
                    for n in 0..rng.below(2000) {
                        bytes.extend_from_slice(format!("{word}{n},").as_bytes());
                    }
                }
            }
        }
        bytes
    }

    /// Feeds `stream` in arbitrary pieces, and after each piece checks what
    /// came out against `released`: the content that must be out once the
    /// stream up to that offset has arrived.
    fn decode(
        rng: &mut Rng,
        stream: &[u8],
        released: impl Fn(usize) -> usize,
        content: &[u8],
    ) -> Result<Vec<u8>, Invalid> {
        let mut decoder = Decoder::new();
        let mut out = Vec::new();
        let mut at = 0;
        while at < stream.len() {
            let most = *rng.pick(&[3, 64, 70_000]);
            let size = 1 + rng.below((stream.len() - at).min(most));
            decoder.push(&stream[at..at + size]);
            at += size;
            while let Some(bytes) = decoder.next()? {
                out.extend_from_slice(&bytes);
            }
            assert!(
                out.len() >= released(at),
                "held back released output at {at}"
            );
            assert_eq!(out, content[..out.len()]);
        }
        decoder.finish()?;
        Ok(out)
    }

    #[test]
    fn flushed_frames_decode_whatever_the_pieces() {
        testgen::run("flushed_frames_decode_whatever_the_pieces", 200, |rng| {
            let mut stream = Vec::new();
            let mut content = Vec::new();
            // Each flushed block's content is released once its block has
            // arrived, except the frame's last window, held until the frame
            // ends.
            let mut points = Vec::new();
            for _ in 0..1 + rng.below(3) {
                let piece = self::content(rng);
                let descriptor = rng.below(8 << 3) as u8;
                let size = rng.chance(1, 3).then_some(piece.len() as u64);
                let (frame, ends) = flushed_frame(rng, &piece, descriptor, size);
                let (base, frame_start) = (content.len(), stream.len());
                let total = piece.len();
                for (end, before) in ends {
                    let held = if end == frame.len() {
                        0
                    } else {
                        window(descriptor)
                    };
                    points.push((
                        frame_start + end,
                        base + before.saturating_sub(held).min(total),
                    ));
                }
                stream.extend_from_slice(&frame);
                content.extend_from_slice(&piece);
                if rng.chance(1, 3) {
                    let length = rng.below(20);
                    let skipped = rng.bytes(length);
                    stream.extend_from_slice(&(0x184D_2A53u32).to_le_bytes());
                    stream.extend_from_slice(&(skipped.len() as u32).to_le_bytes());
                    stream.extend_from_slice(&skipped);
                }
            }
            let released = |at: usize| {
                points
                    .iter()
                    .filter(|(end, _)| *end <= at)
                    .map(|(_, out)| *out)
                    .max()
                    .unwrap_or(0)
            };
            assert_eq!(decode(rng, &stream, released, &content).unwrap(), content);
        });
    }

    #[test]
    fn compressed_frames_decode_whatever_the_pieces() {
        testgen::run("compressed_frames_decode_whatever_the_pieces", 60, |rng| {
            let mut stream = Vec::new();
            let mut content = Vec::new();
            let mut ends = Vec::new();
            for _ in 0..1 + rng.below(3) {
                let piece = self::content(rng);
                stream.extend(compress_to_vec(piece.as_slice(), CompressionLevel::Fastest));
                content.extend_from_slice(&piece);
                ends.push((stream.len(), content.len()));
            }
            let released = |at: usize| {
                ends.iter()
                    .filter(|(end, _)| *end <= at)
                    .map(|(_, out)| *out)
                    .max()
                    .unwrap_or(0)
            };
            assert_eq!(decode(rng, &stream, released, &content).unwrap(), content);
        });
    }

    #[test]
    fn a_truncated_stream_is_refused() {
        testgen::run("a_truncated_stream_is_refused", 200, |rng| {
            let content = self::content(rng);
            let stream = if rng.chance(1, 2) {
                compress_to_vec(content.as_slice(), CompressionLevel::Fastest)
            } else {
                flushed_frame(rng, &content, 7 << 3, None).0
            };
            let cut = 1 + rng.below(stream.len() - 1);
            let result = decode(rng, &stream[..cut], |_| 0, &content);
            assert!(
                result.is_err(),
                "decoded a stream cut at {cut} of {}",
                stream.len()
            );
        });
    }

    #[test]
    fn a_window_past_the_limit_is_refused() {
        testgen::run("a_window_past_the_limit_is_refused", 50, |rng| {
            let length = rng.below(100);
            let content = rng.bytes(length);
            // Exactly 8 MiB, then the next window the descriptor can name.
            let (largest, past) = ((23 - 10) << 3, ((23 - 10) << 3) | 1);
            assert_eq!(window(largest) as u64, MAX_WINDOW);
            let (frame, _) = flushed_frame(rng, &content, largest, None);
            assert_eq!(decode(rng, &frame, |_| 0, &content).unwrap(), content);
            let (frame, _) = flushed_frame(rng, &content, past, None);
            assert!(decode(rng, &frame, |_| 0, &content).is_err());
        });
    }

    #[test]
    fn frames_that_fail_their_checks_are_refused() {
        testgen::run("frames_that_fail_their_checks_are_refused", 100, |rng| {
            let content = self::content(rng);
            // The encoder writes a checksum; flip one of its bits.
            let mut stream = compress_to_vec(content.as_slice(), CompressionLevel::Fastest);
            assert_ne!(stream[4] & 4, 0, "the encoder wrote no checksum");
            let at = stream.len() - 1 - rng.below(4);
            stream[at] ^= 1 << rng.below(8);
            assert!(decode(rng, &stream, |_| 0, &content).is_err());

            // A declared content size that the blocks do not match.
            let actual = content.len() as u64;
            let wrong = loop {
                let size = rng.between(actual.saturating_sub(300), actual + 300);
                if size != actual {
                    break size;
                }
            };
            let (frame, _) = flushed_frame(rng, &content, 7 << 3, Some(wrong));
            assert!(decode(rng, &frame, |_| 0, &content).is_err());
        });
        // A coded body must hold a frame; a skippable frame is not one.
        assert!(Decoder::new().finish().is_err());
        let mut skipped = 0x184D_2A50u32.to_le_bytes().to_vec();
        skipped.extend_from_slice(&0u32.to_le_bytes());
        let mut rng = Rng::new(testgen::seed(
            "frames_that_fail_their_checks_are_refused",
            0,
        ));
        assert!(decode(&mut rng, &skipped, |_| 0, &[]).is_err());
        // A frame of nothing is a complete, empty body.
        let empty = compress_to_vec(&[][..], CompressionLevel::Fastest);
        assert_eq!(decode(&mut rng, &empty, |_| 0, &[]).unwrap(), b"");
        let (empty, _) = flushed_frame(&mut rng, &[], 0, Some(0));
        assert_eq!(decode(&mut rng, &empty, |_| 0, &[]).unwrap(), b"");
    }

    #[test]
    fn one_step_decodes_at_most_one_block() {
        testgen::run("one_step_decodes_at_most_one_block", 20, |rng| {
            // Compressed blocks of RLE literals and no sequences. Each claims
            // up to the literals field's limit, past the format's block size,
            // which ruzstd does not check for such a block.
            let descriptor = rng.between(0, 13 << 3) as u8;
            let mut frame = 0xFD2F_B528u32.to_le_bytes().to_vec();
            frame.extend_from_slice(&[0, descriptor]);
            let blocks = 1 + rng.below(12);
            let mut total = 0;
            for n in 0..blocks {
                let literals = rng.between(1, (1 << 20) - 1) as u32;
                total += literals as usize;
                let last = u32::from(n + 1 == blocks);
                let header = last | 2 << 1 | 5 << 3;
                frame.extend_from_slice(&header.to_le_bytes()[..3]);
                frame.push((1 | 3 << 2 | (literals & 0xF) << 4) as u8);
                frame.push((literals >> 4) as u8);
                frame.push((literals >> 12) as u8);
                frame.extend_from_slice(&[b'a', 0]);
            }
            let mut decoder = Decoder::new();
            decoder.push(&frame);
            let mut out = 0;
            while let Some(bytes) = decoder.next().unwrap() {
                assert!(bytes.len() <= window(descriptor) + MAX_BLOCK_OUTPUT);
                out += bytes.len();
            }
            decoder.finish().unwrap();
            assert_eq!(out, total);
        });
    }

    #[test]
    fn a_skippable_frame_is_discarded_as_it_arrives() {
        testgen::run("a_skippable_frame_is_discarded_as_it_arrives", 50, |rng| {
            let length = rng.between(1 << 20, u64::from(u32::MAX)) as u32;
            let mut decoder = Decoder::new();
            decoder.push(&0x184D_2A5Fu32.to_le_bytes());
            decoder.push(&length.to_le_bytes());
            let mut sent = 0;
            while sent < 1 << 20 {
                let size = 1 + rng.below(40_000);
                let piece = rng.bytes(size);
                sent += piece.len();
                decoder.push(&piece);
                while decoder.next().unwrap().is_some() {}
                assert!(decoder.rest().is_empty(), "kept skipped bytes");
            }
            // The stream ended inside the skippable frame.
            assert!(decoder.finish().is_err());
        });
    }

    #[test]
    fn corrupt_streams_never_decode_to_other_bytes() {
        testgen::run("corrupt_streams_never_decode_to_other_bytes", 300, |rng| {
            let content = self::content(rng);
            let mut stream = compress_to_vec(content.as_slice(), CompressionLevel::Fastest);
            for _ in 0..1 + rng.below(4) {
                let at = rng.below(stream.len());
                stream[at] = rng.next() as u8;
            }
            // A changed stream may still be a valid one, such as a frame that
            // declares a different window, but then its checksum holds and it
            // decodes to the same content. It must not panic either way.
            let mut decoder = Decoder::new();
            let mut out = Vec::new();
            for piece in stream.chunks(1 + rng.below(5000)) {
                decoder.push(piece);
                loop {
                    match decoder.next() {
                        Ok(Some(bytes)) => out.extend_from_slice(&bytes),
                        Ok(None) => break,
                        Err(Invalid) => return,
                    }
                }
            }
            if decoder.finish().is_ok() {
                assert!(out == content, "decoded a corrupt stream to other bytes");
            }
        });
    }

    /// Chunks handed out one per receive, and a cancel switch.
    struct Chunks {
        chunks: std::collections::VecDeque<Vec<u8>>,
        canceled: bool,
        pauses: usize,
    }

    impl Source for Chunks {
        type Error = ();

        async fn receive(&mut self) -> Result<Option<Vec<u8>>, ()> {
            Ok(self.chunks.pop_front())
        }

        fn canceled(&self) -> bool {
            self.canceled
        }

        async fn pause(&mut self) {
            self.pauses += 1;
        }
    }

    fn zstd_body() -> Body {
        let mut headers = vec![("content-encoding".to_owned(), "zstd".to_owned())];
        Body::new(&mut headers)
    }

    #[tokio::test]
    async fn decoding_pauses_between_batches_of_steps() {
        testgen::run_async(
            "decoding_pauses_between_batches_of_steps",
            30,
            async |rng| {
                // Runs of empty blocks, which decode to nothing, between blocks
                // of a 128 KiB window's worth of content, all in one chunk.
                let mut frame = 0xFD2F_B528u32.to_le_bytes().to_vec();
                frame.extend_from_slice(&[0, 7 << 3]);
                let (mut steps, mut content) = (1, Vec::new());
                let blocks = 1 + rng.below(30);
                for n in 0..blocks {
                    let empty = rng.below(3000);
                    for _ in 0..empty {
                        frame.extend_from_slice(&[0, 0, 0]);
                    }
                    let last = n + 1 == blocks;
                    let size = rng.below(MAX_BLOCK);
                    let header = u32::from(last) | 1 << 1 | (size as u32) << 3;
                    frame.extend_from_slice(&header.to_le_bytes()[..3]);
                    frame.push(b'z');
                    content.extend(std::iter::repeat_n(b'z', size));
                    steps += empty + 1;
                    if last {
                        break;
                    }
                }
                let mut source = Chunks {
                    chunks: [frame].into(),
                    canceled: false,
                    pauses: 0,
                };
                let mut body = zstd_body();
                let mut out = Vec::new();
                while let Some(bytes) = body.read(&mut source).await.unwrap() {
                    out.extend_from_slice(&bytes);
                }
                assert!(out == content);
                let least = (steps / PAUSE_STEPS as usize).max(content.len() / PAUSE_BYTES);
                assert!(
                    source.pauses + 1 >= least,
                    "{} pauses for {steps} steps",
                    source.pauses
                );
            },
        )
        .await;
    }

    #[tokio::test]
    async fn a_canceled_body_yields_nothing_more_and_drops_its_decoder() {
        testgen::run_async(
            "a_canceled_body_yields_nothing_more_and_drops_its_decoder",
            100,
            async |rng| {
                // Many small blocks in one chunk, so the decoder holds
                // complete blocks it has not decoded yet.
                let length = 2000 + rng.below(20_000);
                let content = rng.bytes(length);
                let (frame, _) = flushed_frame(rng, &content, 0, None);
                let mut source = Chunks {
                    chunks: [frame].into(),
                    canceled: false,
                    pauses: 0,
                };
                let mut body = zstd_body();
                for _ in 0..rng.below(3) {
                    let _ = body.read(&mut source).await;
                }
                source.canceled = true;
                for _ in 0..3 {
                    assert!(matches!(
                        body.read(&mut source).await,
                        Err(Stop::Canceled | Stop::Failed)
                    ));
                    assert!(!matches!(body.state, State::Zstd(_)), "kept the decoder");
                }
            },
        )
        .await;
    }

    #[tokio::test]
    async fn a_finished_or_failed_body_drops_its_decoder() {
        testgen::run_async(
            "a_finished_or_failed_body_drops_its_decoder",
            100,
            async |rng| {
                let content = self::content(rng);
                let mut stream = compress_to_vec(content.as_slice(), CompressionLevel::Fastest);
                let corrupt = rng.chance(1, 2);
                if corrupt {
                    stream.truncate(rng.below(stream.len()));
                }
                let mut source = Chunks {
                    chunks: stream
                        .chunks(1 + rng.below(9000))
                        .map(<[u8]>::to_vec)
                        .collect(),
                    canceled: false,
                    pauses: 0,
                };
                let mut body = zstd_body();
                let mut out = Vec::new();
                let end = loop {
                    match body.read(&mut source).await {
                        Ok(Some(bytes)) => out.extend_from_slice(&bytes),
                        other => break other,
                    }
                };
                assert_eq!(end.is_err(), corrupt);
                assert!(!matches!(body.state, State::Zstd(_)), "kept the decoder");
                // Later reads repeat the outcome.
                assert_eq!(body.read(&mut source).await.is_err(), corrupt);
            },
        )
        .await;
    }

    /// The quality a list of `(range, quality)` gives `text/event-stream`:
    /// the best among the most specific ranges that match it.
    fn model_quality(ranges: &[(&str, u16)]) -> u16 {
        ["text/event-stream", "text/*", "*/*"]
            .iter()
            .find_map(|wanted| {
                ranges
                    .iter()
                    .filter(|(name, _)| name == wanted)
                    .map(|(_, quality)| *quality)
                    .max()
            })
            .unwrap_or(0)
    }

    /// `quality` thousandths as an `Accept` writes it, in one of its forms.
    fn written_quality(rng: &mut Rng, quality: u16) -> String {
        match quality {
            1000 => rng.pick(&["1", "1.", "1.0", "1.000"]).to_string(),
            0 => rng.pick(&["0", "0.0", "0.000"]).to_string(),
            q if q % 100 == 0 && rng.chance(1, 2) => format!("0.{}", q / 100),
            q => format!("0.{q:03}"),
        }
    }

    #[test]
    fn requests_ask_for_zstd_only_when_no_event_stream_can_answer() {
        testgen::run(
            "requests_ask_for_zstd_only_when_no_event_stream_can_answer",
            1000,
            |rng| {
                let names = [
                    "text/event-stream",
                    "text/*",
                    "*/*",
                    "application/json",
                    "text/html",
                    "image/*",
                    "application/problem+json",
                ];
                let ranges: Vec<(&str, u16)> = (0..rng.below(5))
                    .map(|_| {
                        let quality = *rng.pick(&[0, 1, 10, 100, 500, 999, 1000]);
                        (*rng.pick(&names), quality)
                    })
                    .collect();
                let mut elements = Vec::new();
                for (name, quality) in &ranges {
                    let name: String = name
                        .chars()
                        .map(|c| {
                            if rng.chance(1, 3) {
                                c.to_ascii_uppercase()
                            } else {
                                c
                            }
                        })
                        .collect();
                    let mut element = name;
                    if rng.chance(1, 3) {
                        element.push_str(" ; charset=utf-8");
                    }
                    if *quality != 1000 || rng.chance(1, 3) {
                        let space = *rng.pick(&["", " "]);
                        element.push_str(&format!(";{space}q={}", written_quality(rng, *quality)));
                    }
                    elements.push(element);
                }
                if rng.chance(1, 4) {
                    elements.insert(rng.below(elements.len() + 1), String::new());
                }
                let value = elements.join(*rng.pick(&[",", ", ", " ,"]));
                let mut headers = vec![("Accept".to_owned(), value.clone())];
                // A malformed element makes the daemon refuse the header.
                let malformed = rng.chance(1, 5);
                if malformed {
                    let broken = *rng.pick(&["q=2", "q=0.1234", "q=.5", "q=1.5", "q=0.5;q=0.5"]);
                    headers[0].1 = format!("{value},text/plain;{broken}");
                }
                let named = rng.chance(1, 6);
                if named {
                    headers.push(("Accept-Encoding".to_owned(), "identity".to_owned()));
                }
                let before = headers.clone();
                ask(&mut headers);
                let asked = !named && !malformed && model_quality(&ranges) == 0;
                let mut expected = before.clone();
                if asked {
                    expected.push(("accept-encoding".to_owned(), "zstd".to_owned()));
                }
                assert_eq!(headers, expected, "{before:?}");
            },
        );
        // No Accept at all asks for zstd; an oversized one does not.
        let mut plain = vec![];
        ask(&mut plain);
        assert_eq!(
            plain,
            vec![("accept-encoding".to_owned(), "zstd".to_owned())]
        );
        let mut long = vec![("accept".to_owned(), "application/json,".repeat(500))];
        ask(&mut long);
        assert_eq!(long.len(), 1);
    }

    #[test]
    fn only_a_sole_zstd_coding_is_decoded() {
        testgen::run("only_a_sole_zstd_coding_is_decoded", 500, |rng| {
            // A coding list, split over fields at arbitrary commas, with
            // arbitrary case, spacing, and empty elements.
            let codings: Vec<&str> = (0..rng.below(4))
                .map(|_| *rng.pick(&["zstd", "gzip", "br", "identity", "zstd"]))
                .collect();
            let mut headers = vec![
                ("content-type".to_owned(), "application/json".to_owned()),
                ("Content-Length".to_owned(), "12".to_owned()),
            ];
            let mut field = String::new();
            for (n, coding) in codings.iter().enumerate() {
                let coding: String = coding
                    .chars()
                    .map(|c| {
                        if rng.chance(1, 2) {
                            c.to_ascii_uppercase()
                        } else {
                            c
                        }
                    })
                    .collect();
                field.push_str(rng.pick(&["", " ", "\t"]));
                field.push_str(&coding);
                field.push_str(rng.pick(&["", " "]));
                if rng.chance(1, 5) {
                    field.push_str(", ");
                }
                if n + 1 < codings.len() {
                    if rng.chance(1, 2) {
                        let name = *rng.pick(&["content-encoding", "Content-Encoding"]);
                        headers.push((name.to_owned(), std::mem::take(&mut field)));
                    } else {
                        field.push(',');
                    }
                }
            }
            if !codings.is_empty() {
                headers.push(("content-encoding".to_owned(), field));
            }
            let before = headers.clone();
            let sole = codings == ["zstd"];
            assert_eq!(coded(&mut headers), sole, "{before:?}");
            if sole {
                assert_eq!(
                    headers,
                    vec![("content-type".to_owned(), "application/json".to_owned())]
                );
            } else {
                assert_eq!(headers, before);
            }
        });
    }
}
