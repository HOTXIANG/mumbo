import { useCallback, useEffect, useMemo, useRef, useState } from "preact/hooks";
import { HttpOpsAPIClient, OpsAPIError } from "../api/client.ts";
import type { OpsAPIClient } from "../api/client.ts";
import {
  MOCK_REFERENCE_MS,
  MockOpsAPIClient,
  getMockSparklines,
} from "../api/mock.ts";
import type {
  AdminConfigResponse,
  AdminOverviewResponse,
  AdminRole,
  AdminSessionResponse,
  DashboardSparklines,
  MockScenario,
  WebhookDiagnosticsResponse,
} from "../api/types.ts";
import { AuthGate } from "../features/auth/AuthGate.tsx";
import type { Locale } from "../i18n/messages.ts";
import { t } from "../i18n/messages.ts";
import { RouteContent, parseRoute, routeHref } from "./routes.tsx";
import type { AppRoute } from "./routes.tsx";
import { Shell } from "./Shell.tsx";

function detectInitialTheme(): "light" | "dark" {
  if (typeof window !== "undefined" && typeof window.matchMedia === "function") {
    return window.matchMedia("(prefers-color-scheme: dark)").matches ? "dark" : "light";
  }
  return "light";
}

function detectInitialLocale(): Locale {
  if (typeof navigator !== "undefined" && navigator.language.toLowerCase().startsWith("zh")) {
    return "zh";
  }
  return "en";
}

function appendPoint(series: ReadonlyArray<number>, next: number, maxLen = 10): number[] {
  const updated = [...series, next];
  return updated.length > maxLen ? updated.slice(updated.length - maxLen) : updated;
}

const EMPTY_SPARKLINES: DashboardSparklines = {
  participants: [],
  rooms: [],
  events: [],
  mcpCalls: [],
  goroutines: [],
  memoryMB: [],
};

export function App() {
  const [theme, setTheme] = useState<"light" | "dark">(detectInitialTheme);
  const [locale, setLocale] = useState<Locale>(detectInitialLocale);
  const [route, setRoute] = useState<AppRoute>(() =>
    typeof window !== "undefined" ? parseRoute(window.location.hash) : "dashboard",
  );
  const [selectedRoomName, setSelectedRoomName] = useState<string | null>(null);
  const [isMock, setIsMock] = useState(false);
  const [mockScenario, setMockScenario] = useState<MockScenario>("healthy");
  const [mockRole, setMockRole] = useState<AdminRole>("admin");

  const [session, setSession] = useState<AdminSessionResponse | null>(null);
  const [sessionExpired, setSessionExpired] = useState(false);
  const [bootChecked, setBootChecked] = useState(false);

  const [overview, setOverview] = useState<AdminOverviewResponse | null>(null);
  const [config, setConfig] = useState<AdminConfigResponse | null>(null);
  const [webhooks, setWebhooks] = useState<WebhookDiagnosticsResponse | null>(null);
  const [sparklines, setSparklines] = useState<DashboardSparklines>(EMPTY_SPARKLINES);
  const [refreshing, setRefreshing] = useState(false);
  const [globalError, setGlobalError] = useState<string | null>(null);

  const httpClientRef = useRef<HttpOpsAPIClient | null>(null);
  const mockClientRef = useRef<MockOpsAPIClient | null>(null);

  if (!httpClientRef.current) {
    httpClientRef.current = new HttpOpsAPIClient();
  }
  if (!mockClientRef.current) {
    mockClientRef.current = new MockOpsAPIClient({ scenario: mockScenario, role: mockRole });
  }

  const client: OpsAPIClient = useMemo(
    () => (isMock ? mockClientRef.current! : httpClientRef.current!),
    [isMock],
  );

  useEffect(() => {
    document.documentElement.dataset.theme = theme;
  }, [theme]);

  useEffect(() => {
    document.documentElement.lang = locale;
  }, [locale]);

  useEffect(() => {
    const onHashChange = () => setRoute(parseRoute(window.location.hash));
    window.addEventListener("hashchange", onHashChange);
    return () => window.removeEventListener("hashchange", onHashChange);
  }, []);

  const handleUnauthorized = useCallback(() => {
    setSession((prev) => {
      if (prev) setSessionExpired(true);
      return null;
    });
    setOverview(null);
    setConfig(null);
    setWebhooks(null);
  }, []);

  useEffect(() => {
    httpClientRef.current?.onUnauthorized(isMock ? null : handleUnauthorized);
    mockClientRef.current?.onUnauthorized(isMock ? handleUnauthorized : null);
  }, [isMock, handleUnauthorized]);

  const loadSnapshot = useCallback(
    async (activeClient: OpsAPIClient, usingMock: boolean, scenario: MockScenario) => {
      setRefreshing(true);
      setGlobalError(null);
      try {
        const [nextOverview, nextConfig] = await Promise.all([
          activeClient.getOverview(),
          activeClient.getConfig(),
        ]);

        let nextWebhooks: WebhookDiagnosticsResponse | null = null;
        try {
          nextWebhooks = await activeClient.getWebhookDiagnostics();
        } catch (err) {
          if (err instanceof OpsAPIError && (err.status === 404 || err.status === 403)) {
            nextWebhooks = null;
          } else {
            throw err;
          }
        }

        setOverview(nextOverview);
        setConfig(nextConfig);
        setWebhooks(nextWebhooks);

        if (usingMock) {
          setSparklines(getMockSparklines(scenario));
        } else {
          setSparklines((prev) => ({
            participants: appendPoint(prev.participants, nextOverview.counts.active_participants),
            rooms: appendPoint(prev.rooms, nextOverview.counts.active_rooms),
            events: appendPoint(prev.events, nextOverview.counts.events_recorded),
            mcpCalls: appendPoint(prev.mcpCalls, nextOverview.mcp.tool_calls),
            goroutines: appendPoint(prev.goroutines, nextOverview.runtime.goroutines),
            memoryMB: appendPoint(
              prev.memoryMB,
              Number((nextOverview.runtime.mem_alloc_bytes / (1024 * 1024)).toFixed(1)),
            ),
          }));
        }
      } catch (err) {
        if (err instanceof OpsAPIError) {
          if (err.status === 401) {
            return;
          }
          if (err.status === 403) {
            setGlobalError(t(locale, "app.forbiddenBanner"));
            return;
          }
          setGlobalError(`${err.status}: ${err.message}`);
        } else {
          setGlobalError(t(locale, "app.offlineBanner"));
        }
      } finally {
        setRefreshing(false);
      }
    },
    [locale],
  );

  // Check for an existing cookie session on initial load (live mode only).
  useEffect(() => {
    let active = true;
    const probe = async () => {
      if (isMock) {
        if (active) setBootChecked(true);
        return;
      }
      try {
        const existing = await httpClientRef.current!.getSession();
        if (!active) return;
        setSession(existing);
        setSessionExpired(false);
      } catch {
        // Expected 401/404 when unauthenticated or server offline.
        if (active) setSession(null);
      } finally {
        if (active) setBootChecked(true);
      }
    };
    void probe();
    return () => {
      active = false;
    };
  }, []);

  useEffect(() => {
    if (session) {
      void loadSnapshot(client, isMock, mockScenario);
    }
  }, [session, client, isMock, mockScenario, mockRole, loadSnapshot]);

  const navigate = useCallback((next: AppRoute) => {
    setRoute(next);
    if (typeof window !== "undefined") {
      window.location.hash = routeHref(next);
    }
  }, []);

  const handleInspectRoom = useCallback(
    (roomName: string) => {
      setSelectedRoomName(roomName);
      navigate("rooms");
    },
    [navigate],
  );

  const handleLoginCookie = useCallback(
    async (token: string) => {
      const nextSession = await client.login(token);
      setSessionExpired(false);
      setGlobalError(null);
      setSession(nextSession);
    },
    [client],
  );

  const handleLoginBearer = useCallback(
    async (token: string) => {
      client.setBearerToken(token);
      try {
        const nextSession = await client.getSession();
        setSessionExpired(false);
        setGlobalError(null);
        setSession(nextSession);
      } catch (err) {
        client.setBearerToken(null);
        throw err;
      }
    },
    [client],
  );

  const handleLogout = useCallback(async () => {
    try {
      await client.logout();
    } catch {
      // In-memory state is cleared unconditionally.
    } finally {
      setSession(null);
      setSessionExpired(false);
      setOverview(null);
      setConfig(null);
      setWebhooks(null);
      setGlobalError(null);
      setSparklines(EMPTY_SPARKLINES);
    }
  }, [client]);

  const handleToggleMockMode = useCallback(() => {
    setGlobalError(null);
    setSessionExpired(false);
    setOverview(null);
    setConfig(null);
    setWebhooks(null);
    setSparklines(EMPTY_SPARKLINES);
    setSession(null);
    setIsMock((prev) => !prev);
  }, []);

  const handleChangeScenario = useCallback((next: MockScenario) => {
    setMockScenario(next);
    mockClientRef.current?.setScenario(next);
  }, []);

  const handleChangeMockRole = useCallback((next: AdminRole) => {
    setMockRole(next);
    mockClientRef.current?.setRole(next);
    setSession((prev) => (prev ? { ...prev, role: next } : prev));
  }, []);

  if (!bootChecked) {
    return (
      <main class="auth-page">
        <div class="card">{t(locale, "app.loading")}</div>
      </main>
    );
  }

  if (!session) {
    return (
      <AuthGate
        locale={locale}
        theme={theme}
        isMock={isMock}
        expired={sessionExpired}
        onToggleLocale={() => setLocale((prev) => (prev === "en" ? "zh" : "en"))}
        onToggleTheme={() => setTheme((prev) => (prev === "dark" ? "light" : "dark"))}
        onToggleMockMode={handleToggleMockMode}
        onLoginCookie={handleLoginCookie}
        onLoginBearer={handleLoginBearer}
      />
    );
  }

  return (
    <Shell
      route={route}
      session={session}
      locale={locale}
      theme={theme}
      isMock={isMock}
      mockScenario={mockScenario}
      mockRole={mockRole}
      refreshing={refreshing}
      globalError={globalError}
      onDismissError={() => setGlobalError(null)}
      onRefresh={() => void loadSnapshot(client, isMock, mockScenario)}
      onToggleLocale={() => setLocale((prev) => (prev === "en" ? "zh" : "en"))}
      onToggleTheme={() => setTheme((prev) => (prev === "dark" ? "light" : "dark"))}
      onToggleMockMode={handleToggleMockMode}
      onChangeScenario={handleChangeScenario}
      onChangeMockRole={handleChangeMockRole}
      onLogout={() => void handleLogout()}
      onNavigate={navigate}
    >
      <RouteContent
        route={route}
        client={client}
        role={session.role}
        locale={locale}
        overview={overview}
        config={config}
        webhooks={webhooks}
        sparklines={sparklines}
        referenceNowMs={isMock ? MOCK_REFERENCE_MS : undefined}
        selectedRoomName={selectedRoomName}
        onInspectRoom={handleInspectRoom}
      />
    </Shell>
  );
}
