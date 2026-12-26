// Runtime mode + production fail-closed checks (P0-C).
//
// APP_ENV is explicit: "production" for buyer sites, "demo" for the public
// demo deployment. When APP_ENV is unset we infer safely: a production
// build is production (never demo), local development stays development.

export type AppEnv = "production" | "demo" | "development";

export function getAppEnv(): AppEnv {
  const raw = process.env.APP_ENV?.trim().toLowerCase();
  if (raw === "production" || raw === "demo" || raw === "development") return raw;
  return process.env.NODE_ENV === "production" ? "production" : "development";
}

export function isProductionApp(): boolean {
  return getAppEnv() === "production";
}

// Demo is active only in the explicit demo environment. Local development
// may also opt in with DEMO_MODE=true. Production can never be demo, even
// if DEMO_MODE is switched on by mistake.
export function isDemoApp(): boolean {
  if (process.env.DEMO_MODE !== "true") return false;
  const env = getAppEnv();
  return env === "demo" || env === "development";
}

// Returns human-readable configuration problems that must stop a production
// deployment from serving anything. Empty array = safe to serve.
export function productionConfigErrors(): string[] {
  if (!isProductionApp()) return [];
  const errors: string[] = [];
  if (process.env.DEMO_MODE === "true") errors.push("DEMO_MODE must be false in production");
  if (process.env.DEMO_OPEN_ADMIN === "true") errors.push("DEMO_OPEN_ADMIN must be false in production");
  if (process.env.SEED_SAMPLE_DATA === "true") errors.push("SEED_SAMPLE_DATA must be false in production");
  const sessionSecret = process.env.SESSION_SECRET ?? "";
  if (sessionSecret.length < 32) errors.push("SESSION_SECRET is missing or shorter than 32 characters");
  if (!process.env.ADMIN_PASSWORD) errors.push("ADMIN_PASSWORD recovery secret is not set");
  return errors;
}

export class ProductionConfigError extends Error {
  constructor(errors: string[]) {
    super(`Production configuration is incomplete: ${errors.join("; ")}`);
    this.name = "ProductionConfigError";
  }
}

export function assertProductionConfig(): void {
  const errors = productionConfigErrors();
  if (errors.length > 0) throw new ProductionConfigError(errors);
}
