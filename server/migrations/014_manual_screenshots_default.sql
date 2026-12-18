-- v0.2 privacy default: screenshots are opt-in and requested manually by an administrator.
-- Existing installations switch off scheduled capture when this migration is applied.
ALTER TABLE settings ALTER COLUMN screenshots_enabled SET DEFAULT false;
UPDATE settings SET screenshots_enabled = false WHERE id = 1;
