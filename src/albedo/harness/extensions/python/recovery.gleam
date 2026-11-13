//// Attachment policy only. The native driver owns connection identities,
//// timers, protocol state and all effects. Times here are monotonic milliseconds.

import gleam/int
import gleam/option.{type Option, None, Some}

pub type Place {
  Local
  Remote
}

pub type Reattach {
  AttachAgain
  Orphan
  Expire
}

pub type Reachability {
  Gone
  Stopped
  Busy
}

pub type Hello {
  ConfirmLoss
  RetryConnection
  AwaitHello
}

// A remote connection with a grace deadline is bounded by that deadline,
// not the local attempt limit. Losing SSH alone does not prove kernel death.
pub fn reattach(
  place: Place,
  attempts: Int,
  give_up: Option(Int),
  now: Int,
) -> Reattach {
  case place, give_up {
    Remote, Some(deadline) ->
      case now >= deadline {
        True -> Expire
        False -> AttachAgain
      }
    _, _ if attempts >= 40 -> Orphan
    _, _ -> AttachAgain
  }
}

pub fn lost_at(
  place: Place,
  give_up: Option(Int),
  grace_seconds: Int,
  now: Int,
) -> Option(Int) {
  case place, give_up {
    Remote, None -> Some(now + { grace_seconds + 60 } * 1000)
    _, _ -> give_up
  }
}

pub fn backoff(place: Place, attempts: Int) -> Int {
  let maximum = case place {
    Local -> 2000
    Remote -> 30_000
  }
  int.min(maximum, 50 * power_of_two(int.min(attempts, 10)))
}

fn power_of_two(exponent: Int) -> Int {
  case exponent <= 0 {
    True -> 1
    False -> 2 * power_of_two(exponent - 1)
  }
}

pub fn no_hello(reachability: Reachability) -> Hello {
  case reachability {
    Gone -> ConfirmLoss
    Stopped -> RetryConnection
    Busy -> AwaitHello
  }
}

// Only a local process inspection can contradict a bridge's "gone" result.
pub fn confirmed_gone(place: Place, local_process_exists: Bool) -> Bool {
  case place {
    Local -> !local_process_exists
    Remote -> True
  }
}

pub fn hello_deadline(
  place: Place,
  awaiting_attach_hello: Bool,
  hello_by: Int,
  startup_by: Int,
) -> Int {
  case place, awaiting_attach_hello {
    Local, True -> int.min(hello_by, startup_by)
    _, _ -> startup_by
  }
}

pub type ReattachTimer(identity) {
  ReattachTimer(armed: Option(identity), connection_open: Bool)
}

// Canceling a native timer cannot retract a message already in the mailbox.
pub fn accepts_timer(timer: ReattachTimer(identity), fired: identity) -> Bool {
  case timer {
    ReattachTimer(Some(armed), False) -> armed == fired
    _ -> False
  }
}
