#!/usr/bin/env python3
"""Cases for marshalq.cc: raw requests and responses that ATS parses and
marshals, for checking cyclone's alternate encoder (src/format/marshal.zig).

Each case varies what the encoder must reproduce: field blocks (16 fields
each), duplicate chains, the cooked Cache-Control and Pragma values (and
targeted Cache-Control headers), the URL's derived fields, versions, and the
fragment offset table.
"""

import random


def esc(s: bytes) -> str:
    out = []
    for c in s:
        if c == 0x0D:
            out.append("\\r")
        elif c == 0x0A:
            out.append("\\n")
        elif c in (0x22, 0x5C):
            out.append("\\" + chr(c))
        elif c < 0x20 or c >= 0x7F:
            out.append("\\x%02x" % c)
        else:
            out.append(chr(c))
    return '"' + "".join(out) + '"'


rng = random.Random(0x6D617273)
n = 0


def case(name, req_line="GET http://example.com/a HTTP/1.1", req_fields=(), status_line="HTTP/1.1 200 OK",
         resp_fields=(), frags=(), targeted=(), size=1000):
    global n
    n += 1
    key = "%032x" % rng.getrandbits(128)
    meta = "%d %d %s %d %d %d" % (n % 7 - 1, n % 5 - 1, key, size, 1700000000 + n, 1700000001 + n)
    if frags:
        meta += " " + " ".join(str(f) for f in frags)

    def raw(first, fields):
        text = first.encode("latin-1") + b"\r\n"
        for f in fields:
            text += (f.encode("latin-1") if isinstance(f, str) else f) + b"\r\n"
        return text + b"\r\n"

    print("case %d-%s" % (n, name))
    print("meta " + meta)
    if targeted:
        print("targeted " + " ".join(esc(t.encode()) for t in targeted))
    print("req " + esc(raw(req_line, ("Host: example.com",) + tuple(req_fields))))
    print("resp " + esc(raw(status_line, tuple(resp_fields))))
    print("end")


# Plain objects and field blocks.
case("basic", resp_fields=("Content-Type: text/plain", "Content-Length: 1000"))
case("no-fields")
for count in (15, 16, 17, 32, 33, 50):
    case("fields-%d" % count, resp_fields=["X-F%d: v%d" % (i, i) for i in range(count)],
         req_fields=["X-R%d: r%d" % (i, i) for i in range(count // 2)])

# Duplicate chains, across blocks and in mixed case.
case("dups", resp_fields=("Set-Cookie: a=1", "X-A: 1", "Set-Cookie: b=2", "x-a: 2", "SET-COOKIE: c=3", "X-B: 0"))
case("dups-across-blocks", resp_fields=["Via: v0"] + ["X-F%d: %d" % (i, i) for i in range(20)] + ["via: v1"]
     + ["X-G%d: %d" % (i, i) for i in range(14)] + ["VIA: v2", "X-F3: again"])
case("dups-unknown", resp_fields=("X-Custom: 1", "X-Other: 1", "x-custom: 2", "X-CUSTOM: 3"))
case("dups-request", req_fields=("Accept: a", "Accept-Encoding: gzip", "accept: b", "Cookie: x=1", "Cookie: y=2"))

# Cache-Control, as ATS cooks it (MIMEHdrImpl::recompute_cooked_stuff).
cc_values = [
    "public", "PUBLIC", "Public", "private,no-cache", "Private,No-Cache", "private, no-cache", "private",
    "no-cache", "no-store", "no-transform", "must-revalidate", "proxy-revalidate", "only-if-cached",
    "need-revalidate-once", "max-age=60", "MAX-AGE=60", "max-age=0", "max-age=-5", "max-age=+5",
    "max-age=99999999999", "max-age=-99999999999", "max-age=-", "max-age=", "max-age", "max-age =60",
    "max-age= 60", 'max-age="60"', "max-age=60abc", "max-age=60 ", "max-age=60 x", "max-age=6 0",
    "s-maxage=30", "s-maxage=30, max-age=10", "max-stale", "max-stale=10", "max-stale=", "max-stale=x",
    "min-fresh=5", "min-fresh", "max-age=1, max-age=2", "max-age=1, max-age=x", "max-age=x, max-age=1",
    "no-store;no-cache", "no-cache; max-age=1", 'no-cache="set-cookie"', 'no-cache="a,b", public',
    'foo="x,y", max-age=3', "foo, max-age=1", "foo=bar, private", ", ,public,,", "  public  ",
    "public, max-age=100, s-maxage=200, must-revalidate", "\tno-store\t", 'public,"max-age=3"',
    '"public"', '"', '""', "max-age=1\\, public", "no-cache, public", "public, no-cache",
    "max-age=2147483647", "max-age=2147483648", "max-age=007", "public=1", "public x",
    # Arguments are skipped (#13912); malformed elements keep no-cache,
    # no-store and private (#13913).
    "stale-while-revalidate=60; private", "foo; no-store", "max-age=600; private", "private; max-age=600",
    "private=tok x", "private=", 'ext="a\\"b" x', 'max-age=1; ext="private"', "x; PRIVATE",
    'max-age="private"', "must-revalidate; public", 'private="Set-Cookie", max-age=600', "no-cache=tok",
    'no-cache="a" "b"', "public; no-transform", "s-maxage=5;no-cache=x",
]
for i, v in enumerate(cc_values):
    case("cc-resp-%d" % i, resp_fields=("Cache-Control: " + v,))
for i, v in enumerate(cc_values[::3]):
    case("cc-req-%d" % i, req_fields=("Cache-Control: " + v,))
case("cc-dups", resp_fields=("Cache-Control: max-age=1", "X-A: 1", "cache-control: no-cache", "Cache-Control: s-maxage=9"))
case("cc-dups-public", resp_fields=("Cache-Control: public", "Cache-Control: private"))
case("cc-dups-fastpath", resp_fields=("Cache-Control: private,no-cache", "Cache-Control: max-age=5"))
case("cc-dups-bad", resp_fields=("Cache-Control: max-age=1", "Cache-Control: max-age=bad"))
case("cc-empty", resp_fields=("Cache-Control:",))
case("cc-empty-dup", resp_fields=("Cache-Control:", "Cache-Control: max-age=4"))
case("cc-late", resp_fields=["X-F%d: %d" % (i, i) for i in range(30)] + ["Cache-Control: max-age=77"])

# Pragma.
for i, v in enumerate(["no-cache", "No-Cache", "NO-CACHE", "foo, no-cache", "no-cache=1", "no-cache x",
                       "nocache", "", "no-cache, no-cache", '"no-cache"', "x;no-cache"]):
    case("pragma-%d" % i, resp_fields=("Pragma: " + v,), req_fields=("Pragma: " + v,))
case("pragma-dups", resp_fields=("Pragma: x", "pragma: no-cache"))
case("pragma-and-cc", resp_fields=("Pragma: no-cache", "Cache-Control: max-age=3, public"))

# Targeted Cache-Control (proxy.config.http.cache.targeted_cache_control_headers).
case("targeted", targeted=("CDN-Cache-Control",),
     resp_fields=("Cache-Control: max-age=10", "CDN-Cache-Control: max-age=600, s-maxage=30"))
case("targeted-absent", targeted=("CDN-Cache-Control",), resp_fields=("Cache-Control: max-age=10",))
case("targeted-order", targeted=("Akamai-Cache-Control", "CDN-Cache-Control"),
     resp_fields=("CDN-Cache-Control: max-age=600", "Akamai-Cache-Control: no-store", "Cache-Control: public"))
case("targeted-second", targeted=("Akamai-Cache-Control", "CDN-Cache-Control"),
     resp_fields=("Cache-Control: public", "cdn-cache-control: private,no-cache"))
case("targeted-dups", targeted=("CDN-Cache-Control",),
     resp_fields=("CDN-Cache-Control: max-age=1", "Pragma: no-cache", "CDN-Cache-Control: no-transform"))
case("targeted-public", targeted=("CDN-Cache-Control",), resp_fields=("CDN-Cache-Control: public",))

# URLs: the numeric port, the type, an absolutely empty path.
for i, u in enumerate([
    "http://example.com/a", "http://example.com", "http://example.com/", "http://example.com?q=1",
    "http://example.com#f", "https://example.com/a", "HTTPS://example.com/a", "HTTP://example.com/a",
    "wss://example.com/a", "ws://example.com/a", "ftp://example.com/a", "foo://example.com/a",
    "http://example.com:8080/a", "http://example.com:0/a", "http://example.com:65535/a",
    "http://example.com:65536/a", "http://example.com:99999/a", "http://example.com:/a",
    "http://example.com:080/a", "http://user:pw@example.com:81/a;p=1?q=2#frag", "http://user@example.com/a",
    "http://[::1]:8080/a", "http://[::1]/a", "http://example.com//a", "http://example.com/a;b;c",
    "http://example.com/a?", "http://example.com/a#", "http://example.com/%41%20b?x=%20",
    "/origin/form?x=1", "/", "*", "http+unix://x/a", "https+unix://x/a", "http://@example.com/a",
    "http://u:@example.com/a", "http:///a", "http://example.com/a?#", "http://example.com;p", "/?", "/#x",
    "//example.com/a", "http://EXAMPLE.com/A", "http://example.com:8080", "http://example.com:8080?x",
]):
    method = "OPTIONS" if u == "*" else "GET"
    case("url-%d" % i, req_line="%s %s HTTP/1.1" % (method, u))
case("connect", req_line="CONNECT example.com:443 HTTP/1.1")
case("method-lower", req_line="get http://example.com/a HTTP/1.1")
case("method-custom", req_line="PURGE http://example.com/a HTTP/1.1")
case("http10", req_line="GET http://example.com/a HTTP/1.0", status_line="HTTP/1.0 200 OK")

# Status lines and field values.
case("status-404", status_line="HTTP/1.1 404 Not Found")
case("status-no-reason", status_line="HTTP/1.1 304")
case("status-empty-reason", status_line="HTTP/1.1 204 ")
case("status-long-reason", status_line="HTTP/1.1 200 A rather long reason phrase, with commas")
case("status-999", status_line="HTTP/1.1 999 Odd")
case("values", resp_fields=("X-Empty:", "X-Spaces:    padded   ", "X-Tab:\tv", "X-Comma: a, b,, c",
                            b"X-High: caf\xc3\xa9 \xff", "X-Quote: \"q\\\"x\"", "content-LENGTH: 5"))
case("long-value", resp_fields=("X-Long: " + "x" * 5000, "Set-Cookie: " + "y" * 20000))
case("long-name", resp_fields=("X-" + "N" * 3000 + ": v",))

# Fragment offset tables: integral (up to 4) and external.
for count in (1, 3, 4, 5, 8, 9, 40):
    case("frags-%d" % count, frags=[(i + 1) * 1048504 for i in range(count)], size=(count + 1) * 1048504 + 7)

# Random mixes of the above.
names = ["Cache-Control", "Pragma", "Set-Cookie", "Via", "X-A", "x-a", "Vary", "ETag", "Age", "Expires",
         "Last-Modified", "Content-Type", "cache-control", "PRAGMA", "X-Long-Name-%d"]
values = ["public", "no-cache", "max-age=5", "private, max-age=9", "s-maxage=1", "x", "", "a, b",
          "max-stale", "min-fresh=3", "no-store", '"q,q"', "max-age=bad"]
for i in range(60):
    fields = []
    for _ in range(rng.randrange(0, 40)):
        name = rng.choice(names)
        if "%d" in name:
            name = name % rng.randrange(3)
        fields.append("%s: %s" % (name, rng.choice(values)))
    req = ["%s: %s" % (rng.choice(names[:6]), rng.choice(values)) for _ in range(rng.randrange(0, 6))]
    case("mix-%d" % i, resp_fields=fields, req_fields=req)
