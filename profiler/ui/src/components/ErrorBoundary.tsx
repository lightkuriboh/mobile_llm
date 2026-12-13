import { Component, type ErrorInfo, type ReactNode } from "react";

interface ErrorBoundaryProps {
  children: ReactNode;
}

interface ErrorBoundaryState {
  error: Error | null;
}

export class ErrorBoundary extends Component<ErrorBoundaryProps, ErrorBoundaryState> {
  state: ErrorBoundaryState = { error: null };

  static getDerivedStateFromError(error: Error): ErrorBoundaryState {
    return { error };
  }

  componentDidCatch(error: Error, info: ErrorInfo) {
    console.error("Pocket Profiler UI error:", error, info.componentStack);
  }

  render() {
    if (this.state.error) {
      return (
        <div style={{ padding: 24, maxWidth: 680, margin: "40px auto" }}>
          <div className="card">
            <h1 style={{ margin: "0 0 8px", fontSize: 18 }}>
              Something went wrong in Pocket Profiler
            </h1>
            <p style={{ color: "var(--text-muted)", fontSize: 13 }}>
              An unexpected UI error occurred. You can reset this view without losing recorded
              SQLite runs or traces.
            </p>
            <pre
              className="mono"
              style={{
                background: "var(--bg-canvas)",
                border: "1px solid var(--border)",
                borderRadius: 6,
                padding: 12,
                fontSize: 12,
                overflowX: "auto",
              }}
            >
              {this.state.error.message || String(this.state.error)}
            </pre>
            <div className="actions-row" style={{ marginTop: 12 }}>
              <button
                type="button"
                className="btn primary"
                onClick={() => this.setState({ error: null })}
              >
                Try Again
              </button>
              <button
                type="button"
                className="btn"
                onClick={() => window.location.reload()}
              >
                Reload Workbench
              </button>
            </div>
          </div>
        </div>
      );
    }
    return this.props.children;
  }
}
