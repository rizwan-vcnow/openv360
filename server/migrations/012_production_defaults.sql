-- Set defaults for future rows. Existing settings are never inferred to be
-- unconfigured from administrator presence; setup marks a genuine first install
-- explicitly and the application applies defaults once through that marker.
ALTER TABLE settings ADD COLUMN retention_policy_decided boolean NOT NULL DEFAULT false;
ALTER TABLE settings ADD COLUMN production_defaults_applied boolean NOT NULL DEFAULT false;
ALTER TABLE settings ALTER COLUMN screenshot_interval_sec SET DEFAULT 600;
ALTER TABLE settings ALTER COLUMN screenshot_blur SET DEFAULT true;
ALTER TABLE settings ALTER COLUMN screenshot_idle_stop_sec SET DEFAULT 600;
ALTER TABLE settings ALTER COLUMN track_window_titles SET DEFAULT true;
ALTER TABLE settings ALTER COLUMN retention_days SET DEFAULT 30;

-- Existing finite policies are already explicit. Zero is ambiguous for an
-- upgraded database, so leave it undecided and let startup require operator input.
UPDATE settings SET retention_policy_decided = true WHERE id = 1 AND retention_days > 0;
