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
        ...(config.db_driver ? [{ kind: "value" as const, key: "db_driver", field: config.db_driver }] : []),
        ...(config.db_dsn ? [{ kind: "secret" as const, key: "db_dsn", field: config.db_dsn }] : []),
        { kind: "value", key: "token_ttl_seconds", field: config.token_ttl_seconds },
        ...(config.identity_conflict_policy
          ? [{ kind: "value" as const, key: "identity_conflict_policy", field: config.identity_conflict_policy }]
          : []),
        { kind: "value", key: "shutdown_timeout_seconds", field: config.shutdown_timeout_seconds },
        ...(config.server_loopback_enabled
          ? [{ kind: "value" as const, key: "server_loopback_enabled", field: config.server_loopback_enabled }]
          : []),
        ...(config.public_stats_enabled
          ? [{ kind: "value" as const, key: "public_stats_enabled", field: config.public_stats_enabled }]
          : []),
      ],
    },
    ...(config.auth_mode ||
    config.instance_passphrase_hash ||
    config.auth_access_token_ttl_seconds ||
    config.auth_refresh_token_ttl_seconds ||
    config.auth_allow_local_accounts
      ? [
          {
            titleKey: "config.group.auth" as Parameters<typeof t>[1],
            rows: [
              ...(config.auth_mode ? [{ kind: "value" as const, key: "auth_mode", field: config.auth_mode }] : []),
              ...(config.instance_passphrase_hash
                ? [{ kind: "secret" as const, key: "instance_passphrase_hash", field: config.instance_passphrase_hash }]
                : []),
              ...(config.auth_access_token_ttl_seconds
                ? [{ kind: "value" as const, key: "auth_access_token_ttl_seconds", field: config.auth_access_token_ttl_seconds }]
                : []),
              ...(config.auth_refresh_token_ttl_seconds
                ? [{ kind: "value" as const, key: "auth_refresh_token_ttl_seconds", field: config.auth_refresh_token_ttl_seconds }]
                : []),
              ...(config.auth_allow_local_accounts
                ? [{ kind: "value" as const, key: "auth_allow_local_accounts", field: config.auth_allow_local_accounts }]
                : []),
            ],
          },
        ]
      : []),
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
        ...(config.mcp_allow_admin_tools
          ? [{ kind: "value" as const, key: "mcp_allow_admin_tools", field: config.mcp_allow_admin_tools }]
          : []),
        { kind: "secret", key: "mcp_auth_token", field: config.mcp_auth_token },
      ],
    },
    {
      titleKey: "config.group.admin",
      rows: [
        { kind: "value", key: "admin_enabled", field: config.admin_enabled },
        { kind: "value", key: "admin_listen_addr", field: config.admin_listen_addr },
        ...(config.admin_mount_path
          ? [{ kind: "value" as const, key: "admin_mount_path", field: config.admin_mount_path }]
          : []),
        { kind: "value", key: "admin_cookie_secure", field: config.admin_cookie_secure },
        { kind: "secret", key: "admin_bootstrap_token", field: config.admin_bootstrap_token },
        ...(config.metrics_addr ? [{ kind: "value" as const, key: "metrics_addr", field: config.metrics_addr }] : []),
        ...(config.redis_addr ? [{ kind: "value" as const, key: "redis_addr", field: config.redis_addr }] : []),
        { kind: "value", key: "trusted_proxies", field: config.trusted_proxies },
      ],
    },
    ...(config.attachment_backend ||
    config.attachment_s3_bucket ||
    config.attachment_s3_region ||
    config.attachment_s3_prefix ||
    config.attachment_s3_endpoint ||
    config.attachment_s3_path_style ||
    config.attachment_s3_access_key_id ||
    config.attachment_s3_secret_access_key ||
    config.message_retention_ttl_seconds ||
    config.attachment_retention_ttl_seconds ||
    config.retention_max_ttl_seconds ||
    config.message_cleanup_interval_seconds ||
    config.attachment_cleanup_interval_seconds
      ? [
          {
            titleKey: "config.group.attachments" as Parameters<typeof t>[1],
            rows: [
              ...(config.attachment_backend
                ? [{ kind: "value" as const, key: "attachment_backend", field: config.attachment_backend }]
                : []),
              ...(config.attachment_s3_bucket
                ? [{ kind: "value" as const, key: "attachment_s3_bucket", field: config.attachment_s3_bucket }]
                : []),
              ...(config.attachment_s3_region
                ? [{ kind: "value" as const, key: "attachment_s3_region", field: config.attachment_s3_region }]
                : []),
              ...(config.attachment_s3_prefix
                ? [{ kind: "value" as const, key: "attachment_s3_prefix", field: config.attachment_s3_prefix }]
                : []),
              ...(config.attachment_s3_endpoint
                ? [{ kind: "value" as const, key: "attachment_s3_endpoint", field: config.attachment_s3_endpoint }]
                : []),
              ...(config.attachment_s3_path_style
                ? [{ kind: "value" as const, key: "attachment_s3_path_style", field: config.attachment_s3_path_style }]
                : []),
              ...(config.attachment_s3_access_key_id
                ? [{ kind: "secret" as const, key: "attachment_s3_access_key_id", field: config.attachment_s3_access_key_id }]
                : []),
              ...(config.attachment_s3_secret_access_key
                ? [{ kind: "secret" as const, key: "attachment_s3_secret_access_key", field: config.attachment_s3_secret_access_key }]
                : []),
              ...(config.message_retention_ttl_seconds
                ? [{ kind: "value" as const, key: "message_retention_ttl_seconds", field: config.message_retention_ttl_seconds }]
                : []),
              ...(config.attachment_retention_ttl_seconds
                ? [{ kind: "value" as const, key: "attachment_retention_ttl_seconds", field: config.attachment_retention_ttl_seconds }]
                : []),
              ...(config.retention_max_ttl_seconds
                ? [{ kind: "value" as const, key: "retention_max_ttl_seconds", field: config.retention_max_ttl_seconds }]
                : []),
              ...(config.message_cleanup_interval_seconds
                ? [{ kind: "value" as const, key: "message_cleanup_interval_seconds", field: config.message_cleanup_interval_seconds }]
                : []),
              ...(config.attachment_cleanup_interval_seconds
                ? [{ kind: "value" as const, key: "attachment_cleanup_interval_seconds", field: config.attachment_cleanup_interval_seconds }]
                : []),
            ],
          },
        ]
      : []),
  ];

  const hasWarning =
    config.mcp_allow_debug_tools.value ||
    Boolean(config.mcp_allow_admin_tools?.value) ||
    (config.mcp_enabled.value && !config.mcp_auth_token.configured) ||
    (config.auth_mode?.value === "passphrase" && !config.instance_passphrase_hash?.configured) ||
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
