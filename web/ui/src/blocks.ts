import { createSignal } from "solid-js";
import { api, type Block, type Key, type View } from "./api";

const MAX_CACHED_BLOCKS = 50;

export interface BlockSource {
  /** The row at index and its key, once its block has arrived. Tracks arrivals. */
  rowAt: (index: number) => { cells: Block["rows"][number]; key: Key } | undefined;
  /** Requests the blocks of rows first to end, then one block on each side; cancels requests for blocks no longer near. */
  load: (first: number, end: number) => void;
  /** Drops every block, so that the rows in view are read again. */
  clear: () => void;
  failure: () => string;
  dispose: () => void;
}

/**
 * Blocks of blockSize rows of a big table, each read from the key that starts it,
 * kept in a least-recently-used cache.
 */
export function createBlockSource(table: string, view: View, keys: Key[], blockSize: number): BlockSource {
  // Map order is the order of last use: the first entry is evicted first.
  const cache = new Map<number, Block>();
  const inflight = new Map<number, AbortController>();
  const [arrivals, setArrivals] = createSignal(0);
  const [failure, setFailure] = createSignal("");
  let wanted: number[] = [];

  function remember(block: number, rows: Block) {
    cache.delete(block);
    cache.set(block, rows);
    for (const oldest of cache.keys()) {
      if (cache.size <= MAX_CACHED_BLOCKS) break;
      cache.delete(oldest);
    }
  }

  async function fetchBlock(block: number) {
    const key = keys[block];
    if (!key) return;
    const controller = new AbortController();
    inflight.set(block, controller);
    try {
      remember(block, await api.block(table, key, view, controller.signal));
      setArrivals((count) => count + 1);
    } catch (error) {
      if (!controller.signal.aborted) setFailure(error instanceof Error ? error.message : String(error));
    } finally {
      if (inflight.get(block) === controller) inflight.delete(block);
    }
  }

  function abortAll() {
    for (const controller of inflight.values()) controller.abort();
    inflight.clear();
  }

  function load(first: number, end: number) {
    if (end <= first) return;
    const firstBlock = Math.floor(first / blockSize);
    const lastBlock = Math.floor((end - 1) / blockSize);
    const blocks = Array.from({ length: lastBlock - firstBlock + 1 }, (_, i) => firstBlock + i);
    wanted = [...blocks, firstBlock - 1, lastBlock + 1].filter((block) => block >= 0 && block < keys.length);
    for (const [block, controller] of inflight) {
      if (wanted.includes(block)) continue;
      controller.abort();
      inflight.delete(block);
    }
    for (const block of wanted) {
      const rows = cache.get(block);
      if (rows) remember(block, rows);
      else if (!inflight.has(block)) void fetchBlock(block);
    }
  }

  return {
    rowAt(index) {
      arrivals();
      const block = cache.get(Math.floor(index / blockSize));
      const offset = index % blockSize;
      const cells = block?.rows[offset];
      const key = block?.rowKeys[offset];
      return cells && key ? { cells, key } : undefined;
    },
    load,
    clear() {
      abortAll();
      cache.clear();
      setArrivals((count) => count + 1);
      for (const block of wanted) void fetchBlock(block);
    },
    failure,
    dispose: abortAll,
  };
}
