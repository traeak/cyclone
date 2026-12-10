#!/usr/bin/env python3
"""Helpers for check-insert-wrapped.sh: which objects of a wrapped stripe
ATS (or cyclone) must still serve after cyclone wrote into it.

  wrapped.py snapshot BIN SPANS URLS_FILE > SNAP.json
      for each URL, whether cyclone reads it whole, its body's sha256, and
      where its Docs start (span byte offsets), with whether ATS reads each
      as a head or earliest fragment (and so checks dir_agg_valid)
  wrapped.py header BIN SPANS > HEADER.json
      the stripe's geometry and the header of the directory copy in use
  wrapped.py expect SNAP.json BEFORE.json AFTER.json [LOG]
      the URLs that must still hit after the change from BEFORE to AFTER
      (stripe headers), given that ATS then logged LOG (its recovery's
      "recovery clearing offsets" line, if any), one per line
  wrapped.py fetch PORT URLS_FILE > GOT.tsv
      what the proxy on PORT serves from the cache for each URL
  wrapped.py read BIN SPANS URLS_FILE > GOT.tsv
      what cyclone reads for each URL

SPANS is the --span/--seed arguments as one string.

What decides a miss, as ATS decides it:
  - The space written: [old write_pos, new write_pos), around the stripe's
    end if it wrapped. A Doc that starts there was overwritten; its entry
    fails dir_valid (it is behind agg_pos in the other phase), or was
    cleaned at the wrap.
  - A head or earliest fragment from the previous lap within AGG_SIZE
    after agg_pos fails dir_agg_valid.
  - Recovery at the next start clears every entry whose Doc starts in
    [write_pos, recover_pos) (Directory::clear_range), as ATS logs it.
"""

import hashlib
import json
import re
import shlex
import subprocess
import sys
import urllib.request

AGG_SIZE = 4 * 1024 * 1024


def run(argv):
    return subprocess.run(argv, capture_output=True)


def snapshot(bin_dir, spans, urls):
    """What `cyc-doc object --json` and `--body` give for each URL, asked
    of one read-only cyclone-d (the same reports, from one process: a
    cyc-doc per URL loads the directories each time)."""
    import http.client, os, socket, tempfile, time, urllib.parse
    out = {}
    if not urls:
        return out
    # A short path: unix socket paths are limited to 107 bytes.
    sockdir = tempfile.mkdtemp(dir="/tmp")
    sock = os.path.join(sockdir, "s")
    d = subprocess.Popen([f"{bin_dir}/cyclone-d", *shlex.split(spans), "--unix", sock],
                         stdout=subprocess.DEVNULL, stderr=subprocess.PIPE)

    class Conn(http.client.HTTPConnection):
        def connect(self):
            self.sock = socket.socket(socket.AF_UNIX)
            self.sock.connect(sock)

    try:
        for _ in range(200):
            if os.path.exists(sock) or d.poll() is not None:
                break
            time.sleep(0.02)
        if d.poll() is not None:
            sys.exit("cyclone-d did not start: " + d.stderr.read().decode(errors="replace"))
        c = Conn("x", timeout=60)

        def get(path, url):
            c.request("GET", path + "?url=" + urllib.parse.quote(url, safe=""))
            r = c.getresponse()
            return r.status, r.read()

        for url in urls:
            info = {"hit": False, "sha": None, "docs": []}
            _, body = get("/v1/object", url)
            obj = json.loads(body)
            if obj.get("found"):
                info["docs"].append({"at": obj["head_offset"], "agg": True})
                for f in obj.get("fragments") or []:
                    if f.get("in_head") or f.get("offset") is None:
                        continue
                    info["docs"].append({"at": f["offset"], "agg": f["index"] == 0})
            if obj.get("complete"):
                status, data = get("/v1/body", url)
                if status == 200:
                    info["hit"] = True
                    info["sha"] = hashlib.sha256(data).hexdigest()
            out[url] = info
        c.close()
    finally:
        d.terminate()
        d.wait()
        if os.path.exists(sock):
            os.unlink(sock)
        os.rmdir(sockdir)
    return out


def header(bin_dir, spans):
    r = run([f"{bin_dir}/cyc-doc", "stripe", *shlex.split(spans), "--json"])
    s = json.loads(r.stdout)[0]
    h = s["copies"][0 if s["using"] == "a" else 1]["header"]
    return {
        "start": s["content_start"],
        "end": s["offset"] + s["len"],
        "write_pos": h["write_pos"],
        "agg_pos": h["agg_pos"],
        "phase": h["phase"],
        "cycle": h["cycle"],
        "copy": s["copy_" + s["using"]],
    }


def ranges(start, end, lo, hi):
    """[lo, hi) on the ring [start, end): one or two plain ranges."""
    if lo <= hi:
        return [(lo, hi)]
    return [(lo, end), (start, hi)]


def written(before, after):
    """Where the Docs went: from the old write_pos to the new, around the
    end if the stripe wrapped (cyc-insert refuses runs of a whole lap)."""
    lo, hi = before["write_pos"], after["write_pos"]
    if after["cycle"] == before["cycle"] and after["phase"] == before["phase"] and hi >= lo:
        return [(lo, hi)]
    return [(lo, after["end"]), (after["start"], hi)]


def cleared(log, geom):
    """Recovery's clear_range, from its log line: [write_pos, recover_pos)."""
    m = re.search(r"recovery clearing offsets of Stripe .* : \[(\d+), (\d+)\]", log or "")
    if not m:
        return []
    lo, hi = int(m.group(1)), int(m.group(2))
    return ranges(geom["start"], geom["end"], lo, hi)


def inside(at, rs):
    return any(lo <= at < hi for lo, hi in rs)


def expect(snap, before, after, log):
    gone = written(before, after)
    clear = cleared(log, after)
    window = ranges(after["start"], after["end"], after["agg_pos"],
                    min(after["agg_pos"] + AGG_SIZE, after["end"]))
    keep = []
    for url, info in snap.items():
        if not info["hit"]:
            continue
        lost = False
        for d in info["docs"]:
            if inside(d["at"], gone) or inside(d["at"], clear):
                lost = True
            # Only a Doc from the previous lap (ahead of write_pos) can be in
            # the window; this lap's are all behind it.
            elif d["agg"] and inside(d["at"], window):
                lost = True
        if not lost:
            keep.append(url)
    return keep, gone, clear


def fetch(port, urls):
    rows = []
    for url in urls:
        path = "/" + url.split("/", 3)[3]
        req = urllib.request.Request(f"http://127.0.0.1:{port}{path}",
                                     headers={"Host": "origin.test", "Cache-Control": "only-if-cached"})
        try:
            with urllib.request.urlopen(req, timeout=30) as r:
                rows.append((url, r.status, hashlib.sha256(r.read()).hexdigest()))
        except urllib.error.HTTPError as e:
            rows.append((url, e.code, "-"))
        except OSError as e:
            # No answer at all: ATS has died (or closed the connection).
            rows.append((url, "000", "-"))
    return rows


def main():
    cmd = sys.argv[1]
    if cmd == "snapshot":
        urls = open(sys.argv[4]).read().split()
        json.dump(snapshot(sys.argv[2], sys.argv[3], urls), sys.stdout)
    elif cmd == "header":
        json.dump(header(sys.argv[2], sys.argv[3]), sys.stdout)
    elif cmd == "expect":
        snap = json.load(open(sys.argv[2]))
        before = json.load(open(sys.argv[3]))
        after = json.load(open(sys.argv[4]))
        log = open(sys.argv[5]).read() if len(sys.argv) > 5 else ""
        keep, gone, clear = expect(snap, before, after, log)
        lost = sum(1 for i in snap.values() if i["hit"]) - len(keep)
        print(f"# written {gone} cleared {clear} lost {lost}", file=sys.stderr)
        for url in keep:
            print(url, snap[url]["sha"], sep="\t")
    elif cmd == "fetch":
        urls = open(sys.argv[3]).read().split()
        for url, status, sha in fetch(int(sys.argv[2]), urls):
            print(url, status, sha, sep="\t")
    elif cmd == "read":
        urls = open(sys.argv[4]).read().split()
        for url, info in snapshot(sys.argv[2], sys.argv[3], urls).items():
            print(url, 200 if info["hit"] else 504, info["sha"] or "-", sep="\t")
    else:
        sys.exit(f"unknown command {cmd}")


if __name__ == "__main__":
    main()
