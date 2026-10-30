#!/usr/bin/env python
"""Wire-parity check for the INGEST .rag.* contract.

Replicates how an external RAG adapter (the NVIDIA blueprint's KDB-X vector store) talks to a
KDB-X target over PyKX IPC: a SyncQConnection and positional .rag.* calls with (ids, vecs, docs,
metas). Confirms the listener accepts exactly that marshalling and maps it into the content and
vectors role tables.

Run against a live stack with the doc-ingest component attached:
    components/dual-mode/.venv/bin/python components/doc-ingest/tests/ingest-parity.py \
        --port "$INGEST_PORT" --dims "$EMBED_DIMS"

Needs a Python with pykx (the dual-mode venv has it once `pip install pykx` has run there; the
e2e harness skips this script when none is available). Exits non-zero on any failed assertion.
"""
import argparse
import json
import sys

import pykx as kx


def main() -> int:
    ap = argparse.ArgumentParser()
    ap.add_argument("--host", default="localhost")
    ap.add_argument("--port", type=int, required=True)
    ap.add_argument("--dims", type=int, default=384)
    ap.add_argument("--collection", default="parity_test")
    args = ap.parse_args()

    conn = kx.SyncQConnection(host=args.host, port=args.port)

    pong = conn(".rag.ping", b"")
    assert str(pong) == "pong" or pong.py() == b"pong", f"ping returned {pong!r}"
    print("[PASS] .rag.ping")

    idx = conn(".rag.createCollection", args.collection, args.dims, [], "hnsw", "CS")
    assert str(idx) == "hnsw", f"createCollection returned {idx!r}"
    print("[PASS] .rag.createCollection")

    def one_hot(i: int) -> list:
        return [1.0 if k == i else 0.0 for k in range(args.dims)]

    ids = [880001, 880002]
    vecs = [one_hot(2), one_hot(3)]
    docs = ["parity acme credit exposure", "parity risk limits"]
    metas = [
        {
            "source": json.dumps({"source_id": "pdoc", "source_name": "parity.pdf", "source_type": "text"}),
            "content_metadata": json.dumps({"page_number": 1, "type": "text"}),
        },
        {
            "source": json.dumps({"source_id": "pdoc", "source_name": "parity.pdf", "source_type": "table"}),
            "content_metadata": json.dumps({"page_number": 2, "type": "table"}),
        },
    ]
    n = conn(".rag.insert", args.collection, ids, vecs, docs, metas)
    assert int(n.py()) == 2, f"insert returned {n!r}"
    print("[PASS] .rag.insert (2 rows)")

    hit = conn(".rag.search", args.collection, one_hot(2), 20, [])
    hitd = {str(k): v for k, v in zip(hit.keys().py(), hit.values())}
    ids_back = [i.decode() if isinstance(i, (bytes, bytearray)) else str(i) for i in hitd["ids"].py()]
    docs_back = [d if isinstance(d, str) else bytes(d).decode() for d in hitd["docs"].py()]
    assert "880001" in ids_back, f"search ids missing 880001: {ids_back}"
    assert any("parity acme credit" in d for d in docs_back), f"search docs: {docs_back}"
    print("[PASS] .rag.search (round-trip finds the inserted chunk)")

    print("\nALL PARITY CHECKS PASSED")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except AssertionError as e:
        print(f"[FAIL] {e}", file=sys.stderr)
        sys.exit(1)
