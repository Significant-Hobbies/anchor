-- One owner-qualified native calendar publisher per hosted authority epoch.
-- This control table contains no provider credentials, calendar IDs or event IDs.
CREATE TABLE anchor_calendar_publishers (
  owner_id TEXT NOT NULL REFERENCES hosted_authorities(owner_id) ON DELETE CASCADE,
  epoch TEXT NOT NULL,
  device_id TEXT NOT NULL,
  revision TEXT NOT NULL,
  mapping_fingerprint TEXT NOT NULL,
  request_id TEXT NOT NULL,
  request_digest TEXT NOT NULL,
  PRIMARY KEY(owner_id,epoch)
);
-- calendar-receipt-fence
CREATE TABLE anchor_calendar_publisher_revisions (
  owner_id TEXT NOT NULL REFERENCES hosted_authorities(owner_id) ON DELETE CASCADE,
  epoch TEXT NOT NULL,
  revision TEXT NOT NULL,
  device_id TEXT NOT NULL,
  mapping_fingerprint TEXT NOT NULL,
  PRIMARY KEY(owner_id,epoch,revision)
);
-- calendar-receipt-fence
CREATE TRIGGER anchor_calendar_initial_revision AFTER INSERT ON anchor_calendar_publishers
WHEN NEW.device_id <> ''
BEGIN
  INSERT INTO anchor_calendar_publisher_revisions(owner_id,epoch,revision,device_id,mapping_fingerprint)
  VALUES(NEW.owner_id,NEW.epoch,NEW.revision,NEW.device_id,NEW.mapping_fingerprint);
END;
-- calendar-receipt-fence
CREATE TRIGGER anchor_calendar_next_revision AFTER UPDATE ON anchor_calendar_publishers
WHEN NEW.device_id <> ''
BEGIN
  INSERT INTO anchor_calendar_publisher_revisions(owner_id,epoch,revision,device_id,mapping_fingerprint)
  VALUES(NEW.owner_id,NEW.epoch,NEW.revision,NEW.device_id,NEW.mapping_fingerprint);
END;
-- calendar-receipt-fence
-- Prevent an in-flight publication from committing after a publisher transfer.
-- HostedStore also independently guards the owner epoch, grant and sequence.
CREATE TRIGGER anchor_calendar_apply_fence BEFORE INSERT ON hosted_receipts
WHEN substr(NEW.request_key,1,length('anchor:calendar:'))='anchor:calendar:'
BEGIN
  SELECT CASE WHEN NOT EXISTS (
    SELECT 1 FROM anchor_calendar_publishers p JOIN hosted_authorities h
      ON h.owner_id=p.owner_id AND h.epoch=p.epoch
    WHERE p.owner_id=NEW.owner_id AND h.state='active'
      AND p.revision=substr(NEW.request_key,length('anchor:calendar:')+1,36)
  ) THEN RAISE(ABORT,'calendar publisher changed') END;
END;
-- calendar-receipt-fence
CREATE TRIGGER anchor_calendar_terminal_clear AFTER UPDATE OF state ON hosted_authorities
WHEN NEW.state IN ('frozen','cancelled')
BEGIN
  DELETE FROM anchor_calendar_publishers WHERE owner_id=NEW.owner_id;
  DELETE FROM anchor_calendar_publisher_revisions WHERE owner_id=NEW.owner_id;
END;
