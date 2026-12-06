use std::net::TcpStream;
use std::process::{Child, Command};
use std::sync::Mutex;
use std::time::Duration;
use tauri::{Manager, RunEvent};

struct DaemonProcess(Mutex<Option<Child>>);

fn daemon_is_listening(port: u16) -> bool {
    TcpStream::connect_timeout(
        &format!("127.0.0.1:{}", port).parse().unwrap(),
        Duration::from_millis(250),
    )
    .is_ok()
}

fn spawn_python_daemon(port: u16) -> Option<Child> {
    if daemon_is_listening(port) {
        return None;
    }
    let candidates: &[(&str, &[&str])] = &[
        ("mllm-prof", &["serve", "--port"]),
        ("../daemon/.venv/bin/mllm-prof", &["serve", "--port"]),
        ("python3", &["-m", "mllm_profiler.cli", "serve", "--port"]),
    ];
    let port_str = port.to_string();
    for (bin, args) in candidates {
        let mut cmd = Command::new(bin);
        cmd.args(*args).arg(&port_str);
        if let Ok(child) = cmd.spawn() {
            return Some(child);
        }
    }
    None
}

#[tauri::command]
fn get_daemon_url() -> String {
    std::env::var("MLLM_PROFILER_URL").unwrap_or_else(|_| "http://127.0.0.1:8765".to_string())
}

#[cfg_attr(mobile, tauri::mobile_entry_point)]
pub fn run() {
    let daemon_child = spawn_python_daemon(8765);
    let app = tauri::Builder::default()
        .plugin(tauri_plugin_opener::init())
        .manage(DaemonProcess(Mutex::new(daemon_child)))
        .invoke_handler(tauri::generate_handler![get_daemon_url])
        .build(tauri::generate_context!())
        .expect("failed to build Pocket Profiler Tauri desktop app");

    app.run(|app_handle, event| {
        if let RunEvent::Exit = event {
            if let Some(state) = app_handle.try_state::<DaemonProcess>() {
                if let Ok(mut guard) = state.0.lock() {
                    if let Some(mut child) = guard.take() {
                        let _ = child.kill();
                    }
                }
            }
        }
    });
}
