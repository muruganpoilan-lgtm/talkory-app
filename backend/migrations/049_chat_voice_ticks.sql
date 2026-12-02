-- Chat: voice messages, and delivered / read ticks.
-- Safe to run more than once; existing messages are unchanged.

-- What a message is: NULL = typed text, 'voice' = voice message (other kinds may be added later).
ALTER TABLE messages ADD COLUMN IF NOT EXISTS kind TEXT;

-- Voice messages: kind = 'voice', the audio file (private, in AVATAR_DIR/chat-voice) and its length in seconds.
ALTER TABLE messages ADD COLUMN IF NOT EXISTS audio_file TEXT;
ALTER TABLE messages ADD COLUMN IF NOT EXISTS audio_secs INT;

-- Delivered tick: set when the other person's app fetches the message (chat list, unread badge or the thread).
-- Read tick: the existing read_at, set when they open the thread.
-- The column is added once; only then are older messages marked delivered (the apps had already fetched them),
-- so restarting the server never marks new messages as delivered.
DO $$
BEGIN
  IF NOT EXISTS (SELECT 1 FROM information_schema.columns WHERE table_name = 'messages' AND column_name = 'delivered_at') THEN
    ALTER TABLE messages ADD COLUMN delivered_at TIMESTAMPTZ;
    UPDATE messages SET delivered_at = COALESCE(read_at, created_at);
  END IF;
END $$;

CREATE INDEX IF NOT EXISTS idx_messages_undelivered_user ON messages (user_id) WHERE delivered_at IS NULL;
CREATE INDEX IF NOT EXISTS idx_messages_undelivered_partner ON messages (partner_id) WHERE delivered_at IS NULL;
