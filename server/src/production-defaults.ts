import type { Db } from "./db.js";

/** Apply production defaults only when setup explicitly marked a new installation. */
export async function applyFirstInstallDefaults(db: Db, env: NodeJS.ProcessEnv = process.env): Promise<void> {
  if (env.OPENV360_FIRST_INSTALL !== "true") return;

  await db.query(`
    UPDATE settings
    SET screenshot_interval_sec = 600,
        screenshot_blur = true,
        screenshot_idle_stop_sec = 600,
        track_window_titles = true,
        retention_days = 30,
        retention_policy_decided = true,
        production_defaults_applied = true
    WHERE id = 1 AND production_defaults_applied = false
  `);
}
