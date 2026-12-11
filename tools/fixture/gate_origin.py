"""The origin for check 26 (check-rww.sh): bodies held at a gate.

usage: gate_origin.py PORT DIR

GET /rww/NAME?len=L&sent=S[&end=close][&ma1=N]: a 200 with Content-Length L
and a body of byte(i*7 % 251) at i; S bytes are sent, then it waits for the
file DIR/NAME.gate, then sends the rest (or closes, with end=close). The
response is fresh for a day, or for N seconds when it is the first for NAME
(so that the next request for it replaces it). Every request is appended
to DIR/requests as "NAME RANGE".
"""
import http.server, os, socketserver, sys, time, urllib.parse

port, d = int(sys.argv[1]), sys.argv[2]

def body(a, b):
    return bytes((i * 7) % 251 for i in range(a, b))

class H(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.1"
    def log_message(self, *a): pass
    def do_GET(self):
        u = urllib.parse.urlsplit(self.path)
        q = dict(urllib.parse.parse_qsl(u.query))
        name = u.path.rsplit("/", 1)[1]
        log = os.path.join(d, "requests")
        first = not os.path.exists(log) or not any(l.split(" ")[0] == name for l in open(log))
        with open(log, "a") as f:
            f.write(f"{name} {self.headers.get('Range', '-')}\n")
        n, s = int(q.get("len", 3000000)), int(q.get("sent", 0))
        self.send_response(200)
        self.send_header("Content-Length", str(n))
        ma = q["ma1"] if first and "ma1" in q else "86400"
        self.send_header("Cache-Control", "max-age=" + ma)
        self.end_headers()
        step = 65536
        for a in range(0, s, step):
            self.wfile.write(body(a, min(s, a + step)))
        self.wfile.flush()
        g = os.path.join(d, name + ".gate")
        while not os.path.exists(g):
            time.sleep(0.02)
        if q.get("end") == "close":
            self.connection.shutdown(2)
            return
        for a in range(s, n, step):
            self.wfile.write(body(a, min(n, a + step)))

class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
    daemon_threads = True
    allow_reuse_address = True

S(("127.0.0.1", port), H).serve_forever()
