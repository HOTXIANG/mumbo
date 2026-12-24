import type { AdminConfigField, AdminConfigResponse, AdminSecretField } from "../../api/types.ts";
import type { Locale } from "../../i18n/messages.ts";
import { t } from "../../i18n/messages.ts";

interface ConfigViewProps {
  config: AdminConfigResponse | null;
  locale: Locale;
}

type FieldRow =
  | { kind: "value"; key: string; field: AdminConfigField<string | number | boolean | string[]> }
  | { kind: "secret"; key: string; field: AdminSecretField };

function formatPlainValue(value: string | number | boolean | string[]): string {
  if (Array.isArray(value)) return value.length > 0 ? value.join(", ") : "[]";
  return String(value);
}

export function ConfigView({ config, locale }: ConfigViewProps) {
  if (!config) {
    return (
      <div class="card">
        <span class="muted-note">{t(locale, "app.loading")}</span>
      </div>
    );
  }

  const groups: ReadonlyArray<{ titleKey: Parameters<typeof t>[1]; rows: FieldRow[] }> = [
    {
      titleKey: "config.group.server",
      rows: [
        { kind: "value", key: "server_name", field: config.server_name },
        { kind: "value", key: "server_version", field: config.server_version },
        { kind: "value", key: "protocol_version", field: config.protocol_version },
        { kind: "value", key: "listen_addr", field: config.listen_addr },
        { kind: "value", key: "data_path", field: config.data_path },
        { kind: "value", key: "token_ttl_seconds", field: config.token_ttl_seconds },
        { kind: "value", key: "shutdown_timeout_seconds", field: config.shutdown_timeout_seconds },
      ],
    },
    {
      titleKey: "config.group.livekit",
      rows: [
        { kind: "value", key: "livekit_url", field: config.livekit_url },
        { kind: "secret", key: "livekit_api_key", field: config.livekit_api_key },
        { kind: "secret", key: "livekit_api_secret", field: config.livekit_api_secret },
        { kind: "value", key: "livekit_rpc_timeout_seconds", field: config.livekit_rpc_timeout_seconds },
        { kind: "value", key: "livekit_rpc_max_attempts", field: config.livekit_rpc_max_attempts },
        { kind: "value", key: "livekit_rpc_retry_base_ms", field: config.livekit_rpc_retry_base_ms },
        { kind: "value", key: "livekit_rpc_retry_max_ms", field: config.livekit_rpc_retry_max_ms },
      ],
    },
    {
      titleKey: "config.group.mcp",
      rows: [
        { kind: "value", key: "mcp_enabled", field: config.mcp_enabled },
        { kind: "value", key: "mcp_path", field: config.mcp_path },
        { kind: "value", key: "mcp_allow_debug_tools", field: config.mcp_allow_debug_tools },
        { kind: "secret", key: "mcp_auth_token", field: config.mcp_auth_token },
      ],
    },
    {
      titleKey: "config.group.admin",
      rows: [
        { kind: "value", key: "admin_enabled", field: config.admin_enabled },
        { kind: "value", key: "admin_listen_addr", field: config.admin_listen_addr },
        { kind: "value", key: "admin_cookie_secure", field: config.admin_cookie_secure },
        { kind: "secret", key: "admin_bootstrap_token", field: config.admin_bootstrap_token },
        { kind: "value", key: "trusted_proxies", field: config.trusted_proxies },
      ],
    },
  ];

  const hasWarning =
    config.mcp_allow_debug_tools.value ||
    (config.mcp_enabled.value && !config.mcp_auth_token.configured) ||
    !config.admin_cookie_secure.value ||
    Boolean(config.livekit_api_key.masked?.toLowerCase().startsWith("dev"));

  return (
    <div class="ops-stack">
      <div class="callout callout-info" role="note">
        <span>{t(locale, "config.redactedNote")}</span>
      </div>

      {hasWarning ? (
        <div class="callout callout-warn" role="alert">
          <span>{t(locale, "config.warningBanner")}</span>
        </div>
      ) : null}

      {groups.map((group) => (
        <section key={group.titleKey} class="card">
          <div class="section-header">
            <h2 class="section-title">{t(locale, group.titleKey)}</h2>
          </div>
          <div class="table-wrap">
            <table class="data-table">
              <thead>
                <tr>
                  <th>{t(locale, "config.col.field")}</th>
                  <th>{t(locale, "config.col.value")}</th>
                  <th>{t(locale, "config.col.source")}</th>
                </tr>
              </thead>
              <tbody>
                {group.rows.map((row) => (
                  <tr key={row.key}>
                    <td class="mono">{row.key}</td>
                    <td>
                      {row.kind === "secret" ? (
                        <div class="inline-actions">
                          <span class="badge badge-danger">redacted: true</span>
                          <span class={row.field.configured ? "badge badge-ok" : "badge badge-warn"}>
                            {row.field.configured
                              ? t(locale, "config.configured")
                              : t(locale, "config.notConfigured")}
                          </span>
                          {row.field.masked ? (
                            <span class="mono muted-note">{row.field.masked}</span>
                          ) : null}
                        </div>
                      ) : (
                        <span class="mono">{formatPlainValue(row.field.value)}</span>
                      )}
                    </td>
                    <td>
                      <span class="badge badge-neutral mono">{row.field.source}</span>
                    </td>
                  </tr>
                ))}
              </tbody>
            </table>
          </div>
        </section>
      ))}
    </div>
  );
}
