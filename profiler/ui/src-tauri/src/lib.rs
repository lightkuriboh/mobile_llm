use std::net::{SocketAddr, TcpStream};
use std::path::PathBuf;
use std::process::{Child, Command};
use std::sync::Mutex;
use std::thread;
use std::time::{Duration, Instant};
use tauri::{Manager, RunEvent};

struct DaemonProcess(Mutex<Option<Child>>);

fn configured_daemon_url() -> String {
    std::env::var("MLLM_PROFILER_URL")
        .ok()
        .map(|s| s.trim().trim_end_matches('/').to_string())
        .filter(|s| !s.is_empty())
        .unwrap_or_else(|| "http://127.0.0.1:8765".to_string())
}

fn daemon_port_from_url(url: &str) -> u16 {
    let without_scheme = url
        .split_once("://")
        .map(|(_, rest)| rest)
        .unwrap_or(url);
    let authority = without_scheme.split('/').next().unwrap_or("");
    authority
        .rsplit_once(':')
        .and_then(|(_, port_str)| port_str.parse::<u16>().ok())
        .unwrap_or(8765)
}

fn daemon_is_listening(port: u16) -> bool {
    let addr = SocketAddr::from(([127, 0, 0, 1], port));
    TcpStream::connect_timeout(&addr, Duration::from_millis(250)).is_ok()
}

fn build_daemon_candidates() -> Vec<(PathBuf, Vec<String>)> {
    let mut candidates: Vec<(PathBuf, Vec<String>)> = vec![(
        PathBuf::from("mllm-prof"),
        vec!["serve".to_string(), "--port".to_string()],
    )];

    // Check relative to the running binary (packaged or target/debug/release) and Cargo manifest.
    let mut search_roots: Vec<PathBuf> = Vec::new();
    if let Ok(exe) = std::env::current_exe() {
        for ancestor in exe.ancestors().take(6) {
            search_roots.push(ancestor.to_path_buf());
        }
    }
    if let Some(manifest_dir) = option_env!("CARGO_MANIFEST_DIR") {
        let mpath = PathBuf::from(manifest_dir);
        for ancestor in mpath.ancestors().take(4) {
            search_roots.push(ancestor.to_path_buf());
        }
    }

    let venv_rel = if cfg!(windows) {
        PathBuf::from("daemon/.venv/Scripts/mllm-prof.exe")
    } else {
        PathBuf::from("daemon/.venv/bin/mllm-prof")
    };
    for root in search_roots {
        let candidate = root.join(&venv_rel);
        if candidate.is_file() {
            candidates.push((candidate, vec!["serve".to_string(), "--port".to_string()]));
            break;
        }
    }

    let python_bin = if cfg!(windows) { "python" } else { "python3" };
    candidates.push((
        PathBuf::from(python_bin),
        vec![
            "-m".to_string(),
            "mllm_profiler.cli".to_string(),
            "serve".to_string(),
            "--port".to_string(),
        ],
    ));

    candidates
}

fn spawn_python_daemon(port: u16) -> Option<Child> {
    if daemon_is_listening(port) {
        return None;
    }
    let port_str = port.to_string();
    for (bin, args) in build_daemon_candidates() {
        let mut cmd = Command::new(&bin);
        cmd.args(&args).arg(&port_str);
        if let Ok(mut child) = cmd.spawn() {
            // Confirm the candidate did not exit immediately (e.g. missing module or bad venv).
            thread::sleep(Duration::from_millis(150));
            match child.try_wait() {
                Ok(None) => return Some(child),
                Ok(Some(_)) => continue,
                Err(_) => return Some(child),
            }
        }
    }
    None
}

fn shutdown_daemon(mut child: Child) {
    #[cfg(unix)]
    {
        let pid = child.id().to_string();
        let _ = Command::new("kill").args(["-TERM", &pid]).status();
        let deadline = Instant::now() + Duration::from_secs(2);
        while Instant::now() < deadline {
            match child.try_wait() {
                Ok(Some(_)) => return,
                Ok(None) => thread::sleep(Duration::from_millis(100)),
                Err(_) => break,
            }
        }
    }
    let _ = child.kill();
    let _ = child.wait();
}

#[tauri::command]
fn get_daemon_url() -> String {
    configured_daemon_url()
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let url = configured_daemon_url();
    let port = daemon_port_from_url(&url);

    let app = tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .manage(DaemonProcess(Mutex::new(None)))
        .setup(move |app| {
            if let Some(child) = spawn_python_daemon(port) {
                if let Some(state) = app.try_state::<DaemonProcess>() {
                    if let Ok(mut guard) = state.0.lock() {
                        *guard = Some(child);
                    }
                }
            }
            Ok(())
        })
        .invoke_handler(tauri::generate_handler![get_daemon_url])
        .build(tauri::generate_context!())
        .expect("failed to build Pocket Profiler Tauri desktop app");

    app.run(|app_handle, event| {
        if let RunEvent::Exit = event {
            if let Some(state) = app_handle.try_state::<DaemonProcess>() {
                if let Ok(mut guard) = state.0.lock() {
                    if let Some(child) = guard.take() {
                        shutdown_daemon(child);
                    }
                }
            }
        }
    });
}
