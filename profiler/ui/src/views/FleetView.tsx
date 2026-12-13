import { useRef, useState } from "react";
import { profilerApi } from "../api/client";
import { DeviceInspectorDrawer } from "../components/DeviceInspectorDrawer";
import type { DaemonHealth, DeviceSnapshot } from "../types/profiler";

interface FleetViewProps {
  devices: DeviceSnapshot[];
  health: DaemonHealth | null;
  onRefresh: () => void;
}

export function FleetView({ devices, health, onRefresh }: FleetViewProps) {
  const [selectedSerial, setSelectedSerial] = useState<string | null>(null);
  const [hostPort, setHostPort] = useState("");
  const [notice, setNotice] = useState<{ text: string; isError: boolean } | null>(null);
  const [wirelessErr, setWirelessErr] = useState<string | null>(null);
  const [busy, setBusy] = useState(false);
  const wirelessDialogRef = useRef<HTMLDialogElement>(null);

  const selected = devices.find((d) => d.serial === selectedSerial) ?? null;

  const handleToggleMock = async () => {
    if (busy) return;
    setBusy(true);
    setNotice(null);
    try {
      await profilerApi.toggleMock(!health?.mock_fleet_enabled);
      onRefresh();
    } catch (err) {
      setNotice({ text: `Failed to toggle mock fleet: ${String(err)}`, isError: true });
    } finally {
      setBusy(false);
    }
  };

  const handleWirelessConnect = async (e: React.FormEvent) => {
    e.preventDefault();
    if (!hostPort.trim() || busy) return;
    setBusy(true);
    setWirelessErr(null);
    try {
      const res = await profilerApi.wirelessAdb({ host_port: hostPort.trim() });
      if (res.ok) {
        wirelessDialogRef.current?.close();
        setHostPort("");
        setNotice({ text: res.message, isError: false });
        onRefresh();
      } else {
        setWirelessErr(res.message);
      }
    } catch (err) {
      setWirelessErr(String(err));
    } finally {
      setBusy(false);
    }
  };

  const handleTcpipHandoff = async (serial: string) => {
    if (busy) return;
    setBusy(true);
    setNotice(null);
    try {
      const res = await profilerApi.wirelessAdb({ serial, port: 5555 });
      setNotice({ text: `${serial}: ${res.message}`, isError: !res.ok });
      onRefresh();
    } catch (err) {
      setNotice({ text: `${serial}: ${String(err)}`, isError: true });
    } finally {
      setBusy(false);
    }
  };

  return (
    <div>
      <div className="page-header">
        <div>
          <h1>Device Fleet</h1>
          <p>
            Attach multiple Android phones over USB or Wireless ADB. Inspect hardware, accelerators,
            OS/driver versions, and live thermals.
          </p>
        </div>
        <div className="actions-row">
          <button
            type="button"
            className="btn"
            onClick={() => {
              setWirelessErr(null);
              wirelessDialogRef.current?.showModal();
            }}
          >
            + Wireless ADB
          </button>
          <button
            type="button"
            className={health?.mock_fleet_enabled ? "btn primary" : "btn"}
            disabled={busy}
            onClick={handleToggleMock}
          >
            {health?.mock_fleet_enabled ? "Mock 3-Phone Lab: ON" : "Enable Mock 3-Phone Lab"}
          </button>
          <button type="button" className="btn" onClick={onRefresh}>
            Refresh ADB
          </button>
        </div>
      </div>

      {notice && (
        <div
          className={`alert ${notice.isError ? "err" : "ok"}`}
          style={{ display: "flex", justifyContent: "space-between", alignItems: "center", gap: 8 }}
        >
          <span>{notice.text}</span>
          <button type="button" className="btn sm" onClick={() => setNotice(null)}>
            Dismiss
          </button>
        </div>
      )}

      {devices.length === 0 ? (
        <div className="card" style={{ textAlign: "center", padding: "36px 20px" }}>
          <h2 style={{ margin: "0 0 8px", fontSize: 16 }}>No Android devices detected via ADB</h2>
          <p style={{ color: "var(--text-muted)", maxWidth: 520, margin: "0 auto 16px" }}>
            Connect one or more Android devices with USB debugging enabled, connect via Wireless ADB,
            or toggle the built-in <strong>Mock 3-Phone Lab</strong> (Pixel 10 Pro · Galaxy S25
            Ultra · Budget 6GB) to test multi-device matrices and Perfetto reports immediately.
          </p>
          <button
            type="button"
            className="btn primary"
            disabled={busy}
            onClick={handleToggleMock}
          >
            Enable Mock 3-Phone Lab Fleet
          </button>
        </div>
      ) : (
        <div className="grid-3">
          {devices.map((dev) => {
            const tempClass =
              (dev.battery_temp_c ?? 0) >= 40
                ? "err"
                : (dev.battery_temp_c ?? 0) >= 36
                  ? "warn"
                  : "ok";
            const stateClass =
              dev.state === "running"
                ? "accent"
                : dev.state === "cooling_down"
                  ? "warn"
                  : dev.state === "error" || dev.state === "offline"
                    ? "err"
                    : "ok";
            return (
              <div key={dev.serial} className="card" style={{ display: "flex", flexDirection: "column", gap: 10 }}>
                <div style={{ display: "flex", justifyContent: "space-between", alignItems: "flex-start", gap: 8 }}>
                  <div>
                    <div style={{ fontWeight: 700, fontSize: 14.5 }}>{dev.alias || dev.model}</div>
                    <div className="mono" style={{ fontSize: 11.5, color: "var(--text-muted)" }}>
                      {dev.serial} · {dev.soc}
                    </div>
                  </div>
                  <span className={`badge ${stateClass}`}>{dev.state}</span>
                </div>

                <div style={{ display: "flex", flexWrap: "wrap", gap: 5 }}>
                  <span className="badge mono">{dev.transport.toUpperCase()}</span>
                  <span className="badge mono">{(dev.total_ram_mb / 1024).toFixed(1)} GB RAM</span>
                  <span className="badge mono">{dev.cpu_cores} cores</span>
                  <span className="badge mono">Vulkan {dev.vulkan_version}</span>
                  {dev.pixel_tpu_detected && <span className="badge purple">Pixel EdgeTPU</span>}
                  {dev.power_rails.length > 0 && <span className="badge accent">ODPM Rails</span>}
                </div>

                <div className="kv-grid" style={{ fontSize: 12 }}>
                  <div className="kv-key">GPU</div>
                  <div>{dev.gpu_renderer}</div>
                  <div className="kv-key">NPU / Accelerator</div>
                  <div>{dev.npu_info}</div>
                  <div className="kv-key">Free RAM / Disk</div>
                  <div className="mono">
                    {dev.avail_ram_mb.toFixed(0)} MB · {(dev.storage_free_mb / 1024).toFixed(1)} GB
                  </div>
                  <div className="kv-key">Thermal / Battery</div>
                  <div className="mono">
                    <span className={`badge ${tempClass}`}>
                      {dev.battery_temp_c ?? "—"}°C · {dev.thermal_status}
                    </span>{" "}
                    {dev.battery_level_pct ?? "—"}% ({dev.charging_state})
                  </div>
                </div>

                <div className="actions-row" style={{ marginTop: "auto", paddingTop: 6 }}>
                  <button
                    type="button"
                    className="btn sm primary"
                    onClick={() => setSelectedSerial(dev.serial)}
                  >
                    Inspect HW / SW
                  </button>
                  {dev.transport === "usb" && (
                    <button
                      type="button"
                      className="btn sm"
                      disabled={busy}
                      onClick={() => handleTcpipHandoff(dev.serial)}
                    >
                      Switch to Wi-Fi ADB
                    </button>
                  )}
                </div>
              </div>
            );
          })}
        </div>
      )}

      <div className="card" style={{ marginTop: 16 }}>
        <div className="card-title">
          <span>Cross-OS & Platform Roadmap</span>
          <span className="badge accent">Android MVP Active · iOS Phase 3 Planned</span>
        </div>
        <p style={{ margin: 0, color: "var(--text-muted)", fontSize: 12.5 }}>
          Device transport, HW/SW fingerprinting, and trace storage are isolated behind an
          OS-agnostic daemon contract. <strong>iOS physical device support</strong> (
          <code>xcrun devicectl</code> / <code>pymobiledevice3</code>, Metal/ANE fingerprinting, iOS
          Pocket Chat harness, and Apple Instruments <code>xctrace</code>) is scheduled for Phase 3,
          alongside an optional <strong>Flutter Desktop</strong> UI attaching to the same Python
          daemon API.
        </p>
      </div>

      <DeviceInspectorDrawer device={selected} onClose={() => setSelectedSerial(null)} />

      <dialog
        ref={wirelessDialogRef}
        className="center-dialog"
        aria-labelledby="wireless-adb-title"
        {...({ closedby: "any" } as Record<string, string>)}
      >
        <div className="dialog-header">
          <h1 id="wireless-adb-title">Connect Wireless ADB Device</h1>
          <button
            type="button"
            className="btn sm"
            onClick={() => wirelessDialogRef.current?.close()}
          >
            Close
          </button>
        </div>
        <form className="dialog-body" onSubmit={handleWirelessConnect}>
          <p style={{ marginTop: 0, color: "var(--text-muted)", fontSize: 12.5 }}>
            Using Wireless ADB lets you unplug USB charging during runs to eliminate USB-charging
            heat and capture clean battery discharge power measurements.
          </p>
          {wirelessErr && <div className="alert err">{wirelessErr}</div>}
          <div className="field" style={{ marginBottom: 14 }}>
            <label htmlFor="adb-host-port">Device IP : Port</label>
            <input
              id="adb-host-port"
              className="input mono"
              placeholder="192.168.1.42:5555"
              value={hostPort}
              onChange={(e) => setHostPort(e.target.value)}
              autoFocus
            />
          </div>
          <div className="actions-row" style={{ justifyContent: "flex-end" }}>
            <button
              type="button"
              className="btn"
              onClick={() => wirelessDialogRef.current?.close()}
            >
              Cancel
            </button>
            <button type="submit" className="btn primary" disabled={busy}>
              Connect
            </button>
          </div>
        </form>
      </dialog>
    </div>
  );
}
