# Screenshot and activity privacy settings

New installations use screenshots every 10 minutes, whole-image blur enabled,
and pause screenshots after 10 continuous idle minutes. The agent applies blur
on the device before upload. **Blur affects the whole screenshot; it is not
selective masking and cannot reliably hide chosen fields while preserving the
rest of the image.** If a screen may show sensitive information, disable
screenshots or avoid displaying that information during tracked work.

The **Record window titles** setting is enabled by default. When enabled, the
agent stores the active application's window title, which can include document
names, browser page titles, or other text. When disabled, the agent continues
recording the application name but sends an empty window title. The setting is
enforced by the agent before it stores and uploads activity. Review it with the
organization's monitoring notice and data policy before enrolling devices.

The setup script marks a new installation explicitly. On its first startup only,
the server applies the production defaults and records that the one-time action
has completed in the database. Existing databases are never classified as fresh
based on whether they have an administrator, and migration 012 does not overwrite
their current settings. Do not manually add `OPENV360_FIRST_INSTALL=true` to an
existing installation's `.env`.

Fresh installations retain screenshots, activity segments, and clock events for
30 days. The retention sweep runs about 30 seconds after server startup and then
every six hours. It deletes screenshots taken strictly before the cutoff,
removes their files before deleting their database rows, deletes segments whose
`end_at` is strictly before the cutoff, and deletes session events whose `at`
timestamp is strictly before the cutoff. Records exactly at the cutoff remain.
A segment that began before the cutoff but ends on or after it remains in full.

An existing database with `retention_days = 0` will not start until an operator makes an explicit choice using
`OPENV360_RETENTION_DAYS` (valid values are 0–3650). Set it to `30` for the
production default or choose another value deliberately. Choosing `0` explicitly
keeps data forever. The setting and the explicit-decision marker are written to
the database during startup; remove the variable from `.env` after that startup
so future dashboard changes control the policy. Existing positive retention
settings are treated as explicit and are preserved.
