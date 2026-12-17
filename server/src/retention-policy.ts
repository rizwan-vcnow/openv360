import type { Db } from "./db.js";

/** Require an explicit choice before an existing installation keeps data forever. */
export async function requireRetentionDecision(db: Db, env: NodeJS.ProcessEnv = process.env): Promise<void> {
  const { rows } = await db.query<{ retention_days: number; retention_policy_decided: boolean }>(
    "SELECT retention_days, retention_policy_decided FROM settings WHERE id = 1",
  );
  if (!rows[0] || rows[0].retention_policy_decided) return;

  const choice = env.OPENV360_RETENTION_DAYS;
  if (choice === undefined || !/^\d+$/.test(choice) || Number(choice) > 3650) {
    throw new Error(
      "retention is unlimited (0 days). Set OPENV360_RETENTION_DAYS to an explicit value from 0 to 3650 before starting; 30 is the production default, and 0 explicitly keeps data forever.",
    );
  }
  await db.query("UPDATE settings SET retention_days = $1, retention_policy_decided = true WHERE id = 1", [Number(choice)]);
  console.warn(`retention policy explicitly set to ${Number(choice)} days from OPENV360_RETENTION_DAYS`);
}
