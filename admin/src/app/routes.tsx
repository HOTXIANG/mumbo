import type { AdminConfigResponse, AdminOverviewResponse, AdminRole, DashboardSparklines, WebhookDiagnosticsResponse } from "../api/types.ts";
import { DashboardView } from "../features/dashboard/DashboardView.tsx";
import type { Locale } from "../i18n/messages.ts";
import { t } from "../i18n/messages.ts";
import type { AppRoute } from "./routeUtils.ts";
import { ROUTES, canAccessRoute } from "./routeUtils.ts";

export { ROUTES, canAccessRoute, parseRoute, routeHref } from "./routeUtils.ts";
export type { AppRoute, RouteMeta } from "./routeUtils.ts";

interface RouteContentProps {
  route: AppRoute;
  role: AdminRole;
  locale: Locale;
  overview: AdminOverviewResponse | null;
  config: AdminConfigResponse | null;
  webhooks: WebhookDiagnosticsResponse | null;
  sparklines: DashboardSparklines;
  referenceNowMs?: number;
}

export function RouteContent({
  route,
  role,
  locale,
  overview,
  config,
  webhooks,
  sparklines,
  referenceNowMs,
}: RouteContentProps) {
  if (route === "dashboard") {
    if (!overview || !config) {
      return (
        <div class="card">
          <span style={{ color: "var(--text-muted)" }}>{t(locale, "app.loading")}</span>
        </div>
      );
    }
    return (
      <DashboardView
        locale={locale}
        overview={overview}
        config={config}
        webhooks={webhooks}
        sparklines={sparklines}
        referenceNowMs={referenceNowMs}
      />
    );
  }

  const meta = ROUTES.find((item) => item.id === route);
  const allowed = canAccessRoute(role, route);
  const section = meta ? t(locale, meta.labelKey) : route;

  return (
    <article class="card placeholder-card">
      <h2>{t(locale, "placeholder.title", { section })}</h2>
      <p>{t(locale, "placeholder.detail")}</p>
      {!allowed && meta ? (
        <div class="callout callout-warn" role="status">
          <span>
            {t(locale, "placeholder.roleNotice", {
              role: meta.minRole,
              current: role,
            })}
          </span>
        </div>
      ) : null}
    </article>
  );
}
