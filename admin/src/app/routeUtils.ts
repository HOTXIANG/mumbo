import { hasRole } from "../api/client.ts";
import type { AdminRole } from "../api/types.ts";
import type { MessageKey } from "../i18n/messages.ts";

export type AppRoute =
  | "dashboard"
  | "channels"
  | "rooms"
  | "media"
  | "nodes"
  | "users"
  | "roles"
  | "invites"
  | "policy"
  | "events"
  | "webhooks"
  | "audit"
  | "mcp"
  | "config"
  | "ops";

export interface RouteMeta {
  id: AppRoute;
  labelKey: MessageKey;
  minRole: AdminRole;
  implemented: boolean;
}

export const ROUTES: ReadonlyArray<RouteMeta> = [
  { id: "dashboard", labelKey: "nav.dashboard", minRole: "viewer", implemented: true },
  { id: "channels", labelKey: "nav.channels", minRole: "viewer", implemented: true },
  { id: "rooms", labelKey: "nav.rooms", minRole: "viewer", implemented: true },
  { id: "media", labelKey: "nav.media", minRole: "viewer", implemented: true },
  { id: "nodes", labelKey: "nav.nodes", minRole: "viewer", implemented: true },
  { id: "users", labelKey: "nav.users", minRole: "viewer", implemented: true },
  { id: "roles", labelKey: "nav.roles", minRole: "viewer", implemented: true },
  { id: "invites", labelKey: "nav.invites", minRole: "viewer", implemented: true },
  { id: "policy", labelKey: "nav.policy", minRole: "viewer", implemented: true },
  { id: "events", labelKey: "nav.events", minRole: "viewer", implemented: true },
  { id: "webhooks", labelKey: "nav.webhooks", minRole: "viewer", implemented: true },
  { id: "audit", labelKey: "nav.audit", minRole: "viewer", implemented: true },
  { id: "mcp", labelKey: "nav.mcp", minRole: "viewer", implemented: true },
  { id: "config", labelKey: "nav.config", minRole: "admin", implemented: true },
  { id: "ops", labelKey: "nav.ops", minRole: "admin", implemented: true },
];

export function parseRoute(hash: string): AppRoute {
  const cleaned = hash.replace(/^#\/?/, "").split("?")[0].trim().toLowerCase();
  if (cleaned === "diagnostics") return "webhooks";
  const match = ROUTES.find((r) => r.id === cleaned);
  return match ? match.id : "dashboard";
}

export function routeHref(route: AppRoute): string {
  return `#/${route}`;
}

export function canAccessRoute(role: AdminRole, route: AppRoute): boolean {
  const meta = ROUTES.find((r) => r.id === route);
  if (!meta) return false;
  return hasRole(role, meta.minRole);
}
