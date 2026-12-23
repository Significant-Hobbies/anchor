-- Dedicated hosted journal D1 only. Never apply to the existing product database or another product’s ledger.
CREATE TABLE hosted_authorities (
  owner_id TEXT PRIMARY KEY NOT NULL,
  google_pin TEXT NOT NULL UNIQUE,
  apple_pin TEXT NOT NULL UNIQUE,
  epoch TEXT NOT NULL UNIQUE,
  state TEXT NOT NULL CHECK (state IN ('staging', 'active', 'frozen', 'cancelled')),
  consent_revision INTEGER NOT NULL CHECK (consent_revision >= 1),
  mcp_allowed INTEGER NOT NULL CHECK (mcp_allowed IN (0, 1)),
  native_revision INTEGER NOT NULL CHECK (native_revision >= 1),
  native_allowed INTEGER NOT NULL CHECK (native_allowed IN (0, 1)),
  sequence INTEGER NOT NULL CHECK (sequence >= 0),
  record_count INTEGER NOT NULL CHECK (record_count >= 0),
  manifest_digest TEXT,
  manifest_count INTEGER
);
CREATE TABLE hosted_records (
  owner_id TEXT NOT NULL REFERENCES hosted_authorities(owner_id),
  kind TEXT NOT NULL,
  record_id TEXT NOT NULL,
  version TEXT NOT NULL,
  modified_at INTEGER NOT NULL,
  sequence INTEGER NOT NULL,
  batch_end INTEGER NOT NULL,
  sealed TEXT NOT NULL,
  digest_sealed TEXT NOT NULL,
  PRIMARY KEY (owner_id, kind, record_id)
);
CREATE TABLE hosted_changes (
  owner_id TEXT NOT NULL REFERENCES hosted_authorities(owner_id),
  sequence INTEGER NOT NULL,
  kind TEXT NOT NULL,
  record_id TEXT NOT NULL,
  version TEXT NOT NULL,
  modified_at INTEGER NOT NULL,
  batch_end INTEGER NOT NULL,
  sealed TEXT NOT NULL,
  PRIMARY KEY (owner_id, sequence)
);
CREATE TABLE hosted_receipts (
  owner_id TEXT NOT NULL REFERENCES hosted_authorities(owner_id),
  request_key TEXT NOT NULL,
  sealed TEXT NOT NULL,
  PRIMARY KEY (owner_id, request_key)
);
CREATE TABLE hosted_migrations (
  owner_id TEXT NOT NULL REFERENCES hosted_authorities(owner_id),
  migration_id TEXT NOT NULL,
  epoch TEXT NOT NULL,
  PRIMARY KEY (owner_id, migration_id)
);
