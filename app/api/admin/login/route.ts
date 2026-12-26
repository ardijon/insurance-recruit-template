import { NextRequest, NextResponse } from "next/server";
import { createSessionValue, SESSION_COOKIE, CSRF_COOKIE, CSRF_MAX_AGE, newCsrfToken, verifyPassword, isPasswordSet, setPassword } from "@/lib/auth";
import { checkRateLimit, getRateLimitKey, resetRateLimit } from "@/lib/rate-limit";
import { ensureSchema } from "@/lib/db";
import { isDemoMode } from "@/lib/demo";
import { productionConfigErrors } from "@/lib/runtime";
import { consumeResetCode } from "@/lib/reset-code";

function configErrorResponse() {
  const errors = productionConfigErrors();
  if (errors.length === 0) return null;
  console.error("[runtime] production configuration incomplete:", errors.join("; "));
  return NextResponse.json(
    { error: "سایت هنوز کامل نصب نشده است" },
    { status: 503 },
  );
}

export async function GET(request: NextRequest) {
  const configError = configErrorResponse();
  if (configError) return configError;
  // Avoid leaking "is a password configured?" state to unauthenticated
  // clients without any throttling. Reuse the login rate-limit bucket.

  // Demo deployment with open admin (DEMO_OPEN_ADMIN=true): answer without
  // touching the DB (none exists on the Workers demo) and let the login page
  // show its one-click demo entry. Never true in buyer deployments.
  if (isDemoMode() && process.env.DEMO_OPEN_ADMIN === "true") {
    return NextResponse.json({ passwordSet: false, demoOpen: true });
  }

  if (!isDemoMode()) {
    const rlKey = getRateLimitKey(request);
    if (!(await checkRateLimit(rlKey))) {
      return NextResponse.json({ error: "Too many attempts" }, { status: 429 });
    }
  }

  await ensureSchema();
  const passwordSet = await isPasswordSet();
  return NextResponse.json({ passwordSet, demoOpen: false });
}

export async function POST(request: NextRequest) {
  const configError = configErrorResponse();
  if (configError) return configError;
  const demo = isDemoMode();
  const rlKey = getRateLimitKey(request);

  if (!demo) {
    if (!(await checkRateLimit(rlKey))) {
      return NextResponse.json({ error: "Too many attempts" }, { status: 429 });
    }
  }

  let body: { password?: string; new_password?: string; reset_code?: string; demo?: boolean };
  try {
    body = await request.json();
  } catch {
    return NextResponse.json({ error: "Invalid JSON body" }, { status: 400 });
  }

  // Demo mode: skip password verification (no real DB on the Workers demo)
  if (demo) {
    const token = `demo.${crypto.randomUUID()}`;
    const response = NextResponse.json({ success: true, demo: true });
    response.cookies.set(SESSION_COOKIE, token, {
      httpOnly: true,
      secure: process.env.NODE_ENV === "production",
      sameSite: "strict",
      path: "/",
      maxAge: 60 * 60 * 24,
    });
    response.cookies.set(CSRF_COOKIE, newCsrfToken(), {
      httpOnly: false,
      secure: process.env.NODE_ENV === "production",
      sameSite: "strict",
      path: "/",
      maxAge: CSRF_MAX_AGE,
    });
    return response;
  }

  await ensureSchema();
  const passwordConfigured = await isPasswordSet();

  if (body.reset_code !== undefined) {
    // Forgot-password reset: must present a valid Telegram-sent reset code.
    const newPassword = body.new_password ?? "";
    if (!newPassword || newPassword.length < 6) {
      return NextResponse.json(
        { error: "رمز عبور جدید باید حداقل ۶ کاراکتر باشد" },
        { status: 422 },
      );
    }
    const ok = await consumeResetCode(body.reset_code);
    if (!ok) {
      return NextResponse.json(
        { error: "کد بازیابی نامعتبر یا منقضی شده است" },
        { status: 401 },
      );
    }
    await setPassword(newPassword);
  } else if (!passwordConfigured) {
    // First login: setting the first password requires the recovery
    // password (ADMIN_PASSWORD secret) so a stranger who reaches a fresh
    // site first cannot claim it.
    const newPassword = body.new_password ?? "";
    if (!body.password || !(await verifyPassword(body.password))) {
      return NextResponse.json(
        { error: "رمز بازیابی نادرست است" },
        { status: 401 },
      );
    }
    if (newPassword.length < 6) {
      return NextResponse.json(
        { error: "رمز عبور باید حداقل ۶ کاراکتر باشد" },
        { status: 422 },
      );
    }
    await setPassword(newPassword);
  } else if (body.password && !(await verifyPassword(body.password))) {
    return NextResponse.json(
      { error: "رمز عبور اشتباه است" },
      { status: 401 },
    );
  } else if (!body.password) {
    return NextResponse.json(
      { error: "رمز عبور الزامی است" },
      { status: 401 },
    );
  }

  await resetRateLimit(rlKey);

  const token = await createSessionValue();
  const response = NextResponse.json({ success: true });
  response.cookies.set(SESSION_COOKIE, token, {
    httpOnly: true,
    secure: process.env.NODE_ENV === "production",
    sameSite: "strict",
    path: "/",
    maxAge: 60 * 60 * 24,
  });
  // Issue the double-submit CSRF cookie alongside the session so adminFetch
  // can mirror it into x-csrf-token on mutating requests (see admin-guard).
  response.cookies.set(CSRF_COOKIE, newCsrfToken(), {
    httpOnly: false,
    secure: process.env.NODE_ENV === "production",
    sameSite: "strict",
    path: "/",
    maxAge: CSRF_MAX_AGE,
  });

  return response;
}
