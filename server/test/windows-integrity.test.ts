import fs from "node:fs/promises";
import path from "node:path";
import { fileURLToPath } from "node:url";
import { describe, expect, it } from "vitest";

const repoRoot = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "../..");

describe("Windows agent release integrity", () => {
  it("requires HTTPS and verifies the installer checksum before stopping an installed agent", async () => {
    const installer = await fs.readFile(path.join(repoRoot, "installer/install.ps1"), "utf8");
    expect(installer).toContain("server address must use HTTPS");
    expect(installer).toContain("$artifactUrl.sha256");
    expect(installer).toContain("^[A-Fa-f0-9]{64}$");
    expect(installer).toContain("Get-FileHash -Algorithm SHA256");
    expect(installer).toContain("downloaded installer does not match its SHA-256 checksum");
    expect(installer.indexOf("Get-FileHash -Algorithm SHA256")).toBeLessThan(
      installer.indexOf("Stop-Process -Force"),
    );
  });

  it("publishes a SHA-256 sidecar for the stable Windows installer", async () => {
    const workflow = await fs.readFile(path.join(repoRoot, ".github/workflows/release.yml"), "utf8");
    expect(workflow).toContain("sha256sum \"$windows_setup\"");
    expect(workflow).toContain("gh release upload \"$TAG\" out/*");
  });
});
