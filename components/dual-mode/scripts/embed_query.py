"""
Embed queries with the same model + prefix conventions used in production.

Usage:
    uv run python components/dual-mode/scripts/embed_query.py "client wants pricing on EUR/CAD swap"

    # custom output, smaller Matryoshka prefix
    uv run python components/dual-mode/scripts/embed_query.py -o /tmp/q.txt --dim 512 "..."

    # skip the asymmetric prefix (passage-style)
    uv run python components/dual-mode/scripts/embed_query.py --prefix "passage: " "..."

    # CSV panel: preserve every input column and append `embedding`
    uv run python components/dual-mode/scripts/embed_query.py --input-csv components/dual-mode/tests/queries.csv \
        --text-column query --output-csv /tmp/query-vectors.csv

The output is space-separated floats, one line — readable in q via:
    qv:`real$"F"$" " vs first read0 `:/tmp/qvec.txt
"""

import argparse
import csv
import hashlib
import json
import os
import sys
import tempfile
import time
from pathlib import Path

os.environ.setdefault("HF_HUB_OFFLINE", "1")
os.environ.setdefault("TRANSFORMERS_OFFLINE", "1")
os.environ.setdefault("TRANSFORMERS_NO_ADVISORY_WARNINGS", "1")

ST_MATRYOSHKA_DIMS = (384, 512, 768, 1024, 2048)
DEFAULT_MODEL = os.environ.get("EMBED_MODEL", "sentence-transformers/all-MiniLM-L6-v2")
DEFAULT_PREFIX = os.environ.get("EMBED_QUERY_PREFIX", "")
DEFAULT_DIM = int(os.environ.get("EMBED_DIMS") or 384)


def parse_args() -> argparse.Namespace:
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("query", nargs="?", help="query string to embed (will get the --prefix prepended)")
    ap.add_argument("--query-file", metavar="FILE", help="read the single query text from FILE instead of the argument")
    ap.add_argument("--batch", metavar="FILE",
                    help="embed a whole panel: read one query per non-blank line of FILE and write "
                         "q000.txt, q001.txt, ... into --outdir (model loaded ONCE). Used by the bench "
                         "harness to stage the recall query panel; query vectors are param-independent "
                         "so this is a one-time step reused across every index-param tweak.")
    ap.add_argument("--outdir", default="/tmp/recall-vecs",
                    help="output dir for --batch panel files (default: /tmp/recall-vecs)")
    ap.add_argument("--input-csv", metavar="FILE",
                    help="CSV query panel. Requires --output-csv; every input column is preserved.")
    ap.add_argument("--text-column", default="query",
                    help="query-text column for --input-csv (default: query)")
    ap.add_argument("--output-csv", metavar="FILE",
                    help="CSV written by --input-csv, with the embedding column appended")
    ap.add_argument("--embedding-column", default="embedding",
                    help="embedding column name for --output-csv (default: embedding)")
    ap.add_argument("--batch-size", type=int, default=128,
                    help="queries per model encode batch (default: 128)")
    ap.add_argument("-o", "--output", default="/tmp/qvec.txt", help="single-query output file (default: /tmp/qvec.txt)")
    ap.add_argument("--model", default=DEFAULT_MODEL, help=f"sentence_transformers model (default: {DEFAULT_MODEL})")
    ap.add_argument("--prefix", default=DEFAULT_PREFIX,
                    help="prepended to the query before embedding (default: $EMBED_QUERY_PREFIX or none). "
                         "Asymmetric models (e.g. Nemotron-embed) index with 'passage: ' and query with 'query: '; "
                         "mismatched prefixes give measurably worse retrieval.")
    ap.add_argument("--dim", type=int, default=DEFAULT_DIM, choices=ST_MATRYOSHKA_DIMS,
                    help="Matryoshka truncation dim — must match the index dim ($EMBED_DIMS, default 384)")
    ap.add_argument("--device", default="cpu",
                    help="torch device (default: cpu — older GPUs lack the CUDA kernels in the torch wheel)")
    ap.add_argument("--quiet", action="store_true", help="suppress info output, just write the file")
    return ap.parse_args()


def _fmt(vec) -> str:
    return " ".join(f"{x:.7g}" for x in vec)


def _encode(model, texts: list[str], batch_size: int):
    return model.encode(texts, normalize_embeddings=True, batch_size=batch_size)


def _write_batch_panel(outdir: str, vecs) -> None:
    """Write every new vector before replacing the old staged panel."""
    target = Path(outdir)
    target.mkdir(parents=True, exist_ok=True)
    with tempfile.TemporaryDirectory(prefix="embed-query-", dir=target) as tmp:
        staged = Path(tmp)
        width = max(3, len(str(max(0, len(vecs) - 1))))
        for i, vec in enumerate(vecs):
            (staged / f"q{i:0{width}d}.txt").write_text(_fmt(vec))
        for old in target.glob("q*.txt"):
            old.unlink()
        for vec_file in staged.glob("q*.txt"):
            os.replace(vec_file, target / vec_file.name)


def _read_csv(path: str, text_column: str) -> tuple[list[dict[str, str]], list[str], list[str]]:
    with open(path, newline="") as fh:
        reader = csv.DictReader(fh)
        if not reader.fieldnames:
            raise ValueError(f"CSV has no header: {path}")
        if text_column not in reader.fieldnames:
            raise ValueError(f"column {text_column!r} not in {path}; found: {', '.join(reader.fieldnames)}")
        rows = list(reader)
        fieldnames = list(reader.fieldnames)
    texts = [row[text_column].strip() for row in rows]
    if bad := [str(i + 2) for i, text in enumerate(texts) if not text]:
        raise ValueError(f"blank {text_column!r} value(s) at CSV row(s): {', '.join(bad[:10])}")
    return rows, fieldnames, texts


def _write_csv_panel(path: str, rows: list[dict[str, str]], fieldnames: list[str], embedding_column: str,
                     vecs, args) -> None:
    if embedding_column in fieldnames:
        raise ValueError(f"output embedding column already exists in input: {embedding_column!r}")
    output = Path(path)
    output.parent.mkdir(parents=True, exist_ok=True)
    with tempfile.NamedTemporaryFile("w", newline="", delete=False, dir=output.parent,
                                     prefix=output.name + ".", suffix=".part") as fh:
        tmp = Path(fh.name)
        writer = csv.DictWriter(fh, fieldnames=[*fieldnames, embedding_column])
        writer.writeheader()
        for row, vec in zip(rows, vecs, strict=True):
            writer.writerow({**row, embedding_column: _fmt(vec)})
    os.replace(tmp, output)
    digest = hashlib.sha256(output.read_bytes()).hexdigest()
    manifest = {
        "created": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "input_csv": str(Path(args.input_csv).resolve()),
        "output_csv": str(output.resolve()),
        "text_column": args.text_column,
        "embedding_column": embedding_column,
        "rows": len(rows),
        "model": args.model,
        "prefix": args.prefix,
        "dims": args.dim,
        "normalized": True,
        "input_sha256": hashlib.sha256(Path(args.input_csv).read_bytes()).hexdigest(),
        "sha256": digest,
    }
    output.with_suffix(output.suffix + ".meta.json").write_text(json.dumps(manifest, indent=2) + "\n")


def main() -> int:
    args = parse_args()
    if args.query_file:
        args.query = Path(args.query_file).read_text().strip()
    sources = sum(bool(x) for x in (args.query, args.batch, args.input_csv))
    if sources != 1:
        print("error: provide exactly one query string, --batch FILE, or --input-csv FILE", file=sys.stderr)
        return 2
    if bool(args.input_csv) != bool(args.output_csv):
        print("error: --input-csv and --output-csv must be used together", file=sys.stderr)
        return 2
    if args.batch_size < 1:
        print("error: --batch-size must be positive", file=sys.stderr)
        return 2
    if args.device == "cpu":
        os.environ["CUDA_VISIBLE_DEVICES"] = ""

    from sentence_transformers import SentenceTransformer

    t0 = time.time()
    if not args.quiet:
        print(f"loading {args.model} (dim={args.dim}, device={args.device})", flush=True)
    model = SentenceTransformer(args.model, trust_remote_code=True, truncate_dim=args.dim)

    # Directory panel mode is retained for existing consumers. Stale q*.txt
    # files are removed only after every replacement vector has been staged.
    if args.batch:
        with open(args.batch) as fh:
            queries = [ln.strip() for ln in fh if ln.strip()]
        if not queries:
            print(f"error: no non-blank queries in {args.batch}", file=sys.stderr)
            return 2
        texts = [args.prefix + q for q in queries]
        vecs = _encode(model, texts, args.batch_size)
        _write_batch_panel(args.outdir, vecs)
        if not args.quiet:
            print(f"staged {len(queries)} query vectors (dim={args.dim}) -> "
                  f"{args.outdir}  ({time.time() - t0:.1f}s)")
        return 0

    if args.input_csv:
        try:
            rows, fieldnames, queries = _read_csv(args.input_csv, args.text_column)
            vecs = _encode(model, [args.prefix + q for q in queries], args.batch_size)
            _write_csv_panel(args.output_csv, rows, fieldnames, args.embedding_column, vecs, args)
        except (OSError, ValueError) as exc:
            print(f"error: {exc}", file=sys.stderr)
            return 2
        if not args.quiet:
            print(f"wrote {len(queries)} query vectors (dim={args.dim}) -> {args.output_csv} "
                  f"(+ .meta.json)  ({time.time() - t0:.1f}s)")
        return 0

    text = args.prefix + args.query
    vec = _encode(model, [text], args.batch_size)[0].tolist()

    with open(args.output, "w") as f:
        f.write(_fmt(vec))

    if not args.quiet:
        norm_sq = sum(x * x for x in vec)
        print(f"query  : {args.query!r}")
        print(f"prefix : {args.prefix!r}")
        print(f"dim    : {len(vec)}")
        print(f"norm   : {norm_sq ** 0.5:.6f}")
        print(f"first 8: {vec[:8]}")
        print(f"output : {args.output}  ({time.time() - t0:.1f}s)")
    return 0


if __name__ == "__main__":
    sys.exit(main())
