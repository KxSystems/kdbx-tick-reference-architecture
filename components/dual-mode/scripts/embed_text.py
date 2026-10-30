"""Embed source-neutral text records into vectors and an association map.

Input columns default to sourceID, recordID, content and optional eventTime.
Identifiers remain strings. Each record is embedded independently unless
--group-col is supplied; grouping never crosses sourceID boundaries. Oversize
text is split into chunks; a chunk can map to multiple records in grouped mode.

Writes <output> with vectorID,denseVector,denseModel,tokens,tokenModel and
<output>.map.csv with sourceID,recordID,vectorID. Vector IDs hash the partition,
source, group, chunk text, model and dimension to detect changed inputs on reuse.
--fake supplies deterministic fixtures; it does not measure retrieval quality.
The --fake and --reuse-embeddings paths use only the standard library, so any python3
can run the plumbing without the model stack (numpy, torch, sentence-transformers).
"""

import argparse
import csv
import itertools
import json
import hashlib
import math
import os
import random
import sys
import time
from collections import Counter
from pathlib import Path

os.environ.setdefault("HF_HUB_OFFLINE", "1")
os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")
os.environ.setdefault("TRANSFORMERS_NO_ADVISORY_WARNINGS", "1")
# Set before torch initialises CUDA (inherited by pool workers). Reduces
# fragmentation OOMs when batch sizes vary across windows; overridable in env.
os.environ.setdefault("PYTORCH_CUDA_ALLOC_CONF", "expandable_segments:True")
# Silence the benign "leaked semaphore objects at shutdown" UserWarning the
# multiprocessing resource_tracker emits after the multi-GPU pool exits — the
# semaphores are reclaimed by the OS regardless. Set here so pool/worker child
# processes inherit the filter via PYTHONWARNINGS at their startup.
os.environ.setdefault("PYTHONWARNINGS", "ignore::UserWarning:multiprocessing.resource_tracker")

ST_MATRYOSHKA_DIMS = (384, 512, 768, 1024, 2048)

# How many chunks to embed + write per window. Bounds peak RAM (a window's
# vectors are formatted and flushed before the next) and paces progress logs;
# the actual GPU micro-batch is --embed-batch-size, independent of this.
EMBED_WINDOW = 8192


def log(msg: str) -> None:
    print(f"[{time.strftime('%H:%M:%S')}] {msg}", flush=True)


def _int_env(name: str, default: int) -> int:
    """int(os.environ[name]) with a clear error instead of a traceback on a
    non-numeric value — unlike --embed-batch-size etc., --dim's env fallback
    also feeds a `choices` check, so a bad value must fail at parse time, not
    silently coerce to something wrong."""
    raw = os.environ.get(name)
    if raw is None or raw == "":
        return default
    try:
        return int(raw)
    except ValueError:
        raise SystemExit(f"${name}={raw!r} is not an integer")


def parse_args() -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("--input", help="raw content CSV (one row per message). Required unless --manifest")
    ap.add_argument("--output", help="output CSV path. Required unless --manifest")
    ap.add_argument("--date", help="partition date YYYY.MM.DD. Required unless --manifest")
    ap.add_argument("--manifest", help="TSV of 'date<TAB>input<TAB>output' lines — embed many "
                    "partitions in ONE process (model loaded once). Overrides --input/--date/--output")
    ap.add_argument("--message-col", default="content", help="column with message text (default: content)")
    ap.add_argument("--group-col", dest="conv_col", default=None, help="Optional grouping column; default: one record per group, within each source")
    ap.add_argument("--source-col", default="sourceID", help="Column identifying the source namespace")
    ap.add_argument("--message-id-col", default="recordID", help="column with per-message ID (default: recordID)")
    ap.add_argument("--time-col", default="eventTime", help="column to sort messages within a conversation (default: eventTime)")
    ap.add_argument("--model", default=os.environ.get("EMBED_MODEL", "sentence-transformers/all-MiniLM-L6-v2"),
                    help="sentence_transformers model (default: $EMBED_MODEL or sentence-transformers/all-MiniLM-L6-v2)")
    ap.add_argument("--prefix", default=os.environ.get("EMBED_PASSAGE_PREFIX", ""),
                    help="model passage-side prefix (default: $EMBED_PASSAGE_PREFIX or none)")
    ap.add_argument("--dim", type=int, default=_int_env("EMBED_DIMS", 384), choices=ST_MATRYOSHKA_DIMS,
                    help="Matryoshka truncation dim (default: $EMBED_DIMS or 384)")
    ap.add_argument("--max-tokens", type=int, default=8000,
                    help="split conversations longer than this many tokens (default: 8000)")
    ap.add_argument("--chunk-overlap", type=int, default=200,
                    help="char overlap between split chunks (default: 200)")
    ap.add_argument("--embed-batch-size", type=int,
                    default=int(os.environ.get("EMBED_BATCH_SIZE", "512")),
                    help="CEILING on sequences per GPU micro-batch (default: $EMBED_BATCH_SIZE or 512). "
                         "Effective batch = min(this, --max-batch-tokens // longest seq in the group), "
                         "so this only binds on short-conversation dates")
    ap.add_argument("--max-batch-tokens", type=int,
                    default=int(os.environ.get("EMBED_MAX_BATCH_TOKENS", "262144")),
                    help="token budget per GPU micro-batch (default: $EMBED_MAX_BATCH_TOKENS or 262144). "
                         "This is the real OOM guard: chunks are length-sorted and batched so "
                         "batch*seq_len stays under it. Raise to use more VRAM (e.g. 1000000+ on a 96GB "
                         "Blackwell; ~500000 on a 48GB L40S), lower if you still OOM")
    ap.add_argument("--devices", default=os.environ.get("EMBED_DEVICES", "auto"),
                    help="where to embed: 'auto' ($EMBED_DEVICES or all visible CUDA GPUs, else CPU), "
                         "'cpu', or a comma list like 'cuda:0,cuda:1'. >1 GPU spins up one worker "
                         "process per GPU and shards the data (data-parallel, near-linear scaling)")
    ap.add_argument("--workers-per-gpu", type=int, default=int(os.environ.get("EMBED_WORKERS_PER_GPU", "1")),
                    help="worker processes per GPU (default: $EMBED_WORKERS_PER_GPU or 1). 2 can overlap "
                         "host->device copy with compute for short sequences like content; costs a model "
                         "replica of VRAM each (cheap for a 1B model)")
    ap.add_argument("--dtype", default=os.environ.get("EMBED_DTYPE", "auto"),
                    choices=("auto", "fp32", "fp16", "bf16"),
                    help="model compute dtype (default: $EMBED_DTYPE or 'auto' = bf16 on CUDA, fp32 on "
                         "CPU). bf16 is the safe high-throughput choice on Blackwell/Ada; fp16 also works")
    ap.add_argument("--fake", action="store_true",
                    help="skip the embedder, emit deterministic random vectors (for plumbing tests)")
    ap.add_argument("--reuse-embeddings", action="store_true",
                    help="reuse the existing vectors CSV (no GPU/embedding) and ONLY regenerate "
                         "the map file. Use when the loader/join changed but text+chunking did not. "
                         "Aborts if the current chunking produces a vectorID absent from the cache.")
    return ap.parse_args()


def estimate_tokens(text: str) -> int:
    # Cheap heuristic — avoids loading a tokenizer just to decide whether to split.
    # nemotron's actual tokenizer is SentencePiece; ~4 chars/token is the standard
    # rule of thumb for English. Slightly conservative bias: float-divide by 3.5
    # so we err on the side of splitting one chunk earlier than strictly needed.
    return int(len(text) / 3.5)


def split_long_text(text: str, max_tokens: int, overlap: int) -> list[str]:
    # Lazy import — only needed when something exceeds max_tokens, and we'd
    # rather not force langchain on every run.
    from langchain_text_splitters import RecursiveCharacterTextSplitter
    chunk_chars = int(max_tokens * 3.5)
    splitter = RecursiveCharacterTextSplitter(
        chunk_size=chunk_chars,
        chunk_overlap=overlap,
        separators=["\n\n", "\n", ". ", " ", ""],
    )
    return splitter.split_text(text)


def build_conversation_text(rows: list[dict], msg_col: str) -> tuple[str, list[tuple[int, int]]]:
    """Concatenate messages with double-newlines, return (text, [(start,end) per message])."""
    parts: list[str] = []
    spans: list[tuple[int, int]] = []
    cursor = 0
    sep = "\n\n"
    for i, msg in enumerate(str(r[msg_col]) for r in rows):
        if i > 0:
            cursor += len(sep)
            parts.append(sep)
        start = cursor
        parts.append(msg)
        cursor += len(msg)
        spans.append((start, cursor))
    return "".join(parts), spans


def chunk_message_overlap(spans: list[tuple[int, int]], chunks: list[str], full_text: str) -> list[list[int]]:
    """For each chunk, return the list of message-row indices whose span overlaps the chunk.

    `RecursiveCharacterTextSplitter` returns chunk strings but not their offsets in
    `full_text`; we recover offsets by sequential `find` from a moving cursor.
    """
    chunk_spans: list[tuple[int, int]] = []
    cursor = 0
    for c in chunks:
        start = full_text.find(c, max(0, cursor - len(c)))
        if start < 0:
            start = full_text.find(c)
        if start < 0:
            start = cursor
        end = start + len(c)
        chunk_spans.append((start, end))
        cursor = end
    out: list[list[int]] = []
    for cs, ce in chunk_spans:
        members = [i for i, (ms, me) in enumerate(spans) if not (me <= cs or ms >= ce)]
        out.append(members)
    return out


def resolve_devices(spec: str, workers_per_gpu: int) -> list[str]:
    """Expand --devices into the concrete worker device list.

    'auto' → every visible CUDA GPU (respecting CUDA_VISIBLE_DEVICES), or CPU
    if none. 'cpu' → single CPU worker. Else a comma list like 'cuda:0,cuda:1'.
    Each GPU is repeated `workers_per_gpu` times. A returned list of length > 1
    means run a multi-process data-parallel pool; length 1 means plain encode."""
    import torch
    if spec == "cpu":
        return ["cpu"]
    if spec == "auto":
        n = torch.cuda.device_count()
        base = [f"cuda:{i}" for i in range(n)] if n else ["cpu"]
    else:
        base = [d.strip() for d in spec.split(",") if d.strip()]
    if base == ["cpu"]:
        return base
    return [d for d in base for _ in range(max(1, workers_per_gpu))]


def embed_texts(texts: list[str], model, prefix: str, batch_size: int, pool=None):
    """Embed a batch of chunk texts. Returns the model's (n, dim) array — the caller
    formats rows straight off it, so we never materialise n×dim Python floats.
    With `pool` set, sharding is fanned out across the pool's GPUs via
    encode_multi_process; otherwise it's a single encode on the model's device.
    `batch_size` is the per-GPU micro-batch either way."""
    if not texts:
        return []
    prefixed = [prefix + t for t in texts]
    # ST 5.x unified encode(): pool=None → single-device; pool set → fans the
    # batch across the pool's GPUs (supersedes the deprecated encode_multi_process).
    return model.encode(prefixed, batch_size=batch_size, normalize_embeddings=True, pool=pool)


def tokenize_texts(texts: list[str], tokenizer) -> list[list[int]]:
    """Tokenize each chunk and return raw token IDs. No passage prefix — at
    query time the user's query is tokenized in the same shape (no prefix),
    so storage and query halves match."""
    if not texts:
        return []
    enc = tokenizer(texts, add_special_tokens=False)
    return enc["input_ids"]


def tokens_to_str(token_ids: list[int]) -> str:
    # Sparse representation: collapse the token-ID list to {id: count} pairs,
    # serialized as space-separated "id:count". kdb-x enrich-load.q /
    # batch.q parse this back into a (`long$id)!(`long$count) dict per row.
    if not token_ids:
        return ""
    counts = Counter(token_ids)
    return " ".join(f"{tid}:{c}" for tid, c in counts.items())


def fake_tokens_str(seed: int) -> str:
    """Deterministic synthetic sparse-token cell for --fake mode.
    XORs the dense-vec seed so two seeds don't accidentally produce
    correlated sparse + dense fakes."""
    rng = random.Random(seed ^ 0xACE57)
    n_unique = rng.randint(20, 50)
    ids = [rng.randrange(32000) for _ in range(n_unique)]
    cnts = [rng.randint(1, 5) for _ in range(n_unique)]
    return " ".join(f"{i}:{c}" for i, c in zip(ids, cnts))


def fake_seed_for(*parts: str) -> int:
    """Deterministic 32-bit seed derived from string parts (e.g. date + conv_id).
    Using sha256 instead of Python's built-in hash() because the latter is
    PYTHONHASHSEED-randomised per process — we want the same vector across
    re-runs but different vectors across (date, conv_id) tuples."""
    h = hashlib.sha256("|".join(parts).encode()).hexdigest()
    return int(h[:8], 16)


def fake_embed(n: int, dim: int, seed: int = 0) -> list[list[float]]:
    rng = random.Random(seed)
    # Use standard normal so vectors span the sphere instead of clustering in
    # the positive orthant (which uniform [0,1] would). Cosines between random
    # fakes then concentrate around 0 with std ~ 1/sqrt(dim), like real
    # high-dimensional embeddings. Unit-normalised rows, stdlib only.
    out: list[list[float]] = []
    for _ in range(n):
        vec = [rng.gauss(0.0, 1.0) for _ in range(dim)]
        norm = math.sqrt(sum(v * v for v in vec)) or 1.0
        out.append([v / norm for v in vec])
    return out


def vec_to_str(vec: list[float]) -> str:
    # Space-separated floats — batch.q's .batch.parseVectorCol path reads this
    # back into a nested float list ("F"$" " vs each cell). Keep precision tight
    # enough to round-trip cleanly without exploding file size.
    return " ".join(f"{v:.7g}" for v in vec)


def process_file(in_path: Path, out_path: Path, date: str, args, model, tokenizer, pool=None) -> int:
    """Embed one content CSV into the normalised (vectors, map) CSV pair for `date`.

    Returns the number of (recordID, vectorID) map rows written. Raises
    ValueError on a missing required column so the caller can skip this
    partition without aborting the others. The model/tokenizer are passed in
    (loaded once by the caller) so a multi-partition run never reloads the model.
    """
    out_path.parent.mkdir(parents=True, exist_ok=True)

    log(f"reading {in_path}")
    # Plain csv module (every cell a string, blanks kept) so the --fake plumbing path
    # does not need pandas; the whole partition is held in memory as before.
    with in_path.open(newline="", encoding="utf-8") as f:
        reader = csv.DictReader(f)
        columns = reader.fieldnames or []
        records = [dict(r) for r in reader]
    for col in (args.source_col, args.message_id_col, args.message_col):
        if col not in columns:
            raise ValueError(f"column not in input {in_path}: {col}")

    if args.conv_col is not None and args.conv_col not in columns:
        raise ValueError(f"Grouping column not in input: {args.conv_col}")
    group_col = args.conv_col or args.message_id_col
    for r in records:
        for c in columns:
            if r.get(c) is None:                      # short row: pad like read_csv would
                r[c] = ""
    if any(r[args.source_col] == "" or r[args.message_id_col] == "" for r in records):
        raise ValueError("Source and record identifiers must be nonempty")
    keys = [(r[args.source_col], r[args.message_id_col]) for r in records]
    if len(set(keys)) != len(keys):
        raise ValueError("Duplicate (sourceID, recordID) in input")
    sort_cols = [args.source_col, group_col]
    if args.time_col in columns:
        sort_cols.append(args.time_col)
    records.sort(key=lambda r: tuple(r[c] for c in sort_cols))   # stable, like pandas lexsort

    def group_key(r):
        return (r[args.source_col], r[group_col])
    groups = [(k, list(g)) for k, g in itertools.groupby(records, key=group_key)]
    log(f"{date}: {len(records):,} records across {len(groups):,} groups")

    chunk_count = 0
    split_count = 0
    row_count = 0
    dense_model_tag = f"fake-{args.dim}" if args.fake else args.model
    token_model_tag = "fake-tokenizer" if args.fake else args.model

    # ── Pass 1: build the flat chunk work-list (cheap, CPU-only) ──────────
    # One entry per vectorID/chunk. Splitting + message-overlap is done here so
    # pass 2 can batch the (expensive) embedding across MANY conversations in a
    # single GPU call instead of one call per conversation.
    chunks_meta: list[dict] = []
    for (source_id, conv_id), group in groups:
        text, spans = build_conversation_text(group, args.message_col)
        msg_ids = [r[args.message_id_col] for r in group]
        if estimate_tokens(text) > args.max_tokens:
            chunks = split_long_text(text, args.max_tokens, args.chunk_overlap)
            split_count += 1
        else:
            chunks = [text]
        members_per_chunk = chunk_message_overlap(spans, chunks, text)
        n_conv_chunks = len(chunks)
        for k, member_idxs in enumerate(members_per_chunk):
            chunks_meta.append({
                "vid": "v_" + hashlib.sha256(json.dumps(
                    [date, source_id, str(conv_id), k, chunks[k], args.model, args.dim],
                    ensure_ascii=False).encode()).hexdigest(),
                "text": chunks[k],
                "toks": max(1, estimate_tokens(chunks[k])),
                # Keep one association per record for this chunk.
                "member_ids": list(dict.fromkeys(str(msg_ids[mi]) for mi in member_idxs)),
                "source_id": source_id, "conv_id": conv_id, "k": k, "n_conv_chunks": n_conv_chunks,
            })

    n_chunks = len(chunks_meta)

    # ── Reuse path: regenerate ONLY the map, keep the cached vectors ────────
    # The map derives entirely from pass 1 (chunk membership) — it never needs
    # the model. vectorIDs are deterministic (v_<date>_<conv>_<k>), so as long
    # as chunking is unchanged the fresh map lines up with the cached vectors;
    # we verify that (every current vid must be in the cache) and abort if not.
    if args.reuse_embeddings:
        if not out_path.exists():
            raise ValueError(f"--reuse-embeddings: vectors file not found: {out_path}")
        with out_path.open(newline="") as vf:
            r = csv.reader(vf)
            next(r, None)                                    # header
            cached_vids = {row[0] for row in r if row}
        missing = {c["vid"] for c in chunks_meta} - cached_vids
        if missing:
            raise ValueError(
                f"--reuse-embeddings: {len(missing):,} vectorID(s) from the current "
                f"chunking are absent from {out_path} (e.g. {next(iter(missing))!r}) — "
                f"text/chunking changed since it was embedded; re-run without --reuse-embeddings")
        map_path = out_path.with_suffix(".map" + out_path.suffix)
        map_tmp = map_path.with_suffix(map_path.suffix + ".part")
        row_count = 0
        with map_tmp.open("w", newline="") as mf:
            mw = csv.writer(mf)
            mw.writerow(["sourceID", "recordID", "vectorID"])
            for c in chunks_meta:
                for mid in c["member_ids"]:
                    mw.writerow([c["source_id"], mid, c["vid"]])
                    row_count += 1
        os.replace(map_tmp, map_path)
        log(f"{date}: reused {len(cached_vids):,} cached vectors, "
            f"regenerated {row_count:,} map rows -> {map_path}")
        return row_count

    # Length-sort (longest first) so each window is length-homogeneous: the
    # per-window token budget then picks a safe batch size without wasting it
    # on padding, and any OOM surfaces on the very first (largest) window.
    # NOT in --fake mode — that path must keep input order to stay byte-stable.
    if not args.fake:
        chunks_meta.sort(key=lambda c: c["toks"], reverse=True)
    log(f"{date}: {n_chunks:,} chunks to embed"
        f"{'' if args.fake else f' (<= {args.embed_batch_size} seqs / {args.max_batch_tokens:,} tokens per batch)'}")

    # ── Pass 2: embed + write in windows ──────────────────────────────────
    # Windowing bounds peak RAM (never hold all N vectors at once) and gives
    # progress on large partitions; each real window is ONE batched encode.
    map_path = out_path.with_suffix(".map" + out_path.suffix)
    tmp = out_path.with_suffix(out_path.suffix + ".part")
    map_tmp = map_path.with_suffix(map_path.suffix + ".part")
    with tmp.open("w", newline="") as vf, map_tmp.open("w", newline="") as mf:
        vw = csv.writer(vf)
        mw = csv.writer(mf)
        # vectors file carries the big denseVector/tokens cells ONCE per
        # vectorID; the map file carries only tiny (recordID, vectorID) pairs.
        vw.writerow(["vectorID", "denseVector", "denseModel", "tokens", "tokenModel"])
        mw.writerow(["sourceID", "recordID", "vectorID"])

        window = max(args.embed_batch_size, EMBED_WINDOW)
        for start in range(0, n_chunks, window):
            batch = chunks_meta[start:start + window]
            texts = [c["text"] for c in batch]

            if args.fake:
                # Seed per (date, conv_id): the same conversation reproduces the
                # same vector (idempotent re-runs), distinct (date, conv) tuples
                # get distinct vectors. fake_embed builds the conversation's full
                # (n_conv_chunks, dim) block from one seed; we index chunk k —
                # identical output to the pre-batching code, just recomputed here.
                vecs = []
                token_strs = []
                for c in batch:
                    seed = fake_seed_for(date, str(c["conv_id"]))
                    vecs.append(fake_embed(c["n_conv_chunks"], args.dim, seed=seed)[c["k"]])
                    token_strs.append(fake_tokens_str(seed + c["k"]))
            else:
                # Adaptive batch: cap sequences AND total tokens. The window is
                # length-sorted, so its longest chunk bounds padded batch memory
                # (batch_size * longest * dim). Long conversations -> small batch
                # (no OOM); short ones -> big batch (full GPU). One knob for every
                # date, regardless of how long its conversations run.
                wmax = max(c["toks"] for c in batch)
                bs = max(1, min(args.embed_batch_size, args.max_batch_tokens // wmax))
                vecs = embed_texts(texts, model, args.prefix, bs, pool)
                token_strs = [tokens_to_str(ids) for ids in tokenize_texts(texts, tokenizer)]

            for c, vec, tok_str in zip(batch, vecs, token_strs):
                vw.writerow([c["vid"], vec_to_str(vec), dense_model_tag, tok_str, token_model_tag])
                chunk_count += 1
                for mid in c["member_ids"]:
                    # Preserve the source namespace and opaque record ID.
                    mw.writerow([c["source_id"], mid, c["vid"]])
                    row_count += 1
            if not args.fake and n_chunks > window:
                log(f"{date}: embedded {min(start + window, n_chunks):,}/{n_chunks:,} chunks "
                    f"(batch={bs}, max_seq~{wmax} tok)")

    os.replace(tmp, out_path)
    os.replace(map_tmp, map_path)
    log(f"{date}: wrote {chunk_count:,} vectors + {row_count:,} map rows | "
        f"split-groups={split_count:,} -> {out_path} (+ .map.csv)")
    return row_count


def load_jobs(args) -> list:
    """Resolve the work list to [(date, in_path, out_path), ...].

    --manifest (TSV: date<TAB>input<TAB>output per line; blanks and #comments
    skipped) takes precedence; otherwise the single --input/--date/--output trio.
    """
    jobs = []
    if args.manifest:
        with open(args.manifest) as f:
            for lineno, ln in enumerate(f, 1):
                ln = ln.rstrip("\n")
                if not ln.strip() or ln.lstrip().startswith("#"):
                    continue
                parts = ln.split("\t")
                if len(parts) != 3:
                    raise ValueError(f"{args.manifest}:{lineno}: expected 'date<TAB>input<TAB>output', got {ln!r}")
                d, i, o = (p.strip() for p in parts)
                jobs.append((d, Path(i), Path(o)))
    else:
        missing = [n for n, v in (("--input", args.input), ("--date", args.date), ("--output", args.output)) if not v]
        if missing:
            raise ValueError(f"without --manifest these are required: {', '.join(missing)}")
        jobs.append((args.date, Path(args.input), Path(args.output)))
    return jobs


def main() -> int:
    args = parse_args()

    try:
        jobs = load_jobs(args)
    except ValueError as e:
        log(f"ERROR: {e}")
        return 2
    if not jobs:
        log("no partitions to process")
        return 0

    # Load the model + tokenizer ONCE, up front — then reuse across every job.
    # This is the whole point of the manifest path: a 7-date run pays one model
    # load (tens of seconds + GPU transfer), not seven.
    model = None
    tokenizer = None
    pool = None
    if not (args.fake or args.reuse_embeddings):
        import torch
        devices = resolve_devices(args.devices, args.workers_per_gpu)
        primary = devices[0]                       # workers each load their own copy
        on_cuda = primary.startswith("cuda")
        dtype = args.dtype
        if dtype == "auto":
            dtype = "bf16" if on_cuda else "fp32"

        log(f"loading model {args.model} (dim={args.dim}) on {primary}")
        from sentence_transformers import SentenceTransformer
        model = SentenceTransformer(args.model, trust_remote_code=True,
                                    truncate_dim=args.dim, device=primary)
        # Cast BEFORE starting the pool so every worker replica inherits the
        # dtype. bf16/fp16 ~halve VRAM and boost throughput on tensor cores;
        # fp32 on CPU (reduced-precision matmuls are slow/unsupported there).
        if on_cuda and dtype != "fp32":
            model = model.to(getattr(torch, {"fp16": "float16", "bf16": "bfloat16"}[dtype]))
        log(f"model dtype={dtype}")

        log(f"loading tokenizer for {args.model}")
        from transformers import AutoTokenizer
        tokenizer = AutoTokenizer.from_pretrained(args.model, trust_remote_code=True)

        # >1 device (multiple GPUs, or workers-per-gpu>1) → data-parallel pool.
        if len(devices) > 1:
            log(f"starting {len(devices)}-worker data-parallel pool: {devices}")
            pool = model.start_multi_process_pool(target_devices=devices)

    mode_note = " (reuse-embeddings)" if args.reuse_embeddings else (" (fake)" if args.fake else " with model resident")
    log(f"processing {len(jobs)} partition(s){mode_note}")
    total_rows = 0
    failed = 0
    try:
        for date, in_path, out_path in jobs:
            try:
                total_rows += process_file(in_path, out_path, date, args, model, tokenizer, pool)
            except Exception as e:
                log(f"ERROR: failed partition {date} ({in_path}): {e}")
                failed += 1
    finally:
        if pool is not None:
            model.stop_multi_process_pool(pool)

    ok = len(jobs) - failed
    log(f"done: {total_rows:,} rows across {ok}/{len(jobs)} partition(s)")
    return 1 if failed else 0


if __name__ == "__main__":
    sys.exit(main())
