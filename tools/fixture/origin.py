#!/usr/bin/env python3
"""Origin server for the cache test fixture.

Every body is generated from its path (and Accept-Encoding, for /vary/, or
Accept-Language, for /lang/), so a body read back out of the cache can be
checked against body_for().

  /small/N     a few bytes to ~20 KB, one fragment
  /large/N     3 MB and up, several fragments
  /huge/N      9 MB and up, more fragments than fit in an alternate's
               integral offset table (4)
  /vary/N      Vary: Accept-Encoding, one alternate per encoding asked for
  /lang/N      Vary: Accept-Language, and Content-Language: the first
               language asked for
  /alts/N      Vary: Accept-Language, the first language asked for picking
               the size: s 1500 bytes (under alt_rewrite_max_size), m 6000
               (one fragment, over it), l 3 MB and up (several fragments),
               h 16 MB and up (its fragments span more than ATS's startup
               recovery clears past the write position), e 0 (an empty
               object), anything else 1200
  /rev/N       as /alts/N, with an ETag and an X-Rev field counting the
               origin's responses; a request whose If-None-Match names the
               ETag gets a 304 (with Date, ETag, Cache-Control, Vary and
               X-Rev), which ATS turns into a header-only update; a request
               with X-No-Store gets a 200 with Cache-Control: no-store
               instead, so ATS revalidating an alternate deletes it, and
               one with X-Empty a cacheable 200 with no body, which ATS
               stores in its place
  /query?...   same path, the query makes the key differ

A request with X-Refuse gets a 503 and nothing else: a check asking ATS
for what it has cached sends it, so that ATS cannot fetch an object again
(as with the origin stopped).

/small/, /large/ and /rev/ responses carry an ETag: the first 16 hex digits of
the body's SHA-256, quoted.

usage: origin.py PORT
"""

import hashlib
import itertools
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlsplit


def first_language(selector):
    return selector.split(",")[0].split(";")[0].strip()


def body_len(path, selector=""):
    kind, _, n = path.strip("/").partition("/")
    n = int(n) if n.isdigit() else 0
    if kind in ("alts", "rev"):
        return {"s": 1500, "m": 6000, "l": 3 * 1024 * 1024 + n * 4099, "h": 16 * 1024 * 1024 + n * 4099, "e": 0}.get(first_language(selector), 1200)
    if kind == "small":
        return (n * 1373) % 20000 + 1
    if kind == "large":
        return 3 * 1024 * 1024 + n * 4099
    if kind == "huge":
        return 9 * 1024 * 1024 + n * 4099
    return 1000 + n


def body_for(path_and_query, selector=""):
    """Deterministic body: SHA-256 counter stream seeded by the request."""
    seed = (path_and_query + "|" + selector).encode()
    length = body_len(urlsplit(path_and_query).path, selector)
    out = bytearray()
    counter = 0
    while len(out) < length:
        out += hashlib.sha256(seed + counter.to_bytes(8, "little")).digest()
        counter += 1
    return bytes(out[:length])


# X-Rev values for /rev/: each response a new one.
revisions = itertools.count(1)


class Handler(BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"

    def do_GET(self):
        if self.headers.get("X-Refuse") is not None:
            self.send_response(503)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        vary = self.path.startswith("/vary/")
        lang = self.path.startswith(("/lang/", "/alts/", "/rev/"))
        rev = self.path.startswith("/rev/")
        if vary:
            selector = self.headers.get("Accept-Encoding", "")
        elif lang:
            selector = self.headers.get("Accept-Language", "")
        else:
            selector = ""
        body = body_for(self.path, selector)
        if rev and self.headers.get("X-Empty") is not None:
            body = b""
        etag = '"%s"' % hashlib.sha256(body).hexdigest()[:16]
        no_store = rev and self.headers.get("X-No-Store") is not None
        if rev and not no_store and self.headers.get("If-None-Match") == etag:
            self.send_response(304)
            self.send_header("ETag", etag)
            self.send_header("Cache-Control", "public, max-age=86400")
            self.send_header("Vary", "Accept-Language")
            self.send_header("X-Rev", str(next(revisions)))
            self.end_headers()
            return
        self.send_response(200)
        self.send_header("Content-Type", "application/octet-stream")
        self.send_header("Content-Length", str(len(body)))
        self.send_header("Cache-Control", "no-store" if no_store else "public, max-age=86400")
        self.send_header("Last-Modified", "Mon, 05 Oct 2026 12:00:00 GMT")
        if self.path.startswith(("/small/", "/large/", "/rev/")):
            self.send_header("ETag", etag)
        if rev:
            self.send_header("X-Rev", str(next(revisions)))
        if vary:
            self.send_header("Vary", "Accept-Encoding")
            self.send_header("X-Encoding", selector or "none")
        if lang:
            self.send_header("Vary", "Accept-Language")
            first = selector.split(",")[0].split(";")[0].strip()
            if first:
                self.send_header("Content-Language", first)
        self.end_headers()
        self.wfile.write(body)

    def log_message(self, fmt, *args):
        pass


if __name__ == "__main__":
    ThreadingHTTPServer(("127.0.0.1", int(sys.argv[1])), Handler).serve_forever()
