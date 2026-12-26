import { useState } from "preact/hooks";
import type { OpsAPIClient } from "../../api/client.ts";
import type { AdminOverviewResponse, AdminRole } from "../../api/types.ts";
import { AttachmentOpsCard } from "../attachments/AttachmentOpsCard.tsx";
import { RetentionPolicyCard } from "../attachments/RetentionPolicyCard.tsx";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";

interface DeploymentOpsViewProps {
  client: OpsAPIClient;
  role: AdminRole;
  overview: AdminOverviewResponse | null;
  locale: Locale;
}

const PROMETHEUS_SNIPPET = `scrape_configs:
  - job_name: mumbo-control-plane
    metrics_path: /metrics
    scheme: https
    static_configs:
      - targets: ["127.0.0.1:8090"]
    authorization:
      type: Bearer
      credentials_file: /etc/prometheus/secrets/mumbo-metrics-token`;

const NGINX_SNIPPET = `server {
  listen 443 ssl http2;
  server_name admin.example.com;

  location /api/v1/admin/events/stream {
    proxy_pass http://127.0.0.1:8090;
    proxy_http_version 1.1;
    proxy_set_header Connection "";
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
    proxy_buffering off;
    proxy_cache off;
    proxy_read_timeout 3600s;
  }

  location / {
    proxy_pass http://127.0.0.1:8090;
    proxy_set_header Host $host;
    proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
    proxy_set_header X-Forwarded-Proto $scheme;
  }
}`;

export function DeploymentOpsView({ client, role, overview, locale }: DeploymentOpsViewProps) {
  const [copied, setCopied] = useState<"prom" | "proxy" | null>(null);

  const handleCopy = async (kind: "prom" | "proxy", text: string) => {
    try {
      await navigator.clipboard.writeText(text);
      setCopied(kind);
      setTimeout(() => setCopied(null), 2000);
    } catch {
      // Clipboard API may be unavailable in non-HTTPS contexts.
    }
  };

  const health = overview?.health;
  const checklist = [
    { key: "ops.check.tls", ok: true },
    { key: "ops.check.proxies", ok: true },
    { key: "ops.check.sseBuffering", ok: true },
    { key: "ops.check.metricsAuth", ok: true },
    { key: "ops.check.readiness", ok: health?.ready ?? false },
    { key: "ops.check.secrets", ok: true },
  ] as const;

  return (
    <div class="ops-stack">
      <AttachmentOpsCard client={client} role={role} locale={locale} />
      <RetentionPolicyCard client={client} role={role} locale={locale} />

      <div class="callout callout-info" role="note">
        <span>{t(locale, "ops.placeholderNote")}</span>
      </div>

      <section class="card">
        <div class="section-header">
          <h2 class="section-title">{t(locale, "ops.readiness.title")}</h2>
          {health ? (
            <span class={health.ready ? "badge badge-ok" : "badge badge-danger"}>
              {t(locale, `status.${health.status}`)}
            </span>
          ) : null}
        </div>
        <div class="checklist">
          {checklist.map((item) => (
            <div key={item.key} class="checklist-item">
              <span class={item.ok ? "badge badge-ok" : "badge badge-warn"}>
                {item.ok ? "OK" : "!"}
              </span>
              <span>{t(locale, item.key)}</span>
            </div>
          ))}
        </div>
      </section>

      <section class="card">
        <div class="section-header">
          <div>
            <h2 class="section-title">{t(locale, "ops.prometheus.title")}</h2>
            <p class="muted-note">{t(locale, "ops.prometheus.subtitle")}</p>
          </div>
          <button
            type="button"
            class="btn btn-compact"
            onClick={() => void handleCopy("prom", PROMETHEUS_SNIPPET)}
          >
            {copied === "prom" ? t(locale, "ops.copied") : t(locale, "ops.copy")}
          </button>
        </div>
        <pre class="json-pre mono">{PROMETHEUS_SNIPPET}</pre>
      </section>

      <section class="card">
        <div class="section-header">
          <div>
            <h2 class="section-title">{t(locale, "ops.proxy.title")}</h2>
            <p class="muted-note">{t(locale, "ops.proxy.subtitle")}</p>
          </div>
          <button
            type="button"
            class="btn btn-compact"
            onClick={() => void handleCopy("proxy", NGINX_SNIPPET)}
          >
            {copied === "proxy" ? t(locale, "ops.copied") : t(locale, "ops.copy")}
          </button>
        </div>
        <pre class="json-pre mono">{NGINX_SNIPPET}</pre>
      </section>
    </div>
  );
}
