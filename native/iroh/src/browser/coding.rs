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

/// Adds `accept-encoding: zstd` to a request's headers unless the caller set
/// that header or asked for an event stream. The decoder releases the last
/// window of a frame only when the frame ends, so a coded event stream would
/// hold its newest events back; an event stream is asked for as identity.
pub fn ask(headers: &mut Vec<(String, String)>) {
    let chosen = headers.iter().any(|(name, value)| {
        name.eq_ignore_ascii_case("accept-encoding")
            || name.eq_ignore_ascii_case("accept")
                && value.to_ascii_lowercase().contains("text/event-stream")
    });
    if chosen {
        return;
    }
    headers.push(("accept-encoding".into(), "zstd".into()));
}

/// Whether a response's body is zstd. When it is, drops `content-encoding`
/// and the `content-length` of the coded bytes, so the headers describe the
/// body the decoder yields.
pub fn coded(headers: &mut Vec<(String, String)>) -> bool {
    let coded = headers.iter().any(|(name, value)| {
        name.eq_ignore_ascii_case("content-encoding") && value.trim().eq_ignore_ascii_case("zstd")
    });
    if coded {
        headers.retain(|(name, _)| {
            !name.eq_ignore_ascii_case("content-encoding")
                && !name.eq_ignore_ascii_case("content-length")
        });
    }
    coded
}

/// A coded body that is not a zstd stream this decoder accepts: corrupt,
/// truncated, or declaring a window larger than [`MAX_WINDOW`].
#[derive(Debug)]
pub struct Invalid;

enum Step {
    /// Between frames: the next bytes are a frame header.
    Frame,
    /// Inside a skippable frame, with this many bytes left to discard.
    Skip { remaining: u32 },
    /// Inside a frame whose descriptor sets `checksum`.
    Block { checksum: bool },
}

/// Decodes a zstd stream that arrives in pieces of any size. Feed input with
/// [`push`](Self::push) and take output with [`next`](Self::next), which
/// decodes at most one block per call, so a highly compressed block never
/// expands more than 128 KiB at a time.
pub struct Decoder {
    frames: FrameDecoder,
    input: Vec<u8>,
    step: Step,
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
            step: Step::Frame,
        }
    }

    pub fn push(&mut self, bytes: &[u8]) {
        self.input.extend_from_slice(bytes);
    }

    /// Decodes the next frame header or block. `Ok(None)` means the input
    /// holds no complete one yet; `Ok(Some(bytes))` may be empty, since the
    /// decoder keeps the frame's last window until the frame ends.
    pub fn next(&mut self) -> Result<Option<Vec<u8>>, Invalid> {
        match self.step {
            Step::Frame => self.frame(),
            Step::Skip { remaining } => Ok(self.skip(remaining)),
            Step::Block { checksum } => self.block(checksum),
        }
    }

    /// Checks the end of the stream: it must end between frames.
    pub fn finish(&self) -> Result<(), Invalid> {
        match (&self.step, self.input.is_empty()) {
            (Step::Frame, true) => Ok(()),
            _ => Err(Invalid),
        }
    }

    fn frame(&mut self) -> Result<Option<Vec<u8>>, Invalid> {
        let Some(magic) = self.input.first_chunk::<4>() else {
            return Ok(None);
        };
        let magic = u32::from_le_bytes(*magic);
        if magic & 0xFFFF_FFF0 == 0x184D_2A50 {
            // A skippable frame: a length, then that many bytes to ignore,
            // discarded as they arrive.
            let Some(&[a, b, c, d]) = self.input.get(4..8) else {
                return Ok(None);
            };
            self.input.drain(..8);
            self.step = Step::Skip {
                remaining: u32::from_le_bytes([a, b, c, d]),
            };
            return Ok(Some(Vec::new()));
        }
        if magic != FRAME_MAGIC {
            return Err(Invalid);
        }
        let Some(&descriptor) = self.input.get(4) else {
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
        if self.input.len() < length {
            return Ok(None);
        }
        self.frames
            .reset(&self.input[..length])
            .map_err(|_| Invalid)?;
        self.input.drain(..length);
        self.step = Step::Block {
            checksum: descriptor & 4 != 0,
        };
        Ok(Some(Vec::new()))
    }

    fn skip(&mut self, remaining: u32) -> Option<Vec<u8>> {
        let count = self.input.len().min(remaining as usize);
        if count == 0 && remaining > 0 {
            return None;
        }
        self.input.drain(..count);
        let remaining = remaining - count as u32;
        self.step = if remaining == 0 {
            Step::Frame
        } else {
            Step::Skip { remaining }
        };
        Some(Vec::new())
    }

    fn block(&mut self, checksum: bool) -> Result<Option<Vec<u8>>, Invalid> {
        let Some(header) = self.input.first_chunk::<BLOCK_HEADER>() else {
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
        let length = BLOCK_HEADER + body + if last && checksum { CHECKSUM } else { 0 };
        if self.input.len() < length {
            return Ok(None);
        }
        let mut source = &self.input[..length];
        self.frames
            .decode_blocks(&mut source, BlockDecodingStrategy::UptoBlocks(1))
            .map_err(|_| Invalid)?;
        if !source.is_empty() {
            return Err(Invalid);
        }
        self.input.drain(..length);
        if last {
            self.step = Step::Frame;
        }
        Ok(Some(self.frames.collect().unwrap_or_default()))
    }
}

#[cfg(test)]
mod tests {
    use super::{Decoder, Invalid, MAX_BLOCK, MAX_WINDOW, ask, coded};
    use crate::testgen::{self, Rng};
    use ruzstd::encoding::{CompressionLevel, compress_to_vec};

    /// The window, in bytes, that a frame's window descriptor declares.
    fn window(descriptor: u8) -> usize {
        let base = 1usize << (10 + (descriptor >> 3));
        base + base / 8 * usize::from(descriptor & 7)
    }

    /// One frame of `content` in raw and RLE blocks of arbitrary sizes,
    /// without a content size, as a streaming encoder writes it when it
    /// flushes after each block. Returns the frame and, for each block, where
    /// it ends in the frame and how much content precedes that point.
    fn flushed_frame(
        rng: &mut Rng,
        content: &[u8],
        descriptor: u8,
    ) -> (Vec<u8>, Vec<(usize, usize)>) {
        let checksum = rng.chance(1, 4);
        let mut frame = 0xFD2F_B528u32.to_le_bytes().to_vec();
        frame.push(if checksum { 4 } else { 0 });
        frame.push(descriptor);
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
            if last && checksum {
                // Not verified: the decoder is built without the hash.
                frame.extend_from_slice(&rng.array::<4>());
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
                let (frame, ends) = flushed_frame(rng, &piece, descriptor);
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
                flushed_frame(rng, &content, 7 << 3).0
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
            let (frame, _) = flushed_frame(rng, &content, largest);
            assert_eq!(decode(rng, &frame, |_| 0, &content).unwrap(), content);
            let (frame, _) = flushed_frame(rng, &content, past);
            assert!(decode(rng, &frame, |_| 0, &content).is_err());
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
                assert!(decoder.input.is_empty(), "kept skipped bytes");
            }
            // The stream ended inside the skippable frame.
            assert!(decoder.finish().is_err());
        });
    }

    #[test]
    fn corrupt_streams_fail_without_panicking() {
        testgen::run("corrupt_streams_fail_without_panicking", 300, |rng| {
            let content = self::content(rng);
            let mut stream = compress_to_vec(content.as_slice(), CompressionLevel::Fastest);
            for _ in 0..1 + rng.below(4) {
                let at = rng.below(stream.len());
                stream[at] = rng.next() as u8;
            }
            // The decoder returns output or an error; it must not panic.
            let mut decoder = Decoder::new();
            for piece in stream.chunks(1 + rng.below(5000)) {
                decoder.push(piece);
                loop {
                    match decoder.next() {
                        Ok(Some(_)) => {}
                        Ok(None) => break,
                        Err(Invalid) => return,
                    }
                }
            }
            let _ = decoder.finish();
        });
    }

    #[test]
    fn requests_ask_for_zstd_unless_the_caller_chose() {
        let header = |name: &str, value: &str| (name.to_owned(), value.to_owned());
        let mut plain = vec![header("accept", "application/json")];
        ask(&mut plain);
        assert!(plain.contains(&header("accept-encoding", "zstd")));
        let mut chosen = vec![header("Accept-Encoding", "identity")];
        ask(&mut chosen);
        assert_eq!(chosen, vec![header("Accept-Encoding", "identity")]);
        let mut events = vec![header("accept", "Text/Event-Stream")];
        ask(&mut events);
        assert_eq!(events.len(), 1);

        let mut response = vec![
            header("content-type", "application/json"),
            header("Content-Encoding", "zstd"),
            header("content-length", "12"),
        ];
        assert!(coded(&mut response));
        assert_eq!(response, vec![header("content-type", "application/json")]);
        let mut identity = vec![header("content-length", "12")];
        assert!(!coded(&mut identity));
        assert_eq!(identity.len(), 1);
    }
}
