import type { ComponentChildren } from "preact";
import { MOCK_SCENARIOS } from "../api/mock.ts";
import type { AdminRole, AdminSessionResponse, MockScenario } from "../api/types.ts";
import { BrandMark } from "../features/auth/AuthGate.tsx";
import type { Locale } from "../i18n/messages.ts";
import { t } from "../i18n/messages.ts";
import type { AppRoute } from "./routeUtils.ts";
import { ROUTES, canAccessRoute, routeHref } from "./routeUtils.ts";

interface ShellProps {
  route: AppRoute;
  session: AdminSessionResponse;
  locale: Locale;
  theme: "light" | "dark";
  isMock: boolean;
  mockScenario: MockScenario;
  mockRole: AdminRole;
  refreshing: boolean;
  globalError: string | null;
  onDismissError: () => void;
  onRefresh: () => void;
  onToggleLocale: () => void;
  onToggleTheme: () => void;
  onToggleMockMode: () => void;
  onChangeScenario: (scenario: MockScenario) => void;
  onChangeMockRole: (role: AdminRole) => void;
  onLogout: () => void;
  onNavigate: (route: AppRoute) => void;
  children: ComponentChildren;
}

const ROLE_BADGE_CLASS: Record<AdminRole, string> = {
  viewer: "badge badge-neutral",
  moderator: "badge badge-info",
  admin: "badge badge-ok",
};

const ALL_ROLES: ReadonlyArray<AdminRole> = ["viewer", "moderator", "admin"];

export function Shell({
  route,
  session,
  locale,
  theme,
  isMock,
  mockScenario,
  mockRole,
  refreshing,
  globalError,
  onDismissError,
  onRefresh,
  onToggleLocale,
  onToggleTheme,
  onToggleMockMode,
  onChangeScenario,
  onChangeMockRole,
  onLogout,
  onNavigate,
  children,
}: ShellProps) {
  const activeMeta = ROUTES.find((item) => item.id === route) ?? ROUTES[0];

  return (
    <div class="shell">
      <aside class="sidebar">
        <div class="brand">
          <BrandMark />
          <div>
            <div class="brand-title">{t(locale, "app.title")}</div>
            <div class="brand-sub">{t(locale, "app.subtitle")}</div>
          </div>
        </div>

        <nav class="nav-list" aria-label="Primary navigation">
          {ROUTES.map((item) => {
            const allowed = canAccessRoute(session.role, item.id);
            const classes = [
              "nav-item",
              item.id === route ? "active" : "",
              !allowed ? "locked" : "",
            ]
              .filter(Boolean)
              .join(" ");

            return (
              <a
                key={item.id}
                href={routeHref(item.id)}
                class={classes}
                aria-current={item.id === route ? "page" : undefined}
                onClick={(event) => {
                  event.preventDefault();
                  onNavigate(item.id);
                }}
              >
                <span>{t(locale, item.labelKey)}</span>
                {!allowed ? (
                  <span class="badge badge-warn">
                    {t(locale, "nav.restricted", { role: item.minRole })}
                  </span>
                ) : !item.implemented ? (
                  <span class="badge badge-neutral">{t(locale, "nav.planned")}</span>
                ) : null}
              </a>
            );
          })}
        </nav>

        <div class="sidebar-footer">
          <span class="mono" style={{ overflow: "hidden", textOverflow: "ellipsis" }}>
            {session.subject}
          </span>
          <div style={{ display: "flex", gap: "6px", flexWrap: "wrap" }}>
            <span class={ROLE_BADGE_CLASS[session.role]}>{session.role}</span>
            <span class="badge badge-neutral">{session.auth_method}</span>
          </div>
        </div>
      </aside>

      <div class="main-area">
        <header class="topbar">
          <div class="topbar-left">
            <h1 class="topbar-title">
              {route === "dashboard" ? t(locale, "dashboard.title") : t(locale, activeMeta.labelKey)}
            </h1>
            <span class={isMock ? "badge badge-info" : "badge badge-ok"}>
              {isMock ? t(locale, "app.mode.mock") : t(locale, "app.mode.live")}
            </span>
          </div>

          <div class="topbar-actions">
            {isMock ? (
              <>
                <select
                  aria-label={t(locale, "app.scenario")}
                  class="select select-compact"
                  value={mockScenario}
                  onChange={(event) =>
                    onChangeScenario((event.currentTarget as HTMLSelectElement).value as MockScenario)
                  }
                >
                  {MOCK_SCENARIOS.map((sc) => (
                    <option key={sc} value={sc}>
                      {t(locale, `scenario.${sc}`)}
                    </option>
                  ))}
                </select>
                <select
                  aria-label={t(locale, "app.role")}
                  class="select select-compact"
                  value={mockRole}
                  onChange={(event) =>
                    onChangeMockRole((event.currentTarget as HTMLSelectElement).value as AdminRole)
                  }
                >
                  {ALL_ROLES.map((r) => (
                    <option key={r} value={r}>
                      {r}
                    </option>
                  ))}
                </select>
              </>
            ) : null}

            <button type="button" class="btn btn-compact" onClick={onToggleMockMode}>
              {isMock ? t(locale, "app.mode.live") : t(locale, "app.mode.mock")}
            </button>
            <button type="button" class="btn btn-compact" onClick={onRefresh} disabled={refreshing}>
              {refreshing ? t(locale, "app.refreshing") : t(locale, "app.refresh")}
            </button>
            <button type="button" class="btn btn-compact" onClick={onToggleLocale}>
              {t(locale, "app.lang.toggle")}
            </button>
            <button type="button" class="btn btn-compact" onClick={onToggleTheme}>
              {theme === "dark" ? t(locale, "app.theme.light") : t(locale, "app.theme.dark")}
            </button>
            <button type="button" class="btn btn-ghost" onClick={onLogout}>
              {t(locale, "app.logout")}
            </button>
          </div>
        </header>

        <main class="content">
          {globalError ? (
            <div class="callout callout-danger" role="alert">
              <span>{globalError}</span>
              <button type="button" class="btn btn-compact" onClick={onDismissError}>
                {t(locale, "app.dismiss")}
              </button>
            </div>
          ) : null}

          {children}
        </main>
      </div>
    </div>
  );
}
