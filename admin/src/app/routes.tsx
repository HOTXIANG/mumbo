import type { OpsAPIClient } from "../api/client.ts";
import type { AdminConfigResponse, AdminOverviewResponse, AdminRole, DashboardSparklines, WebhookDiagnosticsResponse } from "../api/types.ts";
import { AuditView } from "../features/audit/AuditView.tsx";
import { BansView } from "../features/bans/BansView.tsx";
import { ChannelsView } from "../features/channels/ChannelsView.tsx";
import { ConfigView } from "../features/config/ConfigView.tsx";
import { DeploymentOpsView } from "../features/config/DeploymentOpsView.tsx";
import { DashboardView } from "../features/dashboard/DashboardView.tsx";
import { EventsView } from "../features/events/EventsView.tsx";
import { InvitesView } from "../features/invites/InvitesView.tsx";
import { MCPDiagnosticsView } from "../features/mcp/MCPDiagnosticsView.tsx";
import { MediaOpsView } from "../features/media/MediaOpsView.tsx";
import { NodesView } from "../features/nodes/NodesView.tsx";
import { RolesView } from "../features/roles/RolesView.tsx";
import { RoomsView } from "../features/rooms/RoomsView.tsx";
import { UsersView } from "../features/users/UsersView.tsx";
import { WebhooksView } from "../features/webhooks/WebhooksView.tsx";
import type { Locale } from "../i18n/messages.ts";
import { t } from "../i18n/messages.ts";
import type { AppRoute } from "./routeUtils.ts";
import { ROUTES, canAccessRoute } from "./routeUtils.ts";

export { ROUTES, canAccessRoute, parseRoute, routeHref } from "./routeUtils.ts";
export type { AppRoute, RouteMeta } from "./routeUtils.ts";

interface RouteContentProps {
  route: AppRoute;
  client: OpsAPIClient;
  role: AdminRole;
  locale: Locale;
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
  client,
  role,
  locale,
  overview,
  config,
  webhooks,
  sparklines,
  referenceNowMs,
  selectedRoomName,
  onInspectRoom,
}: RouteContentProps) {
  const meta = ROUTES.find((item) => item.id === route);
  const allowed = canAccessRoute(role, route);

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

  if (route === "media") {
    return <MediaOpsView client={client} role={role} locale={locale} />;
  }

  if (route === "nodes") {
    return <NodesView client={client} role={role} locale={locale} />;
  }

  if (route === "users") {
    return <UsersView client={client} role={role} locale={locale} />;
  }

  if (route === "roles") {
    return <RolesView client={client} role={role} locale={locale} />;
  }

  if (route === "invites") {
    return (
      <InvitesView
        client={client}
        role={role}
        locale={locale}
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

  if (!allowed && meta) {
    return (
      <article class="card placeholder-card">
        <h2>{t(locale, meta.labelKey)}</h2>
        <div class="callout callout-warn" role="status">
          <span>
            {t(locale, "placeholder.roleNotice", {
              role: meta.minRole,
              current: role,
            })}
          </span>
        </div>
      </article>
    );
  }

  if (route === "policy") {
    return (
      <BansView
        client={client}
        role={role}
        locale={locale}
        referenceNowMs={referenceNowMs}
      />
    );
  }

  if (route === "events") {
    return <EventsView client={client} locale={locale} />;
  }

  if (route === "webhooks") {
    return <WebhooksView diagnostics={webhooks} locale={locale} />;
  }

  if (route === "audit") {
    return <AuditView client={client} locale={locale} />;
  }

  if (route === "mcp") {
    return <MCPDiagnosticsView client={client} locale={locale} />;
  }

  if (route === "config") {
    return <ConfigView config={config} locale={locale} />;
  }

  if (route === "ops") {
    return <DeploymentOpsView client={client} role={role} overview={overview} locale={locale} />;
  }

  const section = meta ? t(locale, meta.labelKey) : route;

  return (
    <article class="card placeholder-card">
      <h2>{t(locale, "placeholder.title", { section })}</h2>
      <p>{t(locale, "placeholder.detail")}</p>
    </article>
  );
}
