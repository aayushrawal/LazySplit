CREATE EXTENSION IF NOT EXISTS pgcrypto;

CREATE TABLE IF NOT EXISTS users (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  apple_subject text UNIQUE,
  google_subject text UNIQUE,
  email text,
  created_at timestamptz NOT NULL DEFAULT now(),
  deleted_at timestamptz
);

ALTER TABLE users ALTER COLUMN apple_subject DROP NOT NULL;
ALTER TABLE users ADD COLUMN IF NOT EXISTS google_subject text UNIQUE;

CREATE TABLE IF NOT EXISTS sessions (
  token_hash text PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  expires_at timestamptz NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS provider_connections (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  provider text NOT NULL CHECK (provider IN ('plaid', 'splitwise')),
  provider_item_id text,
  encrypted_token text NOT NULL,
  sync_cursor text,
  status text NOT NULL DEFAULT 'active',
  metadata jsonb NOT NULL DEFAULT '{}',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(user_id, provider, provider_item_id)
);

CREATE TABLE IF NOT EXISTS plaid_link_sessions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  link_token_hash text UNIQUE NOT NULL,
  encrypted_link_token text NOT NULL,
  state text NOT NULL DEFAULT 'pending' CHECK (state IN ('pending', 'processing', 'connected', 'exited', 'failed')),
  connected_count integer NOT NULL DEFAULT 0,
  error_message text,
  expires_at timestamptz NOT NULL DEFAULT now() + interval '30 minutes',
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS plaid_link_sessions_user_created_idx ON plaid_link_sessions(user_id, created_at DESC);

CREATE TABLE IF NOT EXISTS accounts (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  connection_id uuid REFERENCES provider_connections(id) ON DELETE SET NULL,
  external_id text,
  name text NOT NULL,
  mask text,
  currency_code text NOT NULL DEFAULT 'USD',
  UNIQUE(user_id, external_id)
);

ALTER TABLE accounts ADD COLUMN IF NOT EXISTS nickname text;

CREATE TABLE IF NOT EXISTS transactions (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  account_id uuid REFERENCES accounts(id) ON DELETE SET NULL,
  external_id text,
  source text NOT NULL CHECK (source IN ('plaid', 'csv')),
  merchant text NOT NULL,
  original_description text,
  transaction_date date NOT NULL,
  amount_minor bigint NOT NULL,
  currency_code text NOT NULL,
  pending boolean NOT NULL DEFAULT false,
  review_state text NOT NULL DEFAULT 'needsReview',
  fingerprint text NOT NULL,
  possible_duplicate_id uuid REFERENCES transactions(id),
  raw_category text,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now(),
  UNIQUE(user_id, source, external_id)
);

ALTER TABLE transactions ADD COLUMN IF NOT EXISTS category_detail text;
ALTER TABLE transactions ADD COLUMN IF NOT EXISTS city text;
ALTER TABLE transactions ADD COLUMN IF NOT EXISTS region text;
ALTER TABLE transactions ADD COLUMN IF NOT EXISTS country text;
ALTER TABLE transactions ADD COLUMN IF NOT EXISTS payment_channel text;
ALTER TABLE transactions ADD COLUMN IF NOT EXISTS is_credit boolean NOT NULL DEFAULT false;
ALTER TABLE transactions ADD COLUMN IF NOT EXISTS deleted_at timestamptz;
ALTER TABLE transactions ADD COLUMN IF NOT EXISTS combined_into uuid;
ALTER TABLE transactions ADD COLUMN IF NOT EXISTS is_combined boolean NOT NULL DEFAULT false;
CREATE INDEX IF NOT EXISTS transactions_combined_into_idx ON transactions(user_id, combined_into);
CREATE INDEX IF NOT EXISTS transactions_user_updated_idx ON transactions(user_id, updated_at, id);

CREATE TABLE IF NOT EXISTS splitwise_cache (
  user_id uuid PRIMARY KEY REFERENCES users(id) ON DELETE CASCADE,
  splitwise_user jsonb NOT NULL DEFAULT '{}',
  friends jsonb NOT NULL DEFAULT '[]',
  groups jsonb NOT NULL DEFAULT '[]',
  categories jsonb NOT NULL DEFAULT '[]',
  refreshed_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS friend_preferences (
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  splitwise_user_id bigint NOT NULL,
  alias text,
  sort_order integer,
  updated_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY(user_id, splitwise_user_id)
);

-- Opt-in only: existing aliases/order do not implicitly add a friend.
ALTER TABLE friend_preferences ADD COLUMN IF NOT EXISTS selected boolean NOT NULL DEFAULT false;

CREATE TABLE IF NOT EXISTS friend_groups (
  id uuid PRIMARY KEY DEFAULT gen_random_uuid(),
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  name text NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS friend_group_members (
  group_id uuid NOT NULL REFERENCES friend_groups(id) ON DELETE CASCADE,
  splitwise_user_id bigint NOT NULL,
  position integer NOT NULL DEFAULT 0,
  PRIMARY KEY(group_id, splitwise_user_id)
);

CREATE TABLE IF NOT EXISTS split_drafts (
  id uuid PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  transaction_id uuid NOT NULL,
  payload jsonb NOT NULL,
  state text NOT NULL DEFAULT 'queued',
  splitwise_expense_id bigint,
  marker text UNIQUE NOT NULL,
  created_at timestamptz NOT NULL DEFAULT now(),
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE TABLE IF NOT EXISTS outbox_backups (
  id uuid PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  transaction_id uuid NOT NULL REFERENCES transactions(id) ON DELETE CASCADE,
  snapshot jsonb NOT NULL,
  change_id uuid NOT NULL,
  revision integer NOT NULL DEFAULT 1,
  retired boolean NOT NULL DEFAULT false,
  updated_at timestamptz NOT NULL DEFAULT now()
);
CREATE UNIQUE INDEX IF NOT EXISTS outbox_active_transaction_idx ON outbox_backups(user_id, transaction_id) WHERE NOT retired;

CREATE TABLE IF NOT EXISTS idempotency_keys (
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  idempotency_key text NOT NULL,
  status_code integer,
  response jsonb,
  created_at timestamptz NOT NULL DEFAULT now(),
  PRIMARY KEY(user_id, idempotency_key)
);

CREATE TABLE IF NOT EXISTS devices (
  token text PRIMARY KEY,
  user_id uuid NOT NULL REFERENCES users(id) ON DELETE CASCADE,
  timezone text NOT NULL,
  digest_hour integer NOT NULL DEFAULT 19 CHECK (digest_hour BETWEEN 0 AND 23),
  enabled boolean NOT NULL DEFAULT true,
  last_digest_date date,
  updated_at timestamptz NOT NULL DEFAULT now()
);

CREATE INDEX IF NOT EXISTS transactions_user_review_idx ON transactions(user_id, review_state, transaction_date DESC);
CREATE INDEX IF NOT EXISTS transactions_user_account_date_idx ON transactions(user_id, account_id, transaction_date DESC);
CREATE INDEX IF NOT EXISTS transactions_user_fingerprint_idx ON transactions(user_id, fingerprint);
