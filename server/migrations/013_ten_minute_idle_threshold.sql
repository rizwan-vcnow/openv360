-- v0.2 attendance foundation: use a ten-minute inactivity threshold by default.
-- Apply this to the existing single-organization installation as the approved pilot baseline.
ALTER TABLE settings ALTER COLUMN idle_threshold_sec SET DEFAULT 600;
UPDATE settings SET idle_threshold_sec = 600 WHERE id = 1;
