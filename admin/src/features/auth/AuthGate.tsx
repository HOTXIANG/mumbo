import { useState } from "preact/hooks";
import { OpsAPIError } from "../../api/client.ts";
import { MOCK_DEMO_TOKEN } from "../../api/mock.ts";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";

export type AuthMode = "session" | "bearer";

interface AuthGateProps {
  locale: Locale;
  theme: "light" | "dark";
  isMock: boolean;
  expired: boolean;
  onToggleLocale: () => void;
  onToggleTheme: () => void;
  onToggleMockMode: () => void;
  onLoginCookie: (token: string) => Promise<void>;
  onLoginBearer: (token: string) => Promise<void>;
}

export function BrandMark() {
  return (
    <span class="brand-mark" aria-hidden="true">
      <svg width="18" height="18" viewBox="0 0 24 24" fill="none">
        <path
          d="M4 17V7l4.5 6L12 8.5 15.5 13 20 7v10"
          stroke="currentColor"
          stroke-width="2.2"
          stroke-linecap="round"
          stroke-linejoin="round"
        />
      </svg>
    </span>
  );
}

export function AuthGate({
  locale,
  theme,
  isMock,
  expired,
  onToggleLocale,
  onToggleTheme,
  onToggleMockMode,
  onLoginCookie,
  onLoginBearer,
}: AuthGateProps) {
  const [mode, setMode] = useState<AuthMode>("session");
  const [token, setToken] = useState("");
  const [submitting, setSubmitting] = useState(false);
  const [error, setError] = useState<string | null>(null);

  async function handleSubmit(event: Event) {
    event.preventDefault();
    setError(null);
    const trimmed = token.trim();
    if (!trimmed) {
      setError(t(locale, "auth.error.invalid"));
      return;
    }

    setSubmitting(true);
    try {
      if (mode === "session") {
        await onLoginCookie(trimmed);
      } else {
        await onLoginBearer(trimmed);
      }
      setToken("");
    } catch (err) {
      if (err instanceof OpsAPIError) {
        if (err.status === 401) {
          setError(t(locale, "auth.error.invalid"));
        } else if (err.status === 403) {
          setError(t(locale, "auth.error.forbidden"));
        } else if (err.status === 404) {
          setError(t(locale, "auth.error.disabled"));
        } else if (err.status === 429) {
          setError(t(locale, "auth.error.rateLimited", { seconds: err.retryAfterSeconds ?? 60 }));
        } else {
          setError(t(locale, "auth.error.generic", { status: err.status, message: err.message }));
        }
      } else {
        setError(t(locale, "app.offlineBanner"));
      }
    } finally {
      setSubmitting(false);
    }
  }

  return (
    <main class="auth-page">
      <div class="auth-toolbar">
        <button type="button" class="btn btn-compact" onClick={onToggleMockMode}>
          {isMock ? t(locale, "app.mode.mock") : t(locale, "app.mode.live")}
        </button>
        <button type="button" class="btn btn-compact" onClick={onToggleLocale}>
          {t(locale, "app.lang.toggle")}
        </button>
        <button type="button" class="btn btn-compact" onClick={onToggleTheme}>
          {theme === "dark" ? t(locale, "app.theme.light") : t(locale, "app.theme.dark")}
        </button>
      </div>

      <section class="auth-card" aria-label={t(locale, "auth.title")}>
        <div class="brand">
          <BrandMark />
          <div>
            <div class="brand-title">{t(locale, "app.title")}</div>
            <div class="brand-sub">{t(locale, "app.subtitle")}</div>
          </div>
        </div>

        <h1 class="auth-heading">{t(locale, "auth.title")}</h1>
        <p class="auth-subtitle">{t(locale, "auth.subtitle")}</p>

        {expired ? (
          <div class="callout callout-warn" role="alert">
            <span>{t(locale, "auth.expired")}</span>
          </div>
        ) : null}

        {isMock ? (
          <div class="callout callout-info">
            <span>{t(locale, "auth.mockBanner", { token: MOCK_DEMO_TOKEN })}</span>
            <button
              type="button"
              class="btn btn-compact"
              onClick={() => setToken(MOCK_DEMO_TOKEN)}
            >
              {t(locale, "auth.useDemoToken")}
            </button>
          </div>
        ) : null}

        <div class="tab-group" role="tablist">
          <button
            type="button"
            role="tab"
            aria-selected={mode === "session"}
            class={mode === "session" ? "tab-btn active" : "tab-btn"}
            onClick={() => {
              setMode("session");
              setError(null);
            }}
          >
            {t(locale, "auth.tab.session")}
          </button>
          <button
            type="button"
            role="tab"
            aria-selected={mode === "bearer"}
            class={mode === "bearer" ? "tab-btn active" : "tab-btn"}
            onClick={() => {
              setMode("bearer");
              setError(null);
            }}
          >
            {t(locale, "auth.tab.bearer")}
          </button>
        </div>

        <form onSubmit={handleSubmit}>
          <label class="field">
            <span class="field-label">
              {mode === "session" ? t(locale, "auth.tokenLabel") : t(locale, "auth.bearerLabel")}
            </span>
            <input
              type="password"
              class="input mono"
              autocomplete="off"
              spellcheck={false}
              value={token}
              placeholder={
                mode === "session"
                  ? t(locale, "auth.tokenPlaceholder")
                  : t(locale, "auth.bearerPlaceholder")
              }
              onInput={(e) => setToken((e.currentTarget as HTMLInputElement).value)}
            />
          </label>

          <p class="auth-hint">
            {mode === "session" ? t(locale, "auth.sessionHint") : t(locale, "auth.bearerHint")}
          </p>

          {error ? (
            <div class="callout callout-danger" role="alert">
              <span>{error}</span>
            </div>
          ) : null}

          <button type="submit" class="btn btn-primary" disabled={submitting}>
            {submitting
              ? t(locale, "auth.submitting")
              : mode === "session"
                ? t(locale, "auth.submit.session")
                : t(locale, "auth.submit.bearer")}
          </button>
        </form>
      </section>
    </main>
  );
}
