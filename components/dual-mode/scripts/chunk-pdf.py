#!/usr/bin/env python3
"""Chunk a PDF into content rows for the batch loader.

    chunk-pdf.py --input doc.pdf --output content.csv [--max-chars 700] [--min-chars 80]

Writes a CSV with the normalized text contract's columns (minus time/sym, which the loader
supplies): sourceID (the file stem), recordID (p<page>-c<chunk>), eventTime (the file's
modification time, ISO), content, sourceType (pdf), sourceURI, page, chunkType (paragraph),
metadata (JSON with the character count). Paragraphs are split on blank lines and packed into
chunks of at most --max-chars characters (paragraphs longer than that are split at sentence ends);
fragments shorter than --min-chars are merged forward. ~700 chars keeps a chunk inside a 256-token
encoder window.
Requires pypdf.
"""
import argparse
import csv
import datetime as dt
import json
import re
import sys
from pathlib import Path


def paragraphs(text):
    text = text.replace('\r', '')
    text = re.sub(r'[ \t]+', ' ', text)
    text = re.sub(r'(?<![\.\:;])\n(?!\n)', ' ', text)   # unwrap hard-wrapped lines inside a paragraph
    for p in re.split(r'\n\s*\n', text):
        p = p.strip()
        if p:
            yield p


def sentences(p, max_chars):
    """Split a paragraph longer than max_chars at sentence ends so no unit exceeds the limit."""
    if len(p) <= max_chars:
        return [p]
    units = re.split(r'(?<=[\.\!\?])\s+(?=[A-Z0-9(])', p)
    out = []
    for u in units:
        while len(u) > max_chars:          # a run-on sentence: hard split at the last space
            cut = u.rfind(' ', 0, max_chars)
            cut = cut if cut > max_chars // 2 else max_chars
            out.append(u[:cut].strip())
            u = u[cut:].strip()
        if u:
            out.append(u)
    return out


def pack(parts, max_chars, min_chars):
    out, cur = [], ''
    for p in (u for part in parts for u in sentences(part, max_chars)):
        if cur and len(cur) + 1 + len(p) > max_chars:
            out.append(cur)
            cur = p
        else:
            cur = (cur + '\n' + p) if cur else p
    if cur:
        out.append(cur)
    merged = []
    for c in out:
        if merged and len(c) < min_chars:
            merged[-1] = merged[-1] + '\n' + c
        else:
            merged.append(c)
    return merged


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument('--input', required=True)
    ap.add_argument('--output', required=True)
    ap.add_argument('--max-chars', type=int, default=700)
    ap.add_argument('--min-chars', type=int, default=80)
    ap.add_argument('--max-pages', type=int, default=0, help='stop after this many pages (0 = all)')
    a = ap.parse_args()
    try:
        from pypdf import PdfReader
    except ImportError:
        sys.exit('pypdf is not installed: pip install -r components/dual-mode/requirements.txt')
    src = Path(a.input)
    reader = PdfReader(str(src))
    when = dt.datetime.fromtimestamp(src.stat().st_mtime, dt.timezone.utc).strftime('%Y-%m-%dT%H:%M:%S')
    rows = 0
    Path(a.output).parent.mkdir(parents=True, exist_ok=True)
    with open(a.output, 'w', newline='') as fh:
        w = csv.writer(fh)
        w.writerow(['sourceID', 'recordID', 'eventTime', 'content', 'sourceType', 'sourceURI', 'page', 'chunkType', 'metadata'])
        for pno, page in enumerate(reader.pages, start=1):
            if a.max_pages and pno > a.max_pages:
                break
            text = page.extract_text() or ''
            for k, chunk in enumerate(pack(list(paragraphs(text)), a.max_chars, a.min_chars)):
                w.writerow([src.stem, f'p{pno}-c{k}', when, chunk, 'pdf', str(src), pno, 'paragraph', json.dumps({'chars': len(chunk)})])
                rows += 1
    print(f'{a.output}: {rows} chunks from {min(len(reader.pages), a.max_pages or len(reader.pages))} page(s) of {src.name}')


if __name__ == '__main__':
    main()
