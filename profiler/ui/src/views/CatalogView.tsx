import { useMemo, useState } from "react";
import { profilerApi } from "../api/client";
import { SortableTable, type SortableColumn } from "../components/SortableTable";
import type { DaemonHealth, DatasetRecord, ModelArtifact } from "../types/profiler";

const SAFE_DATASET_ID_RE = /^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$/;

interface CatalogViewProps {
  models: ModelArtifact[];
  datasets: DatasetRecord[];
  health: DaemonHealth | null;
  onRefresh: () => void;
}

export function CatalogView({ models, datasets, health, onRefresh }: CatalogViewProps) {
  const [dsId, setDsId] = useState("custom_suite");
  const [dsName, setDsName] = useState("Custom Prompt Suite");
  const [jsonl, setJsonl] = useState(
    '{"id":"p1","category":"reasoning","prompt":"Explain speculative decoding in two sentences.","max_output_tokens":96}\n' +
      '{"id":"p2","category":"json","prompt":"Return JSON with key status=ok","json_mode":true,"json_schema":{"type":"object","required":["status"]}}'
  );
  const [statusMsg, setStatusMsg] = useState<string | null>(null);
  const [errMsg, setErrMsg] = useState<string | null>(null);

  const handleUploadDataset = async (e: React.FormEvent) => {
    e.preventDefault();
    setStatusMsg(null);
    setErrMsg(null);
    const cleanId = dsId.trim();
    if (!SAFE_DATASET_ID_RE.test(cleanId)) {
      setErrMsg(
        "Dataset ID must start with a letter or digit and use only letters, digits, '.', '_', or '-' (max 64 chars)."
      );
      return;
    }
    try {
      const rec = await profilerApi.uploadDataset({
        id: cleanId,
        name: dsName.trim(),
        jsonl_content: jsonl,
        validators: ["valid_json_when_requested", "json_schema"],
      });
      setStatusMsg(`Registered dataset '${rec.name}' (${rec.item_count} items · SHA ${rec.sha256.slice(0, 12)})`);
      onRefresh();
    } catch (err) {
      setErrMsg(String(err));
    }
  };

  const modelColumns = useMemo<SortableColumn<ModelArtifact>[]>(
    () => [
      {
        key: "label",
        label: "Model",
        sortValue: (m) => m.label,
        render: (m) => (
          <div>
            <strong>{m.label}</strong>
            <div className="mono" style={{ fontSize: 11, color: "var(--text-muted)" }}>
              {m.id} · SHA {m.sha256 ? m.sha256.slice(0, 12) : "custom"}
            </div>
          </div>
        ),
      },
      {
        key: "engine",
        label: "Engine / Format",
        sortValue: (m) => m.engine,
        render: (m) => (
          <span className="badge mono">
            {m.engine} ({m.format})
          </span>
        ),
      },
      {
        key: "quant",
        label: "Quant",
        sortValue: (m) => m.quant,
        render: (m) => <span className="mono">{m.quant || "—"}</span>,
      },
      {
        key: "bytes",
        label: "Size (GiB)",
        numeric: true,
        sortValue: (m) => m.bytes,
        render: (m) => (m.bytes / 1024 ** 3).toFixed(2),
      },
      {
        key: "caps",
        label: "Capabilities",
        sortable: false,
        render: (m) => (
          <div style={{ display: "flex", gap: 4, flexWrap: "wrap" }}>
            {m.supports_gpu && <span className="badge">GPU</span>}
            {m.supports_npu && <span className="badge purple">NPU</span>}
            {m.supports_mtp && <span className="badge accent">MTP</span>}
            {m.supports_lora && <span className="badge">LoRA</span>}
            {m.embedded_vision && <span className="badge ok">Vision</span>}
          </div>
        ),
      },
    ],
    []
  );

  return (
    <div style={{ display: "flex", flexDirection: "column", gap: 16 }}>
      <div className="page-header" style={{ marginBottom: 0 }}>
        <div>
          <h1>Models & Datasets Registry</h1>
          <p>
            Content-addressed (SHA-256) model catalog aligned with Pocket Chat&apos;s 4 engines plus
            JSONL benchmark datasets and validators.
          </p>
        </div>
      </div>

      <div className="card">
        <SortableTable
          caption={`Registered Model Artifacts (${models.length})`}
          rows={models}
          rowKey={(m) => m.id}
          initialSortKey="bytes"
          columns={modelColumns}
        />
      </div>

      <div className="grid-2">
        <div className="card">
          <div className="card-title">
            <span>Registered Datasets ({datasets.length})</span>
            <span className="badge ok">P0 Deterministic Validators Active</span>
          </div>
          <div style={{ display: "flex", flexDirection: "column", gap: 10 }}>
            {datasets.map((ds) => (
              <div
                key={ds.id}
                style={{
                  border: "1px solid var(--border)",
                  borderRadius: 8,
                  padding: "10px 12px",
                  background: "var(--bg-canvas)",
                }}
              >
                <div style={{ display: "flex", justifyContent: "space-between", gap: 8 }}>
                  <strong>{ds.name}</strong>
                  <span className="badge mono">{ds.item_count} items</span>
                </div>
                <div className="mono" style={{ fontSize: 11, color: "var(--text-muted)", marginTop: 2 }}>
                  id: {ds.id} · SHA {ds.sha256.slice(0, 12)} · categories: {ds.categories.join(", ")}
                </div>
              </div>
            ))}
          </div>
        </div>

        <div className="card">
          <div className="card-title">Import JSONL Dataset</div>
          {statusMsg && <div className="alert ok">{statusMsg}</div>}
          {errMsg && <div className="alert err">{errMsg}</div>}
          <form onSubmit={handleUploadDataset} style={{ display: "flex", flexDirection: "column", gap: 10 }}>
            <div style={{ display: "grid", gridTemplateColumns: "1fr 1fr", gap: 10 }}>
              <div className="field">
                <label htmlFor="ds-id">Dataset ID</label>
                <input
                  id="ds-id"
                  className="input mono"
                  value={dsId}
                  onChange={(e) => setDsId(e.target.value)}
                  pattern="^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$"
                  title="Alphanumeric start, followed by letters, digits, '.', '_', or '-' (max 64 chars)"
                  required
                />
              </div>
              <div className="field">
                <label htmlFor="ds-name">Display Name</label>
                <input
                  id="ds-name"
                  className="input"
                  value={dsName}
                  onChange={(e) => setDsName(e.target.value)}
                  required
                />
              </div>
            </div>
            <div className="field">
              <label htmlFor="ds-jsonl">JSONL Records (1 JSON object per line)</label>
              <textarea
                id="ds-jsonl"
                className="textarea code"
                style={{ minHeight: 130 }}
                value={jsonl}
                onChange={(e) => setJsonl(e.target.value)}
              />
            </div>
            <button type="submit" className="btn primary" style={{ alignSelf: "flex-start" }}>
              Save Dataset Snapshot
            </button>
          </form>
        </div>
      </div>

      {health && health.planned_p1_evaluators.length > 0 && (
        <div className="card">
          <div className="card-title">
            <span>Quality & Accuracy Evaluators Roadmap</span>
            <span className="badge purple">Planned P1 Next Step</span>
          </div>
          <div className="grid-2">
            {health.planned_p1_evaluators.map((ev) => (
              <div
                key={ev.id}
                style={{
                  border: "1px dashed var(--border)",
                  borderRadius: 8,
                  padding: "9px 11px",
                }}
              >
                <div style={{ fontWeight: 600 }}>{ev.name}</div>
                <div style={{ fontSize: 12, color: "var(--text-muted)", marginTop: 2 }}>
                  {ev.description}
                </div>
              </div>
            ))}
          </div>
        </div>
      )}
    </div>
  );
}
