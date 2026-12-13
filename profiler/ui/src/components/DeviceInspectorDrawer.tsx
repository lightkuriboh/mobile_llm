import { useEffect, useId, useRef, useState } from "react";
import { profilerApi } from "../api/client";
import type { DeviceSnapshot, SoftwareSnapshot } from "../types/profiler";

interface DeviceInspectorDrawerProps {
  device: DeviceSnapshot | null;
  onClose: () => void;
}

/**
 * Native <dialog> inspector drawer following Modern Web Guidance:
 * - showModal() (no manual role="dialog" or aria-modal)
 * - closedby="any" + pointer-position outside click fallback
 * - Accessible level-1 heading referenced by aria-labelledby
 */
export function DeviceInspectorDrawer({ device, onClose }: DeviceInspectorDrawerProps) {
  const dialogRef = useRef<HTMLDialogElement>(null);
  const titleId = useId();
  const [sw, setSw] = useState<SoftwareSnapshot | null>(null);
  const [swErr, setSwErr] = useState<string | null>(null);
  const serial = device?.serial ?? null;

  useEffect(() => {
    const el = dialogRef.current;
    if (!el) return;
    if (serial) {
      if (!el.open) el.showModal();
      const controller = new AbortController();
      setSw(null);
      setSwErr(null);
      profilerApi
        .deviceSoftware(serial, "app", controller.signal)
        .then((res) => {
          if (!controller.signal.aborted) setSw(res);
        })
        .catch((err) => {
          if (!controller.signal.aborted) {
            setSw(null);
            setSwErr(`Failed to probe software fingerprint: ${String(err)}`);
          }
        });
      return () => controller.abort();
    } else if (el.open) {
      el.close();
    }
  }, [serial]);

  // Light-dismiss pointer fallback when browser lacks `closedby="any"`
  useEffect(() => {
    const el = dialogRef.current;
    if (!el || "closedBy" in HTMLDialogElement.prototype) return;
    const isOutside = (e: PointerEvent) => {
      const r = el.getBoundingClientRect();
      return e.clientX < r.left || e.clientX > r.right || e.clientY < r.top || e.clientY > r.bottom;
    };
    let pressedOutside = false;
    const onDown = (e: PointerEvent) => {
      pressedOutside = isOutside(e);
    };
    const onUp = (e: PointerEvent) => {
      if (pressedOutside && isOutside(e)) el.close();
    };
    el.addEventListener("pointerdown", onDown);
    el.addEventListener("pointerup", onUp);
    return () => {
      el.removeEventListener("pointerdown", onDown);
      el.removeEventListener("pointerup", onUp);
    };
  }, []);

  return (
    <dialog
      ref={dialogRef}
      className="inspector-dialog"
      aria-labelledby={titleId}
      onClose={onClose}
      {...({ closedby: "any" } as Record<string, string>)}
    >
      {device && (
        <>
          <div className="dialog-header">
            <div>
              <h1 id={titleId}>{device.alias || device.model}</h1>
              <div className="mono" style={{ fontSize: 11.5, color: "var(--text-muted)" }}>
                {device.serial} · {device.platform.toUpperCase()} · {device.transport}
              </div>
            </div>
            <button type="button" className="btn sm" onClick={() => dialogRef.current?.close()}>
              Close
            </button>
          </div>
          <div className="dialog-body">
            <h2 style={{ fontSize: 13, margin: "0 0 8px" }}>Compute & Related Hardware</h2>
            <div className="kv-grid" style={{ marginBlockEnd: 16 }}>
              <div className="kv-key">Device / Codename</div>
              <div>
                {device.model} ({device.codename || "—"})
              </div>
              <div className="kv-key">SoC</div>
              <div className="mono">{device.soc}</div>
              <div className="kv-key">CPU Cores & Clusters</div>
              <div>
                <span className="mono">{device.cpu_cores} cores</span>
                {device.cpu_clusters.length > 0 && (
                  <div style={{ marginTop: 4, display: "flex", flexWrap: "wrap", gap: 4 }}>
                    {device.cpu_clusters.map((c) => (
                      <span key={c.name} className="badge mono">
                        {c.cores}× {c.name} ({c.min_mhz}–{c.max_mhz} MHz)
                      </span>
                    ))}
                  </div>
                )}
              </div>
              <div className="kv-key">ARM ISA Features</div>
              <div style={{ display: "flex", flexWrap: "wrap", gap: 4 }}>
                {device.cpu_isa.length > 0
                  ? device.cpu_isa.map((f) => (
                      <span key={f} className="badge accent mono">
                        {f}
                      </span>
                    ))
                  : "—"}
              </div>
              <div className="kv-key">GPU & Vulkan</div>
              <div>
                {device.gpu_renderer}
                <div className="mono" style={{ fontSize: 11.5, color: "var(--text-muted)" }}>
                  Vulkan {device.vulkan_version}
                  {device.vulkan_extensions.length > 0
                    ? ` · ${device.vulkan_extensions.join(", ")}`
                    : ""}
                </div>
              </div>
              <div className="kv-key">NPU / TPU / DSP</div>
              <div>
                {device.npu_info}
                {device.pixel_tpu_detected && (
                  <span className="badge purple" style={{ marginInlineStart: 6 }}>
                    Pixel EdgeTPU
                  </span>
                )}
              </div>
              <div className="kv-key">RAM & Storage</div>
              <div className="mono">
                {device.avail_ram_mb.toFixed(0)} / {device.total_ram_mb.toFixed(0)} MB RAM · Swap{" "}
                {device.swap_total_mb.toFixed(0)} MB · Free {(device.storage_free_mb / 1024).toFixed(1)} GB
              </div>
              <div className="kv-key">Thermal & Power</div>
              <div className="mono">
                {device.battery_temp_c ?? "—"}°C ({device.thermal_status}) · Battery{" "}
                {device.battery_level_pct ?? "—"}% ({device.charging_state})
                {device.power_rails.length > 0 && (
                  <div style={{ marginTop: 4 }}>
                    ODPM Rails: {device.power_rails.join(", ")}
                  </div>
                )}
              </div>
            </div>

            <h2 style={{ fontSize: 13, margin: "0 0 8px" }}>Software, Kernel & Engine Versions</h2>
            {sw ? (
              <div className="kv-grid">
                <div className="kv-key">OS & API Level</div>
                <div className="mono">
                  {sw.os_version} (API {sw.sdk_int}) · Patch {sw.security_patch || "—"}
                </div>
                <div className="kv-key">Kernel</div>
                <div className="mono">{sw.kernel_version || "—"}</div>
                <div className="kv-key">Build Fingerprint</div>
                <div className="mono" style={{ wordBreak: "break-all" }}>
                  {sw.build_fingerprint || "—"}
                </div>
                <div className="kv-key">SELinux / Root</div>
                <div className="mono">
                  {sw.selinux_mode} · rooted={String(sw.rooted)}
                </div>
                <div className="kv-key">Engine Versions</div>
                <div style={{ display: "flex", flexDirection: "column", gap: 3 }}>
                  {Object.entries(sw.engine_versions).length > 0
                    ? Object.entries(sw.engine_versions).map(([k, v]) => (
                        <span key={k} className="mono">
                          <strong>{k}:</strong> {v}
                        </span>
                      ))
                    : "Probed on run start"}
                </div>
                {sw.attestation_report && (
                  <>
                    <div className="kv-key">Keystore Attestation</div>
                    <div className="mono">
                      {String(sw.attestation_report.securityLevel ?? "—")} · Boot{" "}
                      {String(sw.attestation_report.verifiedBootState ?? "—")} (locked=
                      {String(sw.attestation_report.deviceLocked ?? "—")})
                    </div>
                  </>
                )}
              </div>
            ) : swErr ? (
              <div className="alert err" style={{ marginBottom: 0 }}>
                {swErr}
              </div>
            ) : (
              <div style={{ color: "var(--text-muted)" }}>Probing software fingerprint…</div>
            )}
          </div>
        </>
      )}
    </dialog>
  );
}
