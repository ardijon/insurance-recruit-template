import { NextResponse } from "next/server";
import { productionConfigErrors } from "@/lib/runtime";

// Fail closed: a production deployment with missing secrets or demo flags
// serves a plain 503 instead of a half-open site. Details stay in logs.
export function middleware() {
  const errors = productionConfigErrors();
  if (errors.length === 0) return NextResponse.next();
  console.error("[runtime] production configuration incomplete:", errors.join("; "));
  return new NextResponse("سایت هنوز کامل نصب نشده است. لطفاً کمی بعد دوباره تلاش کنید.", {
    status: 503,
    headers: { "content-type": "text/plain; charset=utf-8", "cache-control": "no-store" },
  });
}

export const config = {
  matcher: ["/((?!_next/static|_next/image|favicon.ico).*)"],
};
