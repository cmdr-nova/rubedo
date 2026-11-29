//! Deterministic input generation for the property and fuzz tests.
//!
//! Each case gets its own seed derived from the test name and case index, so a
//! failing case can be replayed with `Rng::new(seed)`. A failing case prints
//! its seed through [`Report`] while the panic unwinds.

#![allow(dead_code)]

/// A xorshift64* generator. It is not for cryptography, only for test inputs.
pub struct Rng(u64);

impl Rng {
    pub fn new(seed: u64) -> Self {
        Self(seed | 1)
    }

    pub fn next(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        x.wrapping_mul(0x2545_f491_4f6c_dd1d)
    }

    /// A value in `0..bound`; `bound` must be positive.
    pub fn below(&mut self, bound: usize) -> usize {
        (self.next() % bound as u64) as usize
    }

    /// A value in `low..=high`.
    pub fn between(&mut self, low: u64, high: u64) -> u64 {
        low + self.next() % (high - low + 1)
    }

    /// True with probability `numerator / denominator`.
    pub fn chance(&mut self, numerator: usize, denominator: usize) -> bool {
        self.below(denominator) < numerator
    }

    pub fn pick<'a, T>(&mut self, items: &'a [T]) -> &'a T {
        &items[self.below(items.len())]
    }

    pub fn array<const N: usize>(&mut self) -> [u8; N] {
        let mut bytes = [0; N];
        self.fill(&mut bytes);
        bytes
    }

    pub fn fill(&mut self, bytes: &mut [u8]) {
        for byte in bytes {
            *byte = self.next() as u8;
        }
    }

    pub fn bytes(&mut self, len: usize) -> Vec<u8> {
        let mut bytes = vec![0; len];
        self.fill(&mut bytes);
        bytes
    }

    /// A string of `len` characters drawn from `alphabet`.
    pub fn string_from(&mut self, alphabet: &[u8], len: usize) -> String {
        (0..len).map(|_| *self.pick(alphabet) as char).collect()
    }

    /// Arbitrary text, including quotes, escapes, controls and non-ASCII.
    pub fn text(&mut self, max: usize) -> String {
        const PIECES: &[&str] = &[
            "a",
            "Z",
            "0",
            "-",
            "_",
            ".",
            "/",
            " ",
            "\"",
            "\\",
            "\0",
            "\n",
            "\t",
            "\u{7f}",
            ",",
            ":",
            "{",
            "}",
            "é",
            "→",
            "\u{1f600}",
            "\u{2028}",
            "%",
            "=",
        ];
        let len = self.below(max + 1);
        (0..len).map(|_| *self.pick(PIECES)).collect()
    }

    /// Applies one random mutation: flip a bit, truncate, duplicate a range,
    /// delete a range, or insert a random byte.
    pub fn mutate(&mut self, input: &mut Vec<u8>) {
        if input.is_empty() {
            input.push(self.next() as u8);
            return;
        }
        match self.below(5) {
            0 => {
                let index = self.below(input.len());
                input[index] ^= 1 << self.below(8);
            }
            1 => input.truncate(self.below(input.len())),
            2 => {
                let start = self.below(input.len());
                let end = start + self.below(input.len() - start) + 1;
                let copy = input[start..end].to_vec();
                let at = self.below(input.len() + 1);
                input.splice(at..at, copy);
            }
            3 => {
                let start = self.below(input.len());
                let end = start + self.below(input.len() - start) + 1;
                input.drain(start..end);
            }
            _ => {
                let at = self.below(input.len() + 1);
                input.insert(at, self.next() as u8);
            }
        }
    }
}

/// The seed for case `index` of test `name`.
pub fn seed(name: &str, index: u64) -> u64 {
    // FNV-1a keeps seeds stable across Rust versions, unlike `DefaultHasher`.
    let mut hash = 0xcbf2_9ce4_8422_2325u64;
    for byte in name.bytes() {
        hash = (hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3);
    }
    hash ^ index.wrapping_mul(0x9e37_79b9_7f4a_7c15)
}

/// Prints the test name and seed when dropped during a panic.
struct Report<'a> {
    name: &'a str,
    seed: u64,
}

impl Drop for Report<'_> {
    fn drop(&mut self) {
        if std::thread::panicking() {
            eprintln!("{} failed for seed {:#018x}", self.name, self.seed);
        }
    }
}

/// Runs `count` generated cases of test `name`.
pub fn run(name: &str, count: u64, mut case: impl FnMut(&mut Rng)) {
    for index in 0..count {
        let seed = seed(name, index);
        let _report = Report { name, seed };
        case(&mut Rng::new(seed));
    }
}

/// Runs `count` generated cases of async test `name`, one after another.
pub async fn run_async(name: &str, count: u64, mut case: impl AsyncFnMut(&mut Rng)) {
    for index in 0..count {
        let seed = seed(name, index);
        let _report = Report { name, seed };
        case(&mut Rng::new(seed)).await;
    }
}
