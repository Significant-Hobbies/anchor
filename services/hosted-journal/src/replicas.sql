-- Product-specific grant identities. Apply only to the dedicated Anchor hosted journal D1.
CREATE TABLE anchor_replica_grants (
  owner_id TEXT NOT NULL REFERENCES hosted_authorities(owner_id),
  epoch TEXT NOT NULL,
  device_id TEXT NOT NULL,
  state TEXT NOT NULL CHECK(state IN ('active','revoked')),
  PRIMARY KEY(owner_id,epoch,device_id)
);
CREATE TABLE anchor_replica_receipts (
  owner_id TEXT NOT NULL REFERENCES hosted_authorities(owner_id),
  epoch TEXT NOT NULL,
  request_id TEXT NOT NULL,
  operation TEXT NOT NULL CHECK(operation IN ('add','revoke','replace')),
  device_id TEXT NOT NULL,
  replaced_device_id TEXT,
  expected_native_revision INTEGER NOT NULL,
  native_revision INTEGER NOT NULL,
  PRIMARY KEY(owner_id,epoch,request_id)
);
