import fs from "node:fs/promises";
import os from "node:os";
import path from "node:path";
import crypto from "node:crypto";
import pg from "pg";
import { afterAll, describe, expect, it } from "vitest";
import { migrate, type Db } from "../src/db.js";
import { applyFirstInstallDefaults } from "../src/production-defaults.js";
import { requireRetentionDecision } from "../src/retention-policy.js";

const databaseUrl = process.env.DATABASE_URL;
const migrationsDir = path.resolve("migrations");
const pools: Db[] = [];
const scratchDirs: string[] = [];

async function isolatedDatabase(): Promise<{ db: Db; schema: string }> {
  const schema = `defaults_${crypto.randomUUID().replaceAll("-", "")}`;
  const bootstrap = new pg.Pool({ connectionString: databaseUrl! });
  await bootstrap.query(`CREATE SCHEMA "${schema}"`);
  await bootstrap.end();
  const db = new pg.Pool({
    connectionString: databaseUrl!,
    options: `-c search_path=${schema},public`,
  });
  pools.push(db);
  return { db, schema };
}

async function removeSchema(schema: string): Promise<void> {
  const bootstrap = new pg.Pool({ connectionString: databaseUrl! });
  await bootstrap.query(`DROP SCHEMA IF EXISTS "${schema}" CASCADE`);
  await bootstrap.end();
}

describe.skipIf(!databaseUrl)("production defaults migration", () => {
  afterAll(async () => {
    await Promise.all(pools.map((pool) => pool.end()));
    await Promise.all(scratchDirs.map((dir) => fs.rm(dir, { recursive: true, force: true })));
  });

  it("sets privacy and finite-retention defaults on a fresh database", async () => {
    const { db, schema } = await isolatedDatabase();
    try {
      await migrate(db, migrationsDir);
      await applyFirstInstallDefaults(db, { OPENV360_FIRST_INSTALL: "true" });
      const { rows } = await db.query<{
        screenshot_interval_sec: number;
        screenshot_blur: boolean;
        screenshot_idle_stop_sec: number;
        track_window_titles: boolean;
        retention_days: number;
        retention_policy_decided: boolean;
      }>("SELECT screenshot_interval_sec, screenshot_blur, screenshot_idle_stop_sec, track_window_titles, retention_days, retention_policy_decided FROM settings WHERE id = 1");
      expect(rows[0]).toEqual({
        screenshot_interval_sec: 600,
        screenshot_blur: true,
        screenshot_idle_stop_sec: 600,
        track_window_titles: true,
        retention_days: 30,
        retention_policy_decided: true,
      });
      await db.query("UPDATE settings SET screenshot_blur = false WHERE id = 1");
      // The persistent marker makes the first-install action one-shot even
      // while the setup-generated environment marker remains in .env.
      await applyFirstInstallDefaults(db, { OPENV360_FIRST_INSTALL: "true" });
      expect((await db.query("SELECT screenshot_blur FROM settings WHERE id = 1")).rows[0].screenshot_blur).toBe(false);
      await requireRetentionDecision(db, {});
    } finally {
      await removeSchema(schema);
    }
  });

  it("does not infer first install from the absence of administrators", async () => {
    const { db, schema } = await isolatedDatabase();
    const baselineDir = await fs.mkdtemp(path.join(os.tmpdir(), "openv360-migrations-before-012-no-admin-"));
    scratchDirs.push(baselineDir);
    try {
      for (const file of (await fs.readdir(migrationsDir)).filter((name) => name.endsWith(".sql") && name < "012_production_defaults.sql")) {
        await fs.copyFile(path.join(migrationsDir, file), path.join(baselineDir, file));
      }
      await migrate(db, baselineDir);
      await db.query("UPDATE settings SET screenshot_interval_sec = 240, screenshot_blur = false, track_window_titles = false WHERE id = 1");

      await migrate(db, migrationsDir);
      await applyFirstInstallDefaults(db, {});
      const { rows } = await db.query("SELECT screenshot_interval_sec, screenshot_blur, track_window_titles, production_defaults_applied FROM settings WHERE id = 1");
      expect(rows[0]).toEqual({
        screenshot_interval_sec: 240,
        screenshot_blur: false,
        track_window_titles: false,
        production_defaults_applied: false,
      });
    } finally {
      await removeSchema(schema);
    }
  });

  it("preserves configured settings for an existing administrator and requires an explicit unlimited-retention decision", async () => {
    const { db, schema } = await isolatedDatabase();
    const baselineDir = await fs.mkdtemp(path.join(os.tmpdir(), "openv360-migrations-before-012-"));
    scratchDirs.push(baselineDir);
    try {
      for (const file of (await fs.readdir(migrationsDir)).filter((name) => name.endsWith(".sql") && name < "012_production_defaults.sql")) {
        await fs.copyFile(path.join(migrationsDir, file), path.join(baselineDir, file));
      }
      await migrate(db, baselineDir);
      await db.query(
        "INSERT INTO admins (id, name, email, password_hash, created_at) VALUES ($1, 'Owner', 'owner@example.test', 'test-only', 1)",
        [crypto.randomUUID()],
      );
      await db.query(
        "UPDATE settings SET screenshot_interval_sec = 300, screenshot_blur = false, screenshot_idle_stop_sec = 0, track_window_titles = false, retention_days = 0 WHERE id = 1",
      );

      await migrate(db, migrationsDir);
      const { rows } = await db.query("SELECT screenshot_interval_sec, screenshot_blur, screenshot_idle_stop_sec, track_window_titles, retention_days, retention_policy_decided FROM settings WHERE id = 1");
      expect(rows[0]).toEqual({
        screenshot_interval_sec: 300,
        screenshot_blur: false,
        screenshot_idle_stop_sec: 0,
        track_window_titles: false,
        retention_days: 0,
        retention_policy_decided: false,
      });

      await expect(requireRetentionDecision(db, {})).rejects.toThrow(/OPENV360_RETENTION_DAYS/);
      await expect(requireRetentionDecision(db, { OPENV360_RETENTION_DAYS: "30" })).resolves.toBeUndefined();
      const afterDecision = await db.query<{ retention_days: number; retention_policy_decided: boolean }>("SELECT retention_days, retention_policy_decided FROM settings WHERE id = 1");
      expect(afterDecision.rows[0]).toEqual({ retention_days: 30, retention_policy_decided: true });
      await expect(requireRetentionDecision(db, {})).resolves.toBeUndefined();

      const second = await isolatedDatabase();
      try {
        await migrate(second.db, baselineDir);
        await second.db.query(
          "INSERT INTO admins (id, name, email, password_hash, created_at) VALUES ($1, 'Owner', 'second@example.test', 'test-only', 1)",
          [crypto.randomUUID()],
        );
        await second.db.query("UPDATE settings SET retention_days = 0 WHERE id = 1");
        await migrate(second.db, migrationsDir);
        await expect(requireRetentionDecision(second.db, { OPENV360_RETENTION_DAYS: "0" })).resolves.toBeUndefined();
        await expect(requireRetentionDecision(second.db, {})).resolves.toBeUndefined();
      } finally {
        await removeSchema(second.schema);
      }
    } finally {
      await removeSchema(schema);
    }
  });
});
