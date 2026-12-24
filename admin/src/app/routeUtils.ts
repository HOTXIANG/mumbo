import { hasRole } from "../api/client.ts";
import type { AdminRole } from "../api/types.ts";
import type { MessageKey } from "../i18n/messages.ts";

export type AppRoute = "dashboard" | "channels" | "rooms" | "audit" | "diagnostics" | "config";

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
  { id: "audit", labelKey: "nav.audit", minRole: "viewer", implemented: false },
  { id: "diagnostics", labelKey: "nav.diagnostics", minRole: "viewer", implemented: false },
  { id: "config", labelKey: "nav.config", minRole: "admin", implemented: false },
];

export function parseRoute(hash: string): AppRoute {
  const cleaned = hash.replace(/^#\/?/, "").split("?")[0].trim().toLowerCase();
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
