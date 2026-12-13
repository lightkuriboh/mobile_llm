import { useId, useMemo, useState } from "react";

export interface SortableColumn<T> {
  key: string;
  label: string;
  numeric?: boolean;
  sortable?: boolean;
  sortValue?: (row: T) => number | string | null | undefined;
  render: (row: T) => React.ReactNode;
}

interface SortableTableProps<T> {
  caption: string;
  rows: T[];
  rowKey: (row: T, index: number) => string;
  columns: SortableColumn<T>[];
  initialSortKey?: string;
  initialSortDir?: "ascending" | "descending";
  onRowClick?: (row: T) => void;
}

const collator = new Intl.Collator(undefined, { numeric: true, sensitivity: "base" });

/**
 * Accessible responsive & sortable table following Modern Web Guidance:
 * - Semantic <table> with <caption>, role="region" + tabindex="0" scroll container
 * - <button type="button" aria-description="Sortable"> inside sortable <th scope="col">
 * - aria-sort placed ONLY on the currently sorted <th>
 * - Single visually-hidden role="status" announcement per sort
 */
export function SortableTable<T>({
  caption,
  rows,
  rowKey,
  columns,
  initialSortKey,
  initialSortDir = "ascending",
  onRowClick,
}: SortableTableProps<T>) {
  const captionId = useId();
  const [sortKey, setSortKey] = useState<string | null>(initialSortKey ?? null);
  const [sortDir, setSortDir] = useState<"ascending" | "descending">(initialSortDir);
  const [announcement, setAnnouncement] = useState("");

  const sortedRows = useMemo(() => {
    if (!sortKey) return rows;
    const col = columns.find((c) => c.key === sortKey);
    if (!col || !col.sortValue) return rows;
    const factor = sortDir === "ascending" ? 1 : -1;
    const extract = col.sortValue;
    const isMissing = (v: number | string | null | undefined) =>
      v === null || v === undefined || (typeof v === "number" && Number.isNaN(v));
    return [...rows].sort((a, b) => {
      const va = extract(a);
      const vb = extract(b);
      const aMiss = isMissing(va);
      const bMiss = isMissing(vb);
      if (aMiss && bMiss) return 0;
      if (aMiss) return 1;
      if (bMiss) return -1;
      if (typeof va === "number" && typeof vb === "number") {
        return factor * (va - vb);
      }
      return factor * collator.compare(String(va), String(vb));
    });
  }, [rows, columns, sortKey, sortDir]);

  const handleSort = (col: SortableColumn<T>) => {
    const nextDir: "ascending" | "descending" =
      sortKey === col.key && sortDir === "ascending" ? "descending" : "ascending";
    setSortKey(col.key);
    setSortDir(nextDir);
    setAnnouncement(`Sorted by ${col.label}, ${nextDir}, ${rows.length} rows`);
  };

  return (
    <div>
      <div className="sr-only" role="status" aria-live="polite">
        {announcement}
      </div>
      <div tabIndex={0} role="region" aria-labelledby={captionId} className="table-wrapper">
        <table className="data-table">
          <caption id={captionId}>{caption}</caption>
          <thead>
            <tr>
              {columns.map((col) => {
                const isSorted = sortKey === col.key;
                const sortable = col.sortable !== false && Boolean(col.sortValue);
                return (
                  <th
                    key={col.key}
                    scope="col"
                    className={col.numeric ? "num" : undefined}
                    aria-sort={isSorted ? sortDir : undefined}
                  >
                    {sortable ? (
                      <button
                        type="button"
                        aria-description="Sortable"
                        onClick={() => handleSort(col)}
                      >
                        <span>{col.label}</span>
                        <span className="sort-arrow" aria-hidden="true" />
                      </button>
                    ) : (
                      col.label
                    )}
                  </th>
                );
              })}
            </tr>
          </thead>
          <tbody>
            {sortedRows.map((row, idx) => (
              <tr
                key={rowKey(row, idx)}
                onClick={onRowClick ? () => onRowClick(row) : undefined}
                onKeyDown={
                  onRowClick
                    ? (e) => {
                        if (e.target !== e.currentTarget) return;
                        if (e.key === "Enter" || e.key === " ") {
                          e.preventDefault();
                          onRowClick(row);
                        }
                      }
                    : undefined
                }
                tabIndex={onRowClick ? 0 : undefined}
                style={onRowClick ? { cursor: "pointer" } : undefined}
              >
                {columns.map((col) => (
                  <td key={col.key} className={col.numeric ? "num" : undefined}>
                    {col.render(row)}
                  </td>
                ))}
              </tr>
            ))}
          </tbody>
        </table>
      </div>
    </div>
  );
}
