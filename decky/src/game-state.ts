export type GameState = "idle" | "playing" | "unknown";

type LifetimeEvent = { bRunning?: unknown; unAppID?: unknown; nInstanceID?: unknown };

// Steam may briefly report an empty list while rebuilding the gamepad UI.
// Require continuous current evidence on startup, resume, and after exits.
const IDLE_EVIDENCE_MS = 15_000;
const MAX_SAMPLE_GAP_MS = 5_000;

export class GameActivity {
  private readonly instances = new Map<string, boolean>();
  private emptySince: number | undefined;
  private lastSample: number | undefined;

  lifetime(event: LifetimeEvent): GameState {
    this.emptySince = undefined;
    const id = event.unAppID;
    const instance = event.nInstanceID;
    if (typeof event.bRunning !== "boolean" ||
        typeof id !== "number" || !Number.isSafeInteger(id) ||
        (id === 0 && (typeof instance !== "number" || !Number.isSafeInteger(instance) || instance < 0))) {
      return "unknown";
    }
    const key = `${id >>> 0}:${Number.isSafeInteger(instance) ? instance : ""}`;
    if (event.bRunning) this.instances.set(key, true);
    else this.instances.delete(key);
    return this.instances.size > 0 ? "playing" : "unknown";
  }

  sample(now: number, live: boolean, registration: boolean, anyRunning: unknown, apps: unknown): GameState {
    const gap = this.lastSample !== undefined && (now < this.lastSample || now - this.lastSample >= MAX_SAMPLE_GAP_MS);
    this.lastSample = now;
    const available = live && registration && typeof anyRunning === "boolean" && Array.isArray(apps);
    if (gap || !available) {
      this.emptySince = undefined;
      for (const key of this.instances.keys()) this.instances.set(key, false);
    }
    if (!available) return "unknown";
    if (anyRunning || apps.some(holdsUpdate)) {
      this.emptySince = undefined;
      return "playing";
    }

    this.emptySince ??= now;
    if (now - this.emptySince < IDLE_EVIDENCE_MS) {
      return this.instances.size > 0 ? "playing" : "unknown";
    }
    // A suspended UI can miss an exit callback. Discard old event evidence
    // only after both live Steam queries agree continuously that nothing runs.
    for (const [key, observed] of this.instances) {
      if (!observed) this.instances.delete(key);
    }
    return this.instances.size > 0 ? "playing" : "idle";
  }
}

function holdsUpdate(app: unknown): boolean {
  if (!app || typeof app !== "object") return true;
  const overview = app as { local_per_client_data?: { display_status?: unknown } };
  const status = overview.local_per_client_data?.display_status;
  // Unknown entries and unknown enum values are treated as active. Steam can
  // retain an exited overview in RunningApps, with ReadyToLaunch (11).
  return status !== 11;
}
