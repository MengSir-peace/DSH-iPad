# The sandbox's only public listener: each WebSocket becomes a TCP connection to sshd on loopback.
# FC's gateway checks the traffic token before anything reaches this. Usage: bridge.py <port> <sshd port>
import base64, hashlib, socket, struct, sys, threading
GUID = b'258EAFA5-E914-47DA-95CA-C5AB0DC85B11'
def recv_exact(conn, n):
    return conn.recv(n, socket.MSG_WAITALL)
def to_ws(tcp, ws):
    try:
        while True:
            data = tcp.recv(65536)
            if not data: break
            n = len(data)
            head = bytes([0x82, n]) if n < 126 else bytes([0x82, 126]) + struct.pack('>H', n) if n < 65536 else bytes([0x82, 127]) + struct.pack('>Q', n)
            ws.sendall(head + data)
    finally:
        ws.close()
def serve(ws):
    req = b''
    while b'\r\n\r\n' not in req: req += ws.recv(4096)
    heads = {l.split(b':')[0].strip().lower(): l.split(b':', 1)[1].strip() for l in req.split(b'\r\n')[1:] if b':' in l}
    if heads.get(b'upgrade', b'').lower() != b'websocket':
        ws.sendall(b'HTTP/1.1 200 OK\r\nContent-Length: 2\r\nConnection: close\r\n\r\nok'); ws.close(); return
    accept = base64.b64encode(hashlib.sha1(heads[b'sec-websocket-key'] + GUID).digest())
    ws.sendall(b'HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade\r\nSec-WebSocket-Accept: ' + accept + b'\r\n\r\n')
    tcp = socket.create_connection(('127.0.0.1', int(sys.argv[2])))
    threading.Thread(target=to_ws, args=(tcp, ws), daemon=True).start()
    try:
        while True:
            head = recv_exact(ws, 2)
            if len(head) < 2: break
            op, n = head[0] & 15, head[1] & 127
            if n == 126: n = struct.unpack('>H', recv_exact(ws, 2))[0]
            elif n == 127: n = struct.unpack('>Q', recv_exact(ws, 8))[0]
            mask = recv_exact(ws, 4)
            data = bytes(b ^ mask[i % 4] for i, b in enumerate(recv_exact(ws, n)))
            if op == 8: break
            if op == 9: ws.sendall(bytes([0x8a, len(data)]) + data)
            elif op in (0, 1, 2): tcp.sendall(data)
    finally:
        tcp.close()
server = socket.socket(); server.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
server.bind(('0.0.0.0', int(sys.argv[1]))); server.listen(16)
while True:
    conn, _ = server.accept()
    threading.Thread(target=serve, args=(conn,), daemon=True).start()
