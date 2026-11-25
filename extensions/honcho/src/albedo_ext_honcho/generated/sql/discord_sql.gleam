import albedo_sqlite
import gleam/dynamic/decode
import gleam/option.{type Option}
import sqlight

/// Generated from src/albedo_ext_honcho/discord/sql/attempt.sql
pub fn attempt(
  db db: sqlight.Connection,
  attempted attempted: Int,
  id id: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_discord_jobs SET attempted=@attempted WHERE id=@id",
    on: db,
    with: [sqlight.int(attempted), sqlight.int(id)],
  )
}

/// Generated from src/albedo_ext_honcho/discord/sql/enqueue.sql
pub fn enqueue(
  db db: sqlight.Connection,
  session session: String,
  bot bot: String,
  epoch epoch: String,
  channel channel: String,
  author author: String,
  message message: String,
  token token: String,
  target target: String,
  content content: String,
  recall recall: Int,
  created created: Option(String),
  due due: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO honcho_discord_jobs(session,bot,epoch,channel,author,message,grant_token,target,content,recall,created,next_attempt) VALUES(@session,@bot,@epoch,@channel,@author,@message,@token,@target,@content,@recall,@created,@due) ON CONFLICT(bot,channel,message) DO NOTHING",
    on: db,
    with: [
      sqlight.text(session),
      sqlight.text(bot),
      sqlight.text(epoch),
      sqlight.text(channel),
      sqlight.text(author),
      sqlight.text(message),
      sqlight.text(token),
      sqlight.text(target),
      sqlight.text(content),
      sqlight.int(recall),
      sqlight.nullable(sqlight.text, created),
      sqlight.int(due),
    ],
  )
}

/// Generated from src/albedo_ext_honcho/discord/sql/finish.sql
pub fn finish(db db: sqlight.Connection, id id: Int) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM honcho_discord_jobs WHERE id=@id",
    on: db,
    with: [sqlight.int(id)],
  )
}

/// Generated from src/albedo_ext_honcho/discord/sql/forget_epoch.sql
pub fn forget_epoch(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM honcho_owner_epochs WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_honcho/discord/sql/forget_jobs.sql
pub fn forget_jobs(
  db db: sqlight.Connection,
  session session: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "DELETE FROM honcho_discord_jobs WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
  )
}

/// Generated from src/albedo_ext_honcho/discord/sql/owner_epoch.sql
pub fn owner_epoch(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT epoch FROM honcho_owner_epochs WHERE session=@session",
    on: db,
    with: [sqlight.text(session)],
    expecting: decode.field(0, decode.string, decode.success),
  )
}

/// Generated from src/albedo_ext_honcho/discord/sql/pending.sql
pub type PendingRow {
  PendingRow(
    id: Int,
    session: String,
    bot: String,
    epoch: String,
    channel: String,
    author: String,
    message: String,
    grant_token: String,
    target: String,
    content: String,
    recall: Int,
    created: Option(String),
    attempted: Int,
    next_attempt: Int,
    failures: Int,
  )
}

/// Generated from src/albedo_ext_honcho/discord/sql/pending.sql
pub fn pending(
  db db: sqlight.Connection,
  session session: String,
) -> Result(List(PendingRow), String) {
  albedo_sqlite.rows(
    "SELECT j.id,j.session,j.bot,j.epoch,j.channel,j.author,j.message,j.grant_token,j.target,j.content,j.recall,j.created,j.attempted,j.next_attempt,j.failures FROM honcho_discord_jobs j WHERE j.session=@session ORDER BY j.next_attempt,j.id LIMIT 1",
    on: db,
    with: [sqlight.text(session)],
    expecting: {
      use id <- decode.field(0, decode.int)
      use session <- decode.field(1, decode.string)
      use bot <- decode.field(2, decode.string)
      use epoch <- decode.field(3, decode.string)
      use channel <- decode.field(4, decode.string)
      use author <- decode.field(5, decode.string)
      use message <- decode.field(6, decode.string)
      use grant_token <- decode.field(7, decode.string)
      use target <- decode.field(8, decode.string)
      use content <- decode.field(9, decode.string)
      use recall <- decode.field(10, decode.int)
      use created <- decode.field(11, decode.optional(decode.string))
      use attempted <- decode.field(12, decode.int)
      use next_attempt <- decode.field(13, decode.int)
      use failures <- decode.field(14, decode.int)
      decode.success(PendingRow(
        id:,
        session:,
        bot:,
        epoch:,
        channel:,
        author:,
        message:,
        grant_token:,
        target:,
        content:,
        recall:,
        created:,
        attempted:,
        next_attempt:,
        failures:,
      ))
    },
  )
}

/// Generated from src/albedo_ext_honcho/discord/sql/remember_epoch.sql
pub fn remember_epoch(
  db db: sqlight.Connection,
  session session: String,
  epoch epoch: String,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "INSERT INTO honcho_owner_epochs(session,epoch) VALUES(@session,@epoch) ON CONFLICT(session) DO UPDATE SET epoch=excluded.epoch",
    on: db,
    with: [sqlight.text(session), sqlight.text(epoch)],
  )
}

/// Generated from src/albedo_ext_honcho/discord/sql/retry.sql
pub fn retry(
  db db: sqlight.Connection,
  due due: Int,
  id id: Int,
) -> Result(Nil, String) {
  albedo_sqlite.run(
    "UPDATE honcho_discord_jobs SET next_attempt=@due,failures=failures+1 WHERE id=@id",
    on: db,
    with: [sqlight.int(due), sqlight.int(id)],
  )
}

/// Generated from src/albedo_ext_honcho/discord/sql/sessions.sql
pub fn sessions(db db: sqlight.Connection) -> Result(List(String), String) {
  albedo_sqlite.rows(
    "SELECT DISTINCT session FROM honcho_discord_jobs ORDER BY session",
    on: db,
    with: [],
    expecting: decode.field(0, decode.string, decode.success),
  )
}
