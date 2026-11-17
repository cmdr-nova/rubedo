//// Canonical extension-facing values, shared by daemon persistence and SDK operations.

pub type Member {
  Member(
    session: String,
    parent: String,
    name: String,
    depth: Int,
    closed: Bool,
  )
}

pub type Address {
  Address(session: String, name: String)
}

pub type Stub {
  Stub(
    member: String,
    relation: String,
    name: String,
    peer: String,
    host: String,
  )
}

pub type Destination {
  Here(Address)
  There(Address, peer: String, host: String)
}
