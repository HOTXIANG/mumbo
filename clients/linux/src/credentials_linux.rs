//! Zero-new-crate freedesktop Secret Service credential store backed by the
//! system `secret-tool` CLI (`std::process::Command`).
//!
//! Secret bytes are written strictly via piped `stdin` and are never passed on
//! argv or in environment variables. When `secret-tool`, D-Bus, or a keyring
//! daemon is unavailable, [`default_credential_store_init`] falls back cleanly
//! to [`InMemoryCredentialStore`] and surfaces a non-blocking notice for the UI.

use std::io::{self, Write};
use std::path::Path;
use std::process::{Command, Stdio};
use std::sync::Arc;

use mumbo_core::credentials::{
    CredentialKey, CredentialStoreError, InMemoryCredentialStore, SecureCredentialStore,
};

use crate::auth::{
    KEYRING_FALLBACK_NOTICE, KEYRING_FALLBACK_NO_DBUS_NOTICE, KEYRING_FALLBACK_NO_TOOL_NOTICE,
};
use crate::hotkey::SessionEnv;

pub const SECRET_SERVICE_NAME: &str = "mumbo";

/// Captured stdout/stderr/exit status from a `secret-tool` invocation.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct SecretToolOutput {
    pub status_code: Option<i32>,
    pub success: bool,
    pub stdout: Vec<u8>,
    pub stderr: Vec<u8>,
}

/// Injectable command runner boundary so `SecretServiceCredentialStore` is
/// fully testable offline without spawning `secret-tool` or requiring a keyring.
pub trait SecretToolRunner: Send + Sync {
    fn run(&self, args: &[&str], stdin_data: Option<&[u8]>) -> io::Result<SecretToolOutput>;
}

/// Production runner invoking the system `secret-tool` binary.
#[derive(Debug, Default, Clone, Copy)]
pub struct SystemSecretToolRunner;

impl SecretToolRunner for SystemSecretToolRunner {
    fn run(&self, args: &[&str], stdin_data: Option<&[u8]>) -> io::Result<SecretToolOutput> {
        let mut child = Command::new("secret-tool")
            .args(args)
            .stdin(if stdin_data.is_some() {
                Stdio::piped()
            } else {
                Stdio::null()
            })
            .stdout(Stdio::piped())
            .stderr(Stdio::piped())
            .spawn()?;

        if let Some(bytes) = stdin_data {
            if let Some(mut stdin) = child.stdin.take() {
                // If `secret-tool` exited early (e.g. locked/unavailable daemon),
                // ignore BrokenPipe so `wait_with_output()` still captures stderr
                // and maps `InteractionNotAllowed` / `NotSupported` accurately.
                if let Err(err) = stdin.write_all(bytes) {
                    if err.kind() != io::ErrorKind::BrokenPipe {
                        return Err(err);
                    }
                }
            }
        }

        let output = child.wait_with_output()?;
        Ok(SecretToolOutput {
            status_code: output.status.code(),
            success: output.status.success(),
            stdout: output.stdout,
            stderr: output.stderr,
        })
    }
}

/// `SecureCredentialStore` backed by freedesktop Secret Service via `secret-tool`.
pub struct SecretServiceCredentialStore {
    runner: Arc<dyn SecretToolRunner>,
}

impl Default for SecretServiceCredentialStore {
    fn default() -> Self {
        Self::new()
    }
}

impl SecretServiceCredentialStore {
    /// Creates a store invoking the system `secret-tool` binary.
    pub fn new() -> Self {
        Self {
            runner: Arc::new(SystemSecretToolRunner),
        }
    }

    /// Creates a store using an injected mock/test runner.
    pub fn with_runner(runner: Arc<dyn SecretToolRunner>) -> Self {
        Self { runner }
    }

    fn run_checked(
        &self,
        args: &[&str],
        stdin_data: Option<&[u8]>,
    ) -> Result<SecretToolOutput, CredentialStoreError> {
        self.runner.run(args, stdin_data).map_err(|err| {
            if err.kind() == io::ErrorKind::NotFound {
                CredentialStoreError::NotSupported
            } else {
                CredentialStoreError::StorageFailed {
                    code: err.raw_os_error().unwrap_or(-1),
                }
            }
        })
    }
}

fn is_not_found_output(output: &SecretToolOutput) -> bool {
    if output.success || output.status_code != Some(1) {
        return false;
    }
    let stderr_lower = String::from_utf8_lossy(&output.stderr).to_ascii_lowercase();
    let trimmed = stderr_lower.trim();
    trimmed.is_empty()
        || trimmed.contains("not found")
        || trimmed.contains("no matching")
        || trimmed.contains("no such item")
}

fn map_secret_tool_error(output: &SecretToolOutput) -> CredentialStoreError {
    let stderr_lower = String::from_utf8_lossy(&output.stderr).to_ascii_lowercase();
    if stderr_lower.contains("locked")
        || stderr_lower.contains("cannot prompt")
        || stderr_lower.contains("prompt dismissed")
        || stderr_lower.contains("dismissed")
        || stderr_lower.contains("interaction not allowed")
        || stderr_lower.contains("authentication required")
    {
        return CredentialStoreError::InteractionNotAllowed;
    }
    if stderr_lower.contains("cannot autolaunch d-bus")
        || stderr_lower.contains("no such interface")
        || stderr_lower.contains("org.freedesktop.secrets")
        || stderr_lower.contains("serviceunknown")
        || stderr_lower.contains("name has no owner")
        || stderr_lower.contains("dbus_session_bus_address")
        || stderr_lower.contains("failed to connect to bus")
        || stderr_lower.contains("could not connect")
        || stderr_lower.contains("no secret service")
        || stderr_lower.contains("unavailable")
    {
        return CredentialStoreError::NotSupported;
    }
    CredentialStoreError::StorageFailed {
        code: output.status_code.unwrap_or(-1),
    }
}

impl SecureCredentialStore for SecretServiceCredentialStore {
    fn save_secret(&self, key: &CredentialKey, value: &[u8]) -> Result<(), CredentialStoreError> {
        let label = format!("Mumbo {}", key.kind.as_str());
        let args = [
            "store",
            "--label",
            label.as_str(),
            "service",
            SECRET_SERVICE_NAME,
            "server_url",
            key.canonical_server_url.as_str(),
            "kind",
            key.kind.as_str(),
        ];
        // Secret bytes are passed strictly over stdin, never argv or env.
        let output = self.run_checked(&args, Some(value))?;
        if output.success {
            return Ok(());
        }
        Err(map_secret_tool_error(&output))
    }

    fn load_secret(&self, key: &CredentialKey) -> Result<Option<Vec<u8>>, CredentialStoreError> {
        let args = [
            "lookup",
            "service",
            SECRET_SERVICE_NAME,
            "server_url",
            key.canonical_server_url.as_str(),
            "kind",
            key.kind.as_str(),
        ];
        let output = self.run_checked(&args, None)?;
        if !output.success {
            if is_not_found_output(&output) {
                return Ok(None);
            }
            return Err(map_secret_tool_error(&output));
        }
        // Trim only the single trailing newline emitted by `secret-tool lookup`.
        let trimmed = output
            .stdout
            .strip_suffix(b"\n")
            .unwrap_or(output.stdout.as_slice());
        if trimmed.is_empty() {
            return Ok(None);
        }
        Ok(Some(trimmed.to_vec()))
    }

    fn delete_secret(&self, key: &CredentialKey) -> Result<(), CredentialStoreError> {
        let args = [
            "clear",
            "service",
            SECRET_SERVICE_NAME,
            "server_url",
            key.canonical_server_url.as_str(),
            "kind",
            key.kind.as_str(),
        ];
        let output = self.run_checked(&args, None)?;
        if output.success || is_not_found_output(&output) {
            return Ok(());
        }
        Err(map_secret_tool_error(&output))
    }
}

/// Probe boundary for Secret Service binary & daemon detection in offline tests.
pub trait SecretServiceProbe {
    fn is_secret_tool_installed(&self) -> bool;
    fn is_secret_service_daemon_available(&self) -> bool;
}

/// Runtime probe checking `PATH` for `secret-tool` and session D-Bus for `org.freedesktop.secrets`.
#[derive(Debug, Default, Clone, Copy)]
pub struct SystemSecretServiceProbe;

fn binary_in_path(name: &str) -> bool {
    let Some(path_var) = std::env::var_os("PATH") else {
        return false;
    };
    for dir in std::env::split_paths(&path_var) {
        let candidate = dir.join(name);
        if is_executable_file(&candidate) {
            return true;
        }
    }
    false
}

#[cfg(unix)]
fn is_executable_file(path: &Path) -> bool {
    use std::os::unix::fs::PermissionsExt;
    std::fs::metadata(path)
        .is_ok_and(|meta| meta.is_file() && (meta.permissions().mode() & 0o111 != 0))
}

#[cfg(not(unix))]
fn is_executable_file(path: &Path) -> bool {
    path.is_file()
}

fn probe_secret_service_with_busctl() -> Option<bool> {
    let output = Command::new("busctl")
        .args(["--user", "list"])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    Some(text.contains("org.freedesktop.secrets"))
}

fn probe_secret_service_with_gdbus() -> Option<bool> {
    let output = Command::new("gdbus")
        .args([
            "call",
            "--session",
            "--dest",
            "org.freedesktop.DBus",
            "--object-path",
            "/org/freedesktop/DBus",
            "--method",
            "org.freedesktop.DBus.ListActivatableNames",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    if !output.status.success() {
        return None;
    }
    let text = String::from_utf8_lossy(&output.stdout);
    if text.contains("org.freedesktop.secrets") {
        return Some(true);
    }
    let active = Command::new("gdbus")
        .args([
            "call",
            "--session",
            "--dest",
            "org.freedesktop.DBus",
            "--object-path",
            "/org/freedesktop/DBus",
            "--method",
            "org.freedesktop.DBus.ListNames",
        ])
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::null())
        .output()
        .ok()?;
    if !active.status.success() {
        return None;
    }
    Some(String::from_utf8_lossy(&active.stdout).contains("org.freedesktop.secrets"))
}

impl SecretServiceProbe for SystemSecretServiceProbe {
    fn is_secret_tool_installed(&self) -> bool {
        binary_in_path("secret-tool")
    }

    fn is_secret_service_daemon_available(&self) -> bool {
        if let Some(found) = probe_secret_service_with_busctl() {
            return found;
        }
        if let Some(found) = probe_secret_service_with_gdbus() {
            return found;
        }
        // Neither busctl nor gdbus is available; let secret-tool attempt the
        // operation and map NotSupported cleanly if no daemon exists.
        true
    }
}

/// Initialization result returned by [`default_credential_store_init`].
pub struct CredentialStoreInit {
    pub store: Arc<dyn SecureCredentialStore>,
    pub is_persistent: bool,
    pub fallback_notice: Option<String>,
}

/// Selects [`SecretServiceCredentialStore`] when session D-Bus, `secret-tool`,
/// and a Secret Service provider are available; otherwise falls back cleanly to
/// [`InMemoryCredentialStore`] with a non-blocking notice string.
pub fn init_credential_store_with_probe(
    env: &SessionEnv,
    probe: &dyn SecretServiceProbe,
) -> CredentialStoreInit {
    if !env.has_session_dbus() {
        return CredentialStoreInit {
            store: Arc::new(InMemoryCredentialStore::new()),
            is_persistent: false,
            fallback_notice: Some(KEYRING_FALLBACK_NO_DBUS_NOTICE.to_string()),
        };
    }
    if !probe.is_secret_tool_installed() {
        return CredentialStoreInit {
            store: Arc::new(InMemoryCredentialStore::new()),
            is_persistent: false,
            fallback_notice: Some(KEYRING_FALLBACK_NO_TOOL_NOTICE.to_string()),
        };
    }
    if !probe.is_secret_service_daemon_available() {
        return CredentialStoreInit {
            store: Arc::new(InMemoryCredentialStore::new()),
            is_persistent: false,
            fallback_notice: Some(KEYRING_FALLBACK_NOTICE.to_string()),
        };
    }
    CredentialStoreInit {
        store: Arc::new(SecretServiceCredentialStore::new()),
        is_persistent: true,
        fallback_notice: None,
    }
}

/// Runtime factory wiring Mumbo Linux's default credential store.
pub fn default_credential_store_init() -> CredentialStoreInit {
    let env = SessionEnv::from_process_env();
    init_credential_store_with_probe(&env, &SystemSecretServiceProbe)
}

#[cfg(test)]
mod tests {
    use super::*;
    use mumbo_core::credentials::CredentialKind;
    use std::sync::Mutex;

    #[derive(Default)]
    struct RecordedCall {
        args: Vec<String>,
        stdin_data: Option<Vec<u8>>,
    }

    struct MockSecretToolRunner {
        calls: Mutex<Vec<RecordedCall>>,
        next_result: Mutex<Option<io::Result<SecretToolOutput>>>,
    }

    impl MockSecretToolRunner {
        fn new(result: io::Result<SecretToolOutput>) -> Self {
            Self {
                calls: Mutex::new(Vec::new()),
                next_result: Mutex::new(Some(result)),
            }
        }

        fn calls(&self) -> Vec<RecordedCall> {
            let mut guard = self.calls.lock().unwrap();
            std::mem::take(&mut *guard)
        }
    }

    impl SecretToolRunner for MockSecretToolRunner {
        fn run(&self, args: &[&str], stdin_data: Option<&[u8]>) -> io::Result<SecretToolOutput> {
            self.calls.lock().unwrap().push(RecordedCall {
                args: args.iter().map(|s| s.to_string()).collect(),
                stdin_data: stdin_data.map(|b| b.to_vec()),
            });
            self.next_result.lock().unwrap().take().unwrap_or_else(|| {
                Ok(SecretToolOutput {
                    status_code: Some(0),
                    success: true,
                    stdout: Vec::new(),
                    stderr: Vec::new(),
                })
            })
        }
    }

    struct MockProbe {
        installed: bool,
        daemon: bool,
    }

    impl SecretServiceProbe for MockProbe {
        fn is_secret_tool_installed(&self) -> bool {
            self.installed
        }

        fn is_secret_service_daemon_available(&self) -> bool {
            self.daemon
        }
    }

    fn ok_output(stdout: &[u8]) -> io::Result<SecretToolOutput> {
        Ok(SecretToolOutput {
            status_code: Some(0),
            success: true,
            stdout: stdout.to_vec(),
            stderr: Vec::new(),
        })
    }

    fn err_output(code: i32, stderr: &str) -> io::Result<SecretToolOutput> {
        Ok(SecretToolOutput {
            status_code: Some(code),
            success: false,
            stdout: Vec::new(),
            stderr: stderr.as_bytes().to_vec(),
        })
    }

    #[test]
    fn store_passes_secret_strictly_over_stdin_and_never_argv() {
        let runner = Arc::new(MockSecretToolRunner::new(ok_output(b"")));
        let store = SecretServiceCredentialStore::with_runner(
            Arc::clone(&runner) as Arc<dyn SecretToolRunner>
        );
        let key = CredentialKey::new(
            "HTTPS://Voice.Example.COM:443/team/",
            CredentialKind::AccountPassword,
        )
        .unwrap();
        let secret = b"super-secret-pw-with spaces!\n";
        store.save_secret(&key, secret).unwrap();

        let calls = runner.calls();
        assert_eq!(calls.len(), 1);
        let call = &calls[0];
        assert_eq!(call.stdin_data.as_deref(), Some(secret.as_slice()));
        assert!(!call
            .args
            .iter()
            .any(|arg| arg.contains("super-secret-pw-with spaces!")));
        assert_eq!(call.args[0], "store");
        assert!(call.args.windows(2).any(|w| w == ["service", "mumbo"]));
        assert!(call
            .args
            .windows(2)
            .any(|w| w == ["server_url", "https://voice.example.com/team"]));
        assert!(call
            .args
            .windows(2)
            .any(|w| w == ["kind", "account_password"]));
    }

    #[test]
    fn lookup_trims_only_single_trailing_newline_and_maps_not_found() {
        let key = CredentialKey::new("https://voice.example.com", CredentialKind::AccountPassword)
            .unwrap();

        // Trailing spaces and an inner/extra newline are preserved; only one trailing '\n' is stripped.
        let runner = Arc::new(MockSecretToolRunner::new(ok_output(b"pw  \n\n")));
        let store = SecretServiceCredentialStore::with_runner(
            Arc::clone(&runner) as Arc<dyn SecretToolRunner>
        );
        assert_eq!(
            store.load_secret(&key).unwrap().as_deref(),
            Some(b"pw  \n".as_slice())
        );

        // Exit 1 with empty stderr means missing entry.
        let runner_miss = Arc::new(MockSecretToolRunner::new(err_output(1, "")));
        let store_miss = SecretServiceCredentialStore::with_runner(
            Arc::clone(&runner_miss) as Arc<dyn SecretToolRunner>
        );
        assert_eq!(store_miss.load_secret(&key).unwrap(), None);

        // Clear uses matching attributes and is idempotent on missing entry.
        let runner_clr = Arc::new(MockSecretToolRunner::new(err_output(1, "")));
        let store_clr = SecretServiceCredentialStore::with_runner(
            Arc::clone(&runner_clr) as Arc<dyn SecretToolRunner>
        );
        store_clr.delete_secret(&key).unwrap();
        let calls = runner_clr.calls();
        assert_eq!(calls[0].args[0], "clear");
        assert!(calls[0].stdin_data.is_none());
    }

    #[test]
    fn maps_locked_unavailable_and_missing_binary_errors_without_echoing_stderr() {
        let key =
            CredentialKey::new("https://voice.example.com", CredentialKind::RefreshToken).unwrap();

        let locked_runner = Arc::new(MockSecretToolRunner::new(err_output(
            1,
            "secret-tool: Cannot unlock collection (locked)",
        )));
        let locked_store = SecretServiceCredentialStore::with_runner(
            Arc::clone(&locked_runner) as Arc<dyn SecretToolRunner>
        );
        assert_eq!(
            locked_store.load_secret(&key),
            Err(CredentialStoreError::InteractionNotAllowed)
        );

        let no_dbus_runner = Arc::new(MockSecretToolRunner::new(err_output(
            1,
            "Cannot autolaunch D-Bus without X11 $DISPLAY",
        )));
        let no_dbus_store = SecretServiceCredentialStore::with_runner(
            Arc::clone(&no_dbus_runner) as Arc<dyn SecretToolRunner>
        );
        assert_eq!(
            no_dbus_store.load_secret(&key),
            Err(CredentialStoreError::NotSupported)
        );

        let missing_bin_runner = Arc::new(MockSecretToolRunner::new(Err(io::Error::new(
            io::ErrorKind::NotFound,
            "secret-tool not found",
        ))));
        let missing_store = SecretServiceCredentialStore::with_runner(Arc::clone(
            &missing_bin_runner,
        )
            as Arc<dyn SecretToolRunner>);
        assert_eq!(
            missing_store.load_secret(&key),
            Err(CredentialStoreError::NotSupported)
        );

        let other_runner = Arc::new(MockSecretToolRunner::new(err_output(
            2,
            "unexpected stderr containing secret-leak-sentinel",
        )));
        let other_store = SecretServiceCredentialStore::with_runner(
            Arc::clone(&other_runner) as Arc<dyn SecretToolRunner>
        );
        let err = other_store.load_secret(&key).unwrap_err();
        assert_eq!(err, CredentialStoreError::StorageFailed { code: 2 });
        assert!(!err.to_string().contains("secret-leak-sentinel"));
    }

    #[test]
    fn runtime_factory_falls_back_with_non_blocking_notice_when_unavailable() {
        let no_dbus = SessionEnv::default();
        let res = init_credential_store_with_probe(
            &no_dbus,
            &MockProbe {
                installed: true,
                daemon: true,
            },
        );
        assert!(!res.is_persistent);
        assert!(res
            .fallback_notice
            .as_deref()
            .is_some_and(|n| n.contains("in memory")));

        let with_dbus = SessionEnv {
            dbus_session_bus_address: Some("unix:path=/run/user/1000/bus".to_string()),
            ..SessionEnv::default()
        };
        let no_tool = init_credential_store_with_probe(
            &with_dbus,
            &MockProbe {
                installed: false,
                daemon: true,
            },
        );
        assert!(!no_tool.is_persistent);
        assert!(no_tool.fallback_notice.is_some());

        let no_daemon = init_credential_store_with_probe(
            &with_dbus,
            &MockProbe {
                installed: true,
                daemon: false,
            },
        );
        assert!(!no_daemon.is_persistent);
        assert!(no_daemon.fallback_notice.is_some());

        let ready = init_credential_store_with_probe(
            &with_dbus,
            &MockProbe {
                installed: true,
                daemon: true,
            },
        );
        assert!(ready.is_persistent);
        assert!(ready.fallback_notice.is_none());
    }
}
