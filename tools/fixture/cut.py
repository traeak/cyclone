"""A PUT to cyclone-d whose body does not arrive whole (check-store.sh,
step 5).

usage: cut.py PORT URL_ENCODED TOTAL SENT MODE [GATE]

Announces a stored response with a body of TOTAL bytes, sends SENT of
them, then by MODE:
  close   closes its side: the body ends early
  stall   waits for the answer: cyclone-d's --body-timeout ends it
  hold    prints "sent" and waits 60 s (to be killed, or to kill cyclone-d)
  expect  sends Expect: 100-continue, then the response head alone
  gate    prints "sent", waits for the file GATE to exist, then sends the
          rest of the body (of byte 'y'), and waits for the answer
Prints the answer's status (or "none") and the seconds it took.
"""
import socket
import sys
import time

port, url, total, sent, mode = int(sys.argv[1]), sys.argv[2], int(sys.argv[3]), int(sys.argv[4]), sys.argv[5]
head = b"HTTP/1.1 200 OK\r\nContent-Length: " + str(total).encode() + b"\r\nCache-Control: max-age=86400\r\n\r\n"
s = socket.create_connection(("127.0.0.1", port))
req = (b"PUT /v1/object?url=" + url.encode() + b" HTTP/1.1\r\nHost: x\r\nContent-Length: "
       + str(len(head) + total).encode() + b"\r\n")
if mode == "expect":
    s.sendall(req + b"Expect: 100-continue\r\n\r\n")
    s.settimeout(10)
    s.recv(100)
    s.sendall(head)
else:
    s.sendall(req + b"\r\n" + head + b"x" * sent)
if mode == "close":
    s.shutdown(socket.SHUT_WR)
if mode == "hold":
    print("sent", flush=True)
    time.sleep(60)
if mode == "gate":
    import os
    print("sent", flush=True)
    while not os.path.exists(sys.argv[6]):
        time.sleep(0.05)
    rest = total - sent
    while rest > 0:
        n = min(rest, 1 << 20)
        s.sendall(b"y" * n)
        rest -= n
t = time.time()
s.settimeout(30)
d = b""
while True:
    try:
        c = s.recv(65536)
    except OSError:
        break
    if not c:
        break
    d += c
    if b"\r\n\r\n" in d and d.split(b"\r\n\r\n", 1)[1].rstrip().endswith(b"}"):
        break
line = d.split(b"\r\n", 1)[0].decode(errors="replace")
print(line.split(" ")[1] if line else "none", round(time.time() - t, 1))
