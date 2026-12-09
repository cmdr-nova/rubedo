//// A kernel ledger with no pending work. Tests override the callbacks they observe.

import albedo/kernel/link

pub fn new() -> link.Link {
  link.Link(
    persist: fn(_, _, _, _) { Ok(Nil) },
    ack: ignore,
    number: fn(_) { Ok(Nil) },
    renumber: fn(_, _) { Ok(Nil) },
    pending: fn() { Ok([]) },
    call: fn(_) { link.Fresh },
    reply: fn(_, _, _, _) { Ok(Nil) },
    record: ignore,
    forget: success,
    own: ignore,
    orphan: success,
    read_media: fn(_, _) { Error("no cell media") },
    lose: ignore,
  )
}

fn ignore(_: a) -> Nil {
  Nil
}

fn success() -> Result(Nil, String) {
  Ok(Nil)
}
