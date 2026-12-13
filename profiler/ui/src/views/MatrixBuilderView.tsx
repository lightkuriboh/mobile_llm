import { useEffect, useState } from "react";
import { profilerApi } from "../api/client";
import type {
  DatasetRecord,
  DeviceSnapshot,
  ModelArtifact,
  PreflightResult,
} from "../types/profiler";

interface MatrixBuilderViewProps {
  devices: DeviceSnapshot[];
  models: ModelArtifact[];
  datasets: DatasetRecord[];
  onLaunched: (expId: string) => void;
}

interface ConfigDraft {
  id: string;
  harnessMode: "app" | "native_cli";
  runner: string;
  engine: string;
  backend: string;
  threads: number;
  kvCache: string;
  speculative: string;
  perfettoPreset: string;
  repeats: number;
}

const DEFAULT_CONFIGS: ConfigDraft[] = [
  {
    id: "app_llama_vulkan_q8kv",
    harnessMode: "app",
    runner: "pocket_chat_apk",
    engine: "llama_cpp",
    backend: "vulkan",
    threads: 4,
    kvCache: "q8_0",
    speculative: "off",
    perfettoPreset: "standard",
    repeats: 2,
  },
  {
    id: "native_llama_vulkan_q8kv",
    harnessMode: "native_cli",
    runner: "llama-cli",
    engine: "llama_cpp",
    backend: "vulkan",
    threads: 4,
    kvCache: "q8_0",
    speculative: "off",
    perfettoPreset: "standard",
    repeats: 2,
  },
  {
    id: "app_litert_npu_mtp",
    harnessMode: "app",
    runner: "pocket_chat_apk",
    engine: "litert_lm",
    backend: "npu",
    threads: 0,
    kvCache: "f16",
    speculative: "mtp",
    perfettoPreset: "power_rails",
    repeats: 2,
  },
];

export function MatrixBuilderView({
  devices,
  models,
  datasets,
  onLaunched,
}: MatrixBuilderViewProps) {
  const [tab, setTab] = useState<"visual" | "yaml">("visual");
  const [expName, setExpName] = useState("multi_phone_matrix_sweep");
  const [cooldownEnabled, setCooldownEnabled] = useState(true);
  const [targetTempC, setTargetTempC] = useState(34);
  const [airplaneMode, setAirplaneMode] = useState(false);
  const [selectedDataset, setSelectedDataset] = useState(
    datasets[0]?.id || "starter_text_throughput"
  );
  const [configs, setConfigs] = useState<ConfigDraft[]>(DEFAULT_CONFIGS);
  // Map of `${deviceSerial}::${configId}` -> modelId (empty = unchecked)
  const [assignments, setAssignments] = useState<Record<string, string>>({});
  const [yamlText, setYamlText] = useState("");
  const [yamlDirty, setYamlDirty] = useState(false);
  const [preflight, setPreflight] = useState<PreflightResult | null>(null);
  const [error, setError] = useState<string | null>(null);
  const [launching, setLaunching] = useState(false);

  // Sync selectedDataset once datasets finish loading asynchronously.
  useEffect(() => {
    if (datasets.length === 0) return;
    if (!datasets.some((d) => d.id === selectedDataset)) {
      setSelectedDataset(datasets[0].id);
    }
  }, [datasets, selectedDataset]);

  // Initialize sensible default sparse matrix when devices appear, validating against loaded models.
  useEffect(() => {
    if (devices.length === 0 || Object.keys(assignments).length > 0) return;
    const modelIds = new Set(models.map((m) => m.id));
    const pickModel = (preferred: string, engine: string): string => {
      if (modelIds.size === 0 || modelIds.has(preferred)) return preferred;
      return models.find((m) => m.engine === engine)?.id ?? "";
    };
    const init: Record<string, string> = {};
    for (const d of devices) {
      if (d.total_ram_mb >= 10000) {
        const llamaModel = pickModel("e4bQ4", "llama_cpp");
        if (llamaModel) {
          init[`${d.serial}::app_llama_vulkan_q8kv`] = llamaModel;
          init[`${d.serial}::native_llama_vulkan_q8kv`] = llamaModel;
        }
        if (d.pixel_tpu_detected) {
          const liteModel = pickModel("e4bLite", "litert_lm");
          if (liteModel) {
            init[`${d.serial}::app_litert_npu_mtp`] = liteModel;
          }
        }
      } else {
        const smallModel = pickModel("qwen3_06b_q8", "llama_cpp");
        if (smallModel) {
          init[`${d.serial}::app_llama_vulkan_q8kv`] = smallModel;
        }
      }
    }
    setAssignments(init);
  }, [devices, models]);

  const q = (val: string) => JSON.stringify(val);

  const buildYamlFromVisual = (): string => {
    const dsObj = datasets.find((d) => d.id === selectedDataset);
    const dsPath = dsObj?.path || `../datasets/${selectedDataset}.jsonl`;
    const safeTemp = Number.isFinite(targetTempC) ? targetTempC : 34;
    const cfgLines = configs
      .map((c) => {
        const runner =
          c.harnessMode === "native_cli"
            ? c.runner && c.runner !== "pocket_chat_apk"
              ? c.runner
              : "llama-cli"
            : "pocket_chat_apk";
        const flags =
          c.harnessMode === "app"
            ? `        package_id: "dev.localchat.mobile_llm_app"\n        build_flavor: "release"`
            : `        runner: ${q(runner)}\n        binary_path: ${q(`/data/local/tmp/mllm_profiler/bin/${runner}`)}\n        extra_args: ["--no-display-prompt", "--flash-attn"]`;
        return (
          `  ${q(c.id)}:\n` +
          `    harness:\n` +
          `      mode: ${q(c.harnessMode)}\n` +
          `      flags:\n${flags}\n` +
          `    engine: ${q(c.engine)}\n` +
          `    backend: ${q(c.backend)}\n` +
          `    context_window: 2048\n` +
          `    max_output_tokens: 96\n` +
          `    threads: ${Number.isFinite(c.threads) ? c.threads : 4}\n` +
          `    kv_cache_type: ${q(c.kvCache)}\n` +
          `    flash_attention: true\n` +
          `    temperature: 0.0\n` +
          `    seed: 42\n` +
          `    speculative_mode: ${q(c.speculative)}\n` +
          `    execution: { warmups: 1, repeats: ${Number.isFinite(c.repeats) ? c.repeats : 2}, reset_mode: "reset_kv_session" }\n` +
          `    perfetto: { preset: ${q(c.perfettoPreset)}, retention: "first_and_anomalies" }`
        );
      })
      .join("\n\n");

    const matrixBlocks: string[] = [];
    for (const dev of devices) {
      const runs: string[] = [];
      for (const cfg of configs) {
        const modelId = assignments[`${dev.serial}::${cfg.id}`];
        if (modelId) {
          runs.push(
            `      - { model: ${q(modelId)}, config: ${q(cfg.id)}, dataset: ${q(selectedDataset)} }`
          );
        }
      }
      if (runs.length > 0) {
        matrixBlocks.push(`  - device: ${q(dev.serial)}\n    runs:\n${runs.join("\n")}`);
      }
    }

    return (
      `experiment:\n` +
      `  name: ${q(expName)}\n` +
      `  thermal_policy:\n` +
      `    cooldown_between_runs: ${cooldownEnabled}\n` +
      `    target_battery_temp_c: ${safeTemp}\n` +
      `    require_thermal_status: "NONE"\n` +
      `    max_cooldown_sec: 180\n` +
      `  hygiene:\n` +
      `    airplane_mode: ${airplaneMode}\n` +
      `    min_battery_pct: 20\n\n` +
      `datasets:\n` +
      `  ${q(selectedDataset)}:\n` +
      `    path: ${q(dsPath)}\n` +
      `    validators: ["valid_json_when_requested", "expected_contains"]\n\n` +
      `configs:\n${cfgLines}\n\n` +
      `matrix:\n${matrixBlocks.join("\n\n") || "  []"}\n`
    );
  };

  const assignedCellCount = devices.reduce(
    (sum, dev) =>
      sum + configs.filter((cfg) => Boolean(assignments[`${dev.serial}::${cfg.id}`])).length,
    0
  );
  const canLaunch =
    tab === "yaml" ? yamlText.trim().length > 0 : assignedCellCount > 0;

  const activeYaml = tab === "yaml" && yamlDirty ? yamlText : buildYamlFromVisual();

  const handleLoadSample = async () => {
    setError(null);
    try {
      const res = await profilerApi.sampleManifest();
      setYamlText(res.yaml);
      setYamlDirty(true);
      setTab("yaml");
      setPreflight(null);
    } catch (err) {
      setError(`Failed to load sample YAML: ${String(err)}`);
    }
  };

  const handleValidate = async () => {
    setError(null);
    try {
      const res = await profilerApi.validateExperiment(activeYaml);
      setPreflight(res);
    } catch (err) {
      setError(String(err));
    }
  };

  const handleLaunch = async () => {
    if (!canLaunch) {
      setError("Assign at least one device × config cell (or enter YAML) before launching.");
      return;
    }
    setError(null);
    setLaunching(true);
    try {
      const exp = await profilerApi.runExperiment(activeYaml, false);
      onLaunched(exp.id);
    } catch (err) {
      setError(String(err));
    } finally {
      setLaunching(false);
    }
  };

  const updateConfig = (idx: number, patch: Partial<ConfigDraft>) => {
    setConfigs((prev) =>
      prev.map((c, i) => {
        if (i !== idx) return c;
        const next = { ...c, ...patch };
        if (patch.harnessMode === "native_cli" && next.runner === "pocket_chat_apk") {
          next.runner = "llama-cli";
        } else if (patch.harnessMode === "app") {
          next.runner = "pocket_chat_apk";
        }
        return next;
      })
    );
  };

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 14 }}>
      <div className="page-header" style={{ marginBottom: 0 }}>
        <div>
          <h1>Phone × Run-Config Experiment Matrix</h1>
          <p>
            Configure sparse or Cartesian assignments across attached phones, toggle{" "}
            <code>harness.mode</code> (<code>app</code> vs <code>native_cli</code>), set Perfetto
            presets, and run concurrently.
          </p>
        </div>
        <div className="actions-row">
          <button type="button" className="btn" onClick={handleLoadSample}>
            Load Sample Multi-Phone YAML
          </button>
          <button type="button" className="btn" onClick={handleValidate}>
            Run Preflight Checks
          </button>
          <button
            type="button"
            className="btn primary"
            disabled={launching || !canLaunch}
            onClick={handleLaunch}
          >
            {launching ? "Launching…" : "▶ Launch Fleet Experiment"}
          </button>
        </div>
      </div>

      {/* Accessible tablist (Modern Web Guidance: aria-selected + border underline) */}
      <div className="tablist" role="tablist" aria-label="Matrix editor mode">
        <button
          type="button"
          role="tab"
          className="tab-btn"
          aria-selected={tab === "visual"}
          onClick={() => setTab("visual")}
        >
          Visual Matrix Builder
        </button>
        <button
          type="button"
          role="tab"
          className="tab-btn"
          aria-selected={tab === "yaml"}
          onClick={() => {
            if (!yamlDirty) setYamlText(buildYamlFromVisual());
            setTab("yaml");
          }}
        >
          Declarative YAML Spec
        </button>
      </div>

      {error && <div className="alert err">{error}</div>}

      {preflight && (
        <div className={`alert ${preflight.valid ? (preflight.issues.length ? "warn" : "ok") : "err"}`}>
          <strong>
            Preflight {preflight.valid ? "PASSED" : "BLOCKED"} · {preflight.total_cells} matrix
            cell(s) · {preflight.issues.length} issue(s)
          </strong>
          {preflight.issues.length > 0 && (
            <ul style={{ margin: "6px 0 0", paddingLeft: 18 }}>
              {preflight.issues.map((iss, i) => (
                <li key={i}>
                  <strong>[{iss.severity.toUpperCase()}]</strong> {iss.cell_label} ({iss.code}):{" "}
                  {iss.message}
                </li>
              ))}
            </ul>
          )}
        </div>
      )}

      {tab === "visual" ? (
        <>
          <div className="grid-2">
            <div className="card">
              <div className="card-title">Experiment & Thermal Governance</div>
              <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 10 }}>
                <div className="field">
                  <label htmlFor="exp-name">Experiment Name</label>
                  <input
                    id="exp-name"
                    className="input mono"
                    value={expName}
                    onChange={(e) => setExpName(e.target.value)}
                  />
                </div>
                <div className="field">
                  <label htmlFor="exp-ds">Input Dataset</label>
                  <select
                    id="exp-ds"
                    className="select"
                    value={selectedDataset}
                    onChange={(e) => setSelectedDataset(e.target.value)}
                  >
                    {datasets.map((ds) => (
                      <option key={ds.id} value={ds.id}>
                        {ds.name} ({ds.item_count} items)
                      </option>
                    ))}
                  </select>
                </div>
                <div className="field">
                  <label htmlFor="cool-temp">Cooldown Target Battery Temp (°C)</label>
                  <input
                    id="cool-temp"
                    type="number"
                    className="input mono"
                    value={targetTempC}
                    onChange={(e) => setTargetTempC(Number(e.target.value))}
                  />
                </div>
                <div style={{ display: "flex", flexDirection: "column", justifyContent: "center", gap: 6 }}>
                  <label style={{ display: "flex", gap: 7, alignItems: "center" }}>
                    <input
                      type="checkbox"
                      checked={cooldownEnabled}
                      onChange={(e) => setCooldownEnabled(e.target.checked)}
                    />
                    Thermal cooldown gate between configs
                  </label>
                  <label style={{ display: "flex", gap: 7, alignItems: "center" }}>
                    <input
                      type="checkbox"
                      checked={airplaneMode}
                      onChange={(e) => setAirplaneMode(e.target.checked)}
                    />
                    Toggle Airplane Mode during run
                  </label>
                </div>
              </div>
            </div>

            <div className="card">
              <div className="card-title">
                <span>Run Config Presets & Harness Flags</span>
                <span className="badge accent">Mode A (app) + Mode B (native_cli)</span>
              </div>
              <div style={{ display: "flex", flexDirection: "column", gap: 8 }}>
                {configs.map((c, idx) => (
                  <div
                    key={c.id}
                    style={{
                      display: "grid",
                      gridTemplateColumns: "1.3fr 1fr 0.9fr 0.9fr 1fr",
                      gap: 6,
                      alignItems: "center",
                    }}
                  >
                    <span className="mono" style={{ fontSize: 11.5, fontWeight: 600 }}>
                      {c.id}
                    </span>
                    <select
                      aria-label={`Harness mode for ${c.id}`}
                      className="select"
                      value={c.harnessMode}
                      onChange={(e) =>
                        updateConfig(idx, {
                          harnessMode: e.target.value as "app" | "native_cli",
                        })
                      }
                    >
                      <option value="app">harness: app</option>
                      <option value="native_cli">harness: native_cli</option>
                    </select>
                    <select
                      aria-label={`Backend for ${c.id}`}
                      className="select"
                      value={c.backend}
                      onChange={(e) => updateConfig(idx, { backend: e.target.value })}
                    >
                      <option value="cpu">CPU</option>
                      <option value="vulkan">Vulkan</option>
                      <option value="gpu">GPU</option>
                      <option value="npu">NPU</option>
                    </select>
                    <select
                      aria-label={`KV cache for ${c.id}`}
                      className="select"
                      value={c.kvCache}
                      onChange={(e) => updateConfig(idx, { kvCache: e.target.value })}
                    >
                      <option value="f16">KV f16</option>
                      <option value="q8_0">KV q8_0</option>
                      <option value="q4_0">KV q4_0</option>
                    </select>
                    <select
                      aria-label={`Perfetto preset for ${c.id}`}
                      className="select"
                      value={c.perfettoPreset}
                      onChange={(e) => updateConfig(idx, { perfettoPreset: e.target.value })}
                    >
                      <option value="off">Perfetto: off</option>
                      <option value="standard">Perfetto: standard</option>
                      <option value="power_rails">Perfetto: power_rails</option>
                      <option value="native_alloc">Perfetto: native_alloc</option>
                    </select>
                  </div>
                ))}
              </div>
            </div>
          </div>

          <div className="card">
            <div className="card-title">
              <span>Phone × Run-Config Assignment Grid</span>
              <span style={{ fontSize: 12, color: "var(--text-muted)" }}>
                Choose which model (or None) runs for each Phone × Config cell
              </span>
            </div>
            {devices.length === 0 ? (
              <div className="alert warn">
                No phones attached. Enable the <strong>Mock 3-Phone Lab</strong> on the Fleet tab or
                plug in Android devices via ADB.
              </div>
            ) : (
              <div className="table-wrapper">
                <table className="data-table">
                  <thead>
                    <tr>
                      <th scope="col">Phone (RAM / SoC)</th>
                      {configs.map((c) => (
                        <th key={c.id} scope="col">
                          <div className="mono">{c.id}</div>
                          <div style={{ fontSize: 11, fontWeight: 400, color: "var(--text-muted)" }}>
                            {c.harnessMode} · {c.engine} · {c.backend.toUpperCase()} · Perfetto:{" "}
                            {c.perfettoPreset}
                          </div>
                        </th>
                      ))}
                    </tr>
                  </thead>
                  <tbody>
                    {devices.map((dev) => (
                      <tr key={dev.serial}>
                        <th scope="row">
                          <div>{dev.alias || dev.model}</div>
                          <div className="mono" style={{ fontSize: 11, color: "var(--text-muted)" }}>
                            {(dev.total_ram_mb / 1024).toFixed(1)} GB · {dev.soc}
                          </div>
                        </th>
                        {configs.map((c) => {
                          const key = `${dev.serial}::${c.id}`;
                          const val = assignments[key] || "";
                          return (
                            <td key={key}>
                              <select
                                aria-label={`Model for ${dev.alias || dev.serial} ${c.id}`}
                                className="select"
                                value={val}
                                onChange={(e) =>
                                  setAssignments((prev) => ({ ...prev, [key]: e.target.value }))
                                }
                              >
                                <option value="">— Skip cell —</option>
                                {models.map((m) => (
                                  <option key={m.id} value={m.id}>
                                    {m.label} ({(m.bytes / 1024 ** 3).toFixed(1)}G)
                                  </option>
                                ))}
                              </select>
                            </td>
                          );
                        })}
                      </tr>
                    ))}
                  </tbody>
                </table>
              </div>
            )}
          </div>
        </>
      ) : (
        <div className="card">
          <div className="card-title">
            <span>Declarative Experiment Manifest (YAML)</span>
            <button
              type="button"
              className="btn sm"
              onClick={() => {
                setYamlText(buildYamlFromVisual());
                setYamlDirty(false);
              }}
            >
              Regenerate from Visual Grid
            </button>
          </div>
          <textarea
            aria-label="Experiment YAML manifest"
            className="textarea code"
            style={{ minHeight: 420 }}
            value={yamlText}
            onChange={(e) => {
              setYamlText(e.target.value);
              setYamlDirty(true);
            }}
          />
        </div>
      )}
    </div>
  );
}
