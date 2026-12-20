-- albedo: script
CREATE TABLE IF NOT EXISTS discord_bots (
 id TEXT PRIMARY KEY,
 session TEXT NOT NULL UNIQUE REFERENCES sessions(id) ON DELETE CASCADE,
 name TEXT NOT NULL,
 token TEXT NOT NULL,
 owner_id TEXT NOT NULL,
 enabled INTEGER NOT NULL DEFAULT 1 CHECK(enabled IN (0,1)),
 application_id TEXT,
 user_id TEXT,
 username TEXT,
 revision INTEGER NOT NULL DEFAULT 1,
 created_at INTEGER
);
CREATE TABLE IF NOT EXISTS discord_channels (
 bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,
 channel_id TEXT NOT NULL,
 guild_id TEXT,
 guild_name TEXT,
 channel_name TEXT,
 delivery TEXT NOT NULL CHECK(delivery IN ('turn','tool')),
 mentions_only INTEGER NOT NULL DEFAULT 0 CHECK(mentions_only IN (0,1)),
 PRIMARY KEY(bot,channel_id)
);
CREATE TABLE IF NOT EXISTS discord_allowed (
 bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,
 user_id TEXT NOT NULL,
 name TEXT,
 added_at INTEGER NOT NULL,
 PRIMARY KEY(bot,user_id)
);
CREATE TABLE IF NOT EXISTS discord_instructors (
 bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,
 user_id TEXT NOT NULL,
 name TEXT,
 added_at INTEGER NOT NULL,
 PRIMARY KEY(bot,user_id)
);
CREATE TABLE IF NOT EXISTS discord_requests (
 bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,
 user_id TEXT NOT NULL,
 username TEXT NOT NULL,
 preview TEXT NOT NULL,
 last_at INTEGER NOT NULL,
 count INTEGER NOT NULL DEFAULT 1,
 PRIMARY KEY(bot,user_id)
);
CREATE TABLE IF NOT EXISTS discord_cursors (
 bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,
 channel_id TEXT NOT NULL,
 last_seen TEXT NOT NULL,
 PRIMARY KEY(bot,channel_id)
);
CREATE TABLE IF NOT EXISTS discord_question_cards (
 set_id TEXT PRIMARY KEY NOT NULL,
 bot TEXT NOT NULL REFERENCES discord_bots(id) ON DELETE CASCADE,
 channel_id TEXT NOT NULL,
 message_id TEXT NOT NULL,
 draft TEXT NOT NULL DEFAULT '{}',
 open INTEGER NOT NULL DEFAULT 1 CHECK(open IN (0,1))
);
CREATE INDEX IF NOT EXISTS discord_question_cards_bot ON discord_question_cards(bot, open);
