// Line diffs for the richer bubble: an ACP agent sends a file's old and new
// text, and the bubble shows the changed lines with a little context. Computed
// here (and tested) so the Mac app only has to draw the lines it is given.

export interface DiffLine {
  /** " " context, "+" added, "-" removed, "@" a hunk header ("@@ … @@" or a gap). */
  op: " " | "+" | "-" | "@";
  text: string;
  /** Line number in the new file (or the old file, for removed lines). */
  n?: number;
}

export interface FileDiff {
  path: string;
  added: number;
  removed: number;
  /** True when the file is new (no old text). */
  created: boolean;
  lines: DiffLine[];
  /** Lines left out to keep the card small. */
  truncated: number;
}

/** Files longer than this are shown as counts only. */
const MAX_LINES = 50_000;
/** The changed middle (after trimming what both share at the ends) is aligned only up to this many cells. */
const MAX_CELLS = 1_000_000;
const MAX_SHOWN = 80;
const MAX_LINE_CHARS = 400;

const split = (t: string) => (t === "" ? [] : t.replace(/\r\n/g, "\n").replace(/\n$/, "").split("\n"));
const clip = (t: string) => visible(t.length > MAX_LINE_CHARS ? t.slice(0, MAX_LINE_CHARS) + "…" : t);

/**
 * Agent text made safe to show: control and invisible format characters (bidi
 * overrides, zero-width spaces, carriage returns, escape codes) become visible
 * ⟨U+202E⟩ marks, so they can't disguise a command or a diff line. Newlines
 * stay when `keepNewlines`.
 */
export function visible(t: string, keepNewlines = false): string {
  return t.replace(/[\p{Cc}\p{Cf}\u2028\u2029]/gu, (ch) =>
    keepNewlines && ch === "\n" ? ch : ch === "\t" ? "  " : `⟨U+${ch.codePointAt(0)!.toString(16).toUpperCase().padStart(4, "0")}⟩`);
}

/** The edit script between two line lists, by longest common subsequence after trimming the shared ends. */
function script(a: string[], b: string[]): DiffLine[] {
  let start = 0;
  while (start < a.length && start < b.length && a[start] === b[start]) start++;
  let endA = a.length, endB = b.length;
  while (endA > start && endB > start && a[endA - 1] === b[endB - 1]) { endA--; endB--; }
  const midA = a.slice(start, endA), midB = b.slice(start, endB);
  const out: DiffLine[] = [];
  for (let i = 0; i < start; i++) out.push({ op: " ", text: a[i]!, n: i + 1 });
  const m = midA.length, n = midB.length;
  if (m * n > MAX_CELLS) {
    // Too large to align: everything in the middle is removed, then added.
    midA.forEach((t, i) => out.push({ op: "-", text: t, n: start + i + 1 }));
    midB.forEach((t, i) => out.push({ op: "+", text: t, n: start + i + 1 }));
  } else {
    const w = n + 1;
    const L = new Uint32Array((m + 1) * w);
    for (let i = m - 1; i >= 0; i--) {
      for (let j = n - 1; j >= 0; j--) {
        L[i * w + j] = midA[i] === midB[j] ? L[(i + 1) * w + j + 1]! + 1 : Math.max(L[(i + 1) * w + j]!, L[i * w + j + 1]!);
      }
    }
    let i = 0, j = 0;
    while (i < m || j < n) {
      if (i < m && j < n && midA[i] === midB[j]) { out.push({ op: " ", text: midA[i]!, n: start + j + 1 }); i++; j++; }
      else if (j < n && (i >= m || L[i * w + j + 1]! >= L[(i + 1) * w + j]!)) { out.push({ op: "+", text: midB[j]!, n: start + j + 1 }); j++; }
      else { out.push({ op: "-", text: midA[i]!, n: start + i + 1 }); i++; }
    }
  }
  for (let k = 0; k < a.length - endA; k++) out.push({ op: " ", text: a[endA + k]!, n: endB + k + 1 });
  return out;
}

/** A diff of one file, with `context` unchanged lines around each change and at most MAX_SHOWN lines in all. */
export function fileDiff(path: string, oldText: string | null | undefined, newText: string, context = 2): FileDiff {
  const a = split(oldText ?? ""), b = split(newText);
  const created = oldText === null || oldText === undefined;
  if (a.length > MAX_LINES || b.length > MAX_LINES) {
    return { path, added: b.length, removed: a.length, created, lines: [{ op: "@", text: `Too large to show (${a.length} → ${b.length} lines)` }], truncated: 0 };
  }
  const all = script(a, b);
  const added = all.filter((l) => l.op === "+").length;
  const removed = all.filter((l) => l.op === "-").length;
  // Keep changes and their context; mark each gap.
  const keep = new Array<boolean>(all.length).fill(false);
  all.forEach((l, i) => {
    if (l.op === " ") return;
    for (let k = Math.max(0, i - context); k <= Math.min(all.length - 1, i + context); k++) keep[k] = true;
  });
  const lines: DiffLine[] = [];
  let gap = false;
  all.forEach((l, i) => {
    if (!keep[i]) { gap = true; return; }
    if (gap || (lines.length === 0 && i > 0)) lines.push({ op: "@", text: l.n ? `line ${l.n}` : "…" });
    gap = false;
    lines.push({ ...l, text: clip(l.text) });
  });
  const shown = lines.slice(0, MAX_SHOWN);
  return { path: visible(path), added, removed, created, lines: shown, truncated: lines.length - shown.length };
}

/** The diff as plain unified-style text, for the plain approval card and notifications. */
export function diffText(d: FileDiff): string {
  const head = `${d.path}${d.created ? " (new file)" : ""}  +${d.added} −${d.removed}`;
  const body = d.lines.map((l) => (l.op === "@" ? `@@ ${l.text}` : `${l.op} ${l.text}`));
  if (d.truncated) body.push(`… ${d.truncated} more lines`);
  return [head, "", ...body].join("\n");
}
