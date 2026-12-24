import type { OpsAPIClient } from "../api/client.ts";
import type { AdminConfigResponse, AdminOverviewResponse, AdminRole, DashboardSparklines, WebhookDiagnosticsResponse } from "../api/types.ts";
import { ChannelsView } from "../features/channels/ChannelsView.tsx";
import { DashboardView } from "../features/dashboard/DashboardView.tsx";
import { RoomsView } from "../features/rooms/RoomsView.tsx";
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
  client: OpsAPIClient;
  overview: AdminOverviewResponse | null;
  config: AdminConfigResponse | null;
  webhooks: WebhookDiagnosticsResponse | null;
  sparklines: DashboardSparklines;
  referenceNowMs?: number;
  selectedRoomName?: string | null;
  onInspectRoom?: (roomName: string) => void;
}

export function RouteContent({
  route,
  role,
  locale,
  client,
  overview,
  config,
  webhooks,
  sparklines,
  referenceNowMs,
  selectedRoomName,
  onInspectRoom,
}: RouteContentProps) {
  if (route === "channels") {
    return (
      <ChannelsView
        client={client}
        role={role}
        locale={locale}
        onInspectRoom={onInspectRoom}
      />
    );
  }

  if (route === "rooms") {
    return (
      <RoomsView
        client={client}
        role={role}
        locale={locale}
        initialRoomName={selectedRoomName}
        referenceNowMs={referenceNowMs}
      />
    );
  }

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
