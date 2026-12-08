#!/usr/bin/env python3
"""Protocol research script: talks to Synology Drive Server over its native protocol (port 6690).

The spike that SprotoKit was ported from; kept to probe the protocol. Based on
https://gist.github.com/m1guelpf/f807fea7d64b461cff455de71d76c9b2

  python3 tools/sproto.py login [host]     # prompts for user/password/OTP, stores the session in the Keychain
  python3 tools/sproto.py find-test        # finds a folder named "test" at the root of each view and lists it
  python3 tools/sproto.py scenarios [name...]  # lifecycle, large, events, conflicts; each in its own sandbox folder
  python3 tools/sproto.py selftest         # codec round-trip check, no network

Writes only inside the developer sandbox: SWIFTOLOGY_TEST_VIEW and SWIFTOLOGY_TEST_FOLDER (default view 4, /test).
Set SPROTO_DEBUG=1 to hex-dump traffic.
"""
import getpass, hashlib, json, os, socket, ssl, struct, subprocess, sys, tempfile, threading, time, unicodedata, uuid

MAGIC = 0x25521814
PROTO_VERSION = 0x46
PORT = 6690
CHUNK = 1 << 20
DEBUG = os.environ.get("SPROTO_DEBUG") == "1"
KEYCHAIN_SERVICE = "swiftology-dev"
# Must match what the installed daemon reports, or auth fails with 0x5001 "client version too low"
CLIENT_VERSION = {"major": 4, "minor": 0, "mini": 3, "build": 17892}
CLIENT_VERSION_STR = "{major}.{minor}.{mini}-{build}".format(**CLIENT_VERSION)

# SCMD bytes (gist 3.3, 2.2)
REQUEST, REQUEST_CONNECT, AUTH, SERVER_INFO, LIST, SSL_2 = 0x01, 0x0E, 0x12, 0x19, 0x1A, 0x16


# ---------------------------------------------------------------- MD4

# Drive file hashes are MD4 (verified: hello -> 866437cb...). hashlib has no MD4 on modern OpenSSL.
# ponytail: pure Python, ~3 MB/s; use a C implementation in the real client
_rl = lambda x, n: ((x << n) | (x >> (32 - n))) & 0xffffffff

class MD4:
    def __init__(self):
        self.h, self.buf, self.n = [0x67452301, 0xefcdab89, 0x98badcfe, 0x10325476], b"", 0

    def _block(self, blk):
        X = struct.unpack("<16I", blk)
        a, b, c, d = self.h
        for k in range(16):
            s = (3, 7, 11, 19)[k % 4]
            a, b, c, d = d, _rl((a + ((b & c) | (~b & d)) + X[k]) & 0xffffffff, s), b, c
        for k in range(16):
            s = (3, 5, 9, 13)[k % 4]; j = (k % 4) * 4 + k // 4
            a, b, c, d = d, _rl((a + ((b & c) | (b & d) | (c & d)) + X[j] + 0x5a827999) & 0xffffffff, s), b, c
        for k in range(16):
            s = (3, 9, 11, 15)[k % 4]; j = (0, 8, 4, 12, 2, 10, 6, 14, 1, 9, 5, 13, 3, 11, 7, 15)[k]
            a, b, c, d = d, _rl((a + (b ^ c ^ d) + X[j] + 0x6ed9eba1) & 0xffffffff, s), b, c
        self.h = [(x + y) & 0xffffffff for x, y in zip(self.h, (a, b, c, d))]

    def update(self, data):
        self.n += len(data)
        data = self.buf + data
        end = len(data) - len(data) % 64
        for i in range(0, end, 64):
            self._block(data[i:i + 64])
        self.buf = data[end:]
        return self

    def hexdigest(self):
        saved = self.h, self.buf, self.n
        tail = self.buf + b"\x80" + b"\x00" * ((55 - len(self.buf)) % 64) + struct.pack("<Q", self.n * 8)
        for i in range(0, len(tail), 64):
            self._block(tail[i:i + 64])
        out = struct.pack("<4I", *self.h).hex()
        self.h, self.buf, self.n = saved
        return out

def md4(data):
    return MD4().update(data).hexdigest()

def md4_file(path):
    h = MD4()
    with open(path, "rb") as f:
        while chunk := f.read(CHUNK):
            h.update(chunk)
    return h.hexdigest()


# ---------------------------------------------------------------- PStream codec

def _key(k):
    # gist 3.2: keys starting with "_" lose the underscore on the wire
    return k[1:] if k.startswith("_") else k

class FileRef(str):
    """A local file sent as PStream binary (0x30), streamed in chunks instead of loaded in RAM."""

def emit(v, out):
    if v is None:
        return out(b"\x00\x00")
    if isinstance(v, bool):
        v = int(v)
    if isinstance(v, int):
        for size, fmt in ((1, ">B"), (2, ">H"), (4, ">I"), (8, ">Q")):
            if v < 1 << (8 * size):
                return out(bytes([0x01, size]) + struct.pack(fmt, v))
        raise ValueError(v)
    if isinstance(v, FileRef):
        size = os.path.getsize(v)
        out(b"\x30" + struct.pack(">Q", size))
        with open(v, "rb") as f:
            while chunk := f.read(CHUNK):
                out(chunk)
        return
    if isinstance(v, str):
        b = v.encode()
        return out(b"\x10" + struct.pack(">H", len(b)) + b)
    if isinstance(v, (bytes, bytearray)):
        return out(b"\x30" + struct.pack(">Q", len(v)) + bytes(v))
    if isinstance(v, list):
        out(b"\x41")
        for x in v:
            emit(x, out)
        return out(b"\x40")
    if isinstance(v, dict):
        out(b"\x42")
        for k, x in v.items():
            emit(_key(k), out)
            emit(x, out)
        return out(b"\x40")
    raise TypeError(type(v))

def encode(v):
    buf = bytearray()
    emit(v, buf.extend)
    return bytes(buf)

class Reader:
    def __init__(self, read, sink=None):
        self.read = read  # read(n) -> exactly n bytes
        self.sink = sink  # directory: binary values are streamed to a temp file there

    def u(self, fmt):
        return struct.unpack(fmt, self.read(struct.calcsize(fmt)))[0]

    def value(self, tag=None, depth=0):
        if depth > 256:
            raise ValueError("nesting too deep")
        tag = self.u(">B") if tag is None else tag
        if tag == 0x00:
            self.read(1)
            return None
        if tag == 0x01:
            size = self.u(">B")
            return int.from_bytes(self.read(size), "big")
        if tag == 0x10:
            return self.read(self.u(">H")).decode("utf-8", "replace")
        if tag == 0x30:
            size = self.u(">Q")
            if not self.sink:
                return self.read(size)
            fd, path = tempfile.mkstemp(dir=self.sink, prefix=".relais-")
            with os.fdopen(fd, "wb") as f:
                while size:
                    chunk = self.read(min(size, CHUNK))
                    f.write(chunk)
                    size -= len(chunk)
            return FileRef(path)
        if tag == 0x41:
            out = []
            while (t := self.u(">B")) != 0x40:
                out.append(self.value(t, depth + 1))
            return out
        if tag in (0x42, 0x43):
            out = {}
            while (t := self.u(">B")) != 0x40:
                k = self.value(t, depth + 1)
                out[k] = self.value(None, depth + 1)
            return out
        raise ValueError(f"unknown PStream tag 0x{tag:02x}")


# ---------------------------------------------------------------- channel

def hexdump(prefix, b):
    if DEBUG:
        for i in range(0, min(len(b), 512), 32):
            print(f"{prefix} {b[i:i+32].hex(' ')}", file=sys.stderr)

class Channel:
    def __init__(self, host):
        self.host = host
        self.sock = socket.create_connection((host, PORT), timeout=60)
        self.buf = bytearray()

    def read(self, n):
        while len(self.buf) < n:
            chunk = self.sock.recv(CHUNK)
            if not chunk:
                raise ConnectionError("server closed the connection")
            hexdump("<<", chunk)
            self.buf += chunk
        out = bytes(self.buf[:n])
        del self.buf[:n]
        return out

    def send(self, cmd, obj):
        pending = bytearray(struct.pack(">IBBH", MAGIC, PROTO_VERSION, cmd, 0))
        def out(b):
            pending.extend(b)
            if len(pending) >= CHUNK:
                hexdump(">>", pending)
                self.sock.sendall(pending)
                pending.clear()
        emit(obj, out)
        hexdump(">>", pending)
        self.sock.sendall(pending)

    def recv(self, sink=None):
        r = Reader(self.read, sink)
        parts = []
        while True:
            # Responses may or may not carry the 8-byte header (gist 5.3); accept both.
            first = self.read(1)
            if first == b"\x25":
                rest = self.read(3)
                if b"\x25" + rest != struct.pack(">I", MAGIC):
                    raise ValueError("bad magic")
                self.read(4)
                first = self.read(1)
            obj = r.value(first[0])
            if isinstance(obj, dict) and obj.get("type") == "keep_alive":
                continue
            parts.append(obj)
            more = isinstance(obj, dict) and (obj.get("@proto") or {}).get("body-continue")
            if not more:
                return parts[0] if len(parts) == 1 else parts

    def call(self, cmd, obj, sink=None):
        self.send(cmd, obj)
        res = self.recv(sink)
        if isinstance(res, dict) and res.get("error"):
            e = res["error"]
            raise RuntimeError(f"server error {e.get('code')} (0x{e.get('code', 0):x}): {e.get('reason')}")
        return res

    def start_tls(self, expected_fp=None):
        self.call(SSL_2, {"_action": "encrypt_channel"})
        # The NAS uses a self-signed cert (your client has ssl_allow_untrust=1).
        # Trust on first use: pin the SHA-256 of the cert seen at login.
        ctx = ssl.SSLContext(ssl.PROTOCOL_TLS_CLIENT)
        ctx.check_hostname = False
        ctx.verify_mode = ssl.CERT_NONE
        self.sock = ctx.wrap_socket(self.sock, server_hostname=self.host)
        fp = hashlib.sha256(self.sock.getpeercert(binary_form=True)).hexdigest()
        if expected_fp and fp != expected_fp:
            raise ssl.SSLError(f"certificate changed: expected {expected_fp}, got {fp}")
        return fp


# ---------------------------------------------------------------- keychain

def keychain_save(data):
    subprocess.run(["security", "add-generic-password", "-U", "-s", KEYCHAIN_SERVICE,
                    "-a", "default", "-w", json.dumps(data)], check=True)

def keychain_load():
    p = subprocess.run(["security", "find-generic-password", "-s", KEYCHAIN_SERVICE,
                        "-a", "default", "-w"], capture_output=True, text=True)
    if p.returncode:
        sys.exit("No saved session. Run: python3 tools/sproto.py login")
    return json.loads(p.stdout)


# ---------------------------------------------------------------- commands

def envelope(action, cfg=None, **fields):
    msg = {
        "@proto": {"type": "header", "date": int(time.time()),
                   "version": {"major": 7, "minor": 0}, "body-continue": False},
        "_action": action,
    }
    if cfg:
        msg["_agent"] = {"platform": "mac", "type": "drive", "device_uuid": cfg["device_uuid"],
                         "restore_id": cfg.get("restore_id", ""), "version": CLIENT_VERSION}
    if cfg and "session" in cfg:
        msg["session"] = cfg["session"]
    msg.update(fields)
    return msg

def login(host):
    user = input(f"Username on {host}: ").strip()
    password = getpass.getpass("Password: ")
    ch = Channel(host)
    fp = ch.start_tls()
    print(f"TLS up. Server certificate SHA-256: {fp}")
    agent = {"device_uuid": str(uuid.uuid4())}
    req = envelope("auth", agent, client="SynologyDriveClient", client_type="drive",
                   client_version=CLIENT_VERSION_STR, dry_run=False, renew_session="",
                   username=user, password=password, otp="")
    try:
        res = ch.call(AUTH, req)
    except RuntimeError as e:
        # gist says 0x100d; DSM 7.4 answers 0x1008 "Requires OTP"
        if "(0x1008)" not in str(e) and "(0x100d)" not in str(e):
            raise
        ch = Channel(host)
        ch.start_tls(fp)
        req["otp"] = input("OTP code: ").strip()
        res = ch.call(AUTH, req)
    cfg = {"host": host, "user": user, "session": res["session"], "server_id": res.get("server_id", ""),
           "cert_sha256": fp, "device_uuid": agent["device_uuid"]}
    info = Channel(host)
    info.start_tls(fp)
    si = info.call(SERVER_INFO, envelope("query_server_info", get_all=True))
    cfg["restore_id"] = si.get("database_restore_id", "")
    keychain_save(cfg)
    print(f"Logged in as {user}. Drive Server {si.get('package_version')} on DSM {si.get('dsm')}.")
    print(f"Session saved in Keychain item '{KEYCHAIN_SERVICE}'.")

def open_session(cfg):
    ch = Channel(cfg["host"])
    ch.start_tls(cfg["cert_sha256"])
    res = ch.call(REQUEST_CONNECT, envelope("connect", cfg, restore_id=cfg["restore_id"],
                                            client_version=CLIENT_VERSION_STR, client_type="drive"))
    if isinstance(res, dict) and res.get("alive") == 0:
        raise ConnectionError("server refused the connection (alive=0)")
    return ch

def list_dir(ch, cfg, view_id, path, dirs_only=False):
    res = ch.call(LIST, envelope("list", cfg, view_id=view_id, path=path, list_dir_only=dirs_only,
                                 merge_local=False,
                                 search_criteria={"limit": 1000, "offset": 0,
                                                  "sort_by": "name", "sort_direction": "asc"}))
    return res.get("node_list", []) if isinstance(res, dict) else []

def find_test():
    cfg = keychain_load()
    ch = open_session(cfg)
    # limit=0 returns an empty list; any positive limit returns the team folders.
    views = ch.call(REQUEST, envelope("list_team_folder", cfg, offset=0, limit=1000,
                                      sort_by="name", sort_direction="asc")).get("view_list", [])
    views.insert(0, {"view_id": 1, "name": "home"})  # My Drive is not a team folder
    hits = []
    for v in views:
        try:
            names = [n["name"] for n in list_dir(ch, cfg, v["view_id"], "/", dirs_only=True)]
        except RuntimeError:
            continue
        if names:
            print(f"{v['name']} (view_id {v['view_id']}): {', '.join(names)}")
        hits += [(v, "/" + n) for n in names if n.lower() == "test"]
    if not hits:
        sys.exit("No folder named 'test' found at the root of any view.")
    for v, path in hits:
        print(f"\nFound: view '{v['name']}' (view_id {v['view_id']}), path {path}")
        for n in list_dir(ch, cfg, v["view_id"], path):
            kind = "d" if n.get("file_type") == "dir" else "-"
            print(f"  {kind} {n.get('file_size', 0):>12}  {n.get('name')}  (file_id {n.get('file_id')}, sync_id {n.get('sync_id')})")

TEST_VIEW = int(os.environ.get("SWIFTOLOGY_TEST_VIEW", "4"))
TEST_DIR = os.environ.get("SWIFTOLOGY_TEST_FOLDER", "/test").rstrip("/")

def guard(view_id, path):
    # The script may only write inside the developer sandbox.
    if view_id != TEST_VIEW or not path.startswith(TEST_DIR + "/") or ".." in path:
        raise PermissionError(f"refusing to write outside {TEST_DIR}: view {view_id} {path}")

class Drive:
    """Sync-client operations on one view, as verified against Drive Server 4.0.3-17892."""

    def __init__(self, cfg, view_id):
        self.cfg, self.view_id = cfg, view_id
        self.ch = open_session(cfg)

    def call(self, action, cmd=REQUEST, sink=None, **fields):
        for attempt in range(4):
            try:
                return self.ch.call(cmd, envelope(action, self.cfg, **fields), sink)
            except RuntimeError as e:
                # 0x8004 "Repeated download request": server throttles identical downloads
                if "(0x8004)" not in str(e) or attempt == 3:
                    raise
            except ConnectionError:
                if attempt == 3:
                    raise
            self.ch = open_session(self.cfg)
            time.sleep(5 * (attempt + 1))

    def cursor(self):
        return self.call("get_max_sync_id", view_id=self.view_id)["max_sync_id"]

    def ls(self, path):
        return list_dir(self.ch, self.cfg, self.view_id, path)

    def node(self, path):
        parent, name = path.rsplit("/", 1)
        name = unicodedata.normalize("NFC", name)  # server stores names NFC
        return next((n for n in self.ls(parent or "/") if n["name"] == name), None)

    def upload(self, path, data, sync_id=0, mtime=None, policy="overwrite_client"):
        # overwrite_client: a stale sync_id is refused with 0x6003 instead of silently
        # overwriting (compare_mtime lets a newer mtime win). Conflict copies are the client's job.
        # data: bytes, or a FileRef (local path) streamed from disk.
        # Resumable upload is NOT used. Findings (4.0.3-17892): resume_get_token returns a token,
        # but a cut upload leaves resume_get_status empty, and a resume_upload carrying part of the
        # file with that part's MD4 is accepted and stored as the WHOLE file (truncated, sync_id
        # bumped). On failure, re-send the whole file.
        guard(self.view_id, path)
        if isinstance(data, FileRef):
            size, digest = os.path.getsize(data), md4_file(data)
        else:
            size, digest = len(data), md4(data)
        return self.call("upload", view_id=self.view_id, path=path, sync_id=sync_id, conflict_policy=policy,
                         is_dir=False, file_type="file", mtime={"mtime": int(mtime or time.time())},
                         file={"size": size, "hash": digest, "data": data, "refer": False,
                               "is_delta": False, "base_size": 0, "real_size": size})

    def mkdir(self, path):
        guard(self.view_id, path)
        return self.call("upload", view_id=self.view_id, path=path, is_dir=True, file_type="dir",
                         conflict_policy="overwrite_client", mtime={"mtime": int(time.time())})

    def rename(self, node, dst_path):
        # Also moves across folders. file_id is kept.
        guard(self.view_id, node["path"])
        guard(self.view_id, dst_path)
        return self.call("rename", view_id=self.view_id, src_path=node["path"], dst_path=dst_path,
                         sync_id=node["sync_id"], max_id=node["max_id"], is_dir=node["file_type"] == "dir")

    def remove(self, node):
        # Recursive for folders; emits a single "remove" event for the folder only.
        guard(self.view_id, node["path"])
        return self.call("remove", view_id=self.view_id, path=node["path"], sync_id=node["sync_id"],
                         max_id=node["max_id"], is_dir=node["file_type"] == "dir")

    def download(self, node, version=None, dest=None):
        # sync_id=0 means "I hold nothing"; omitted, the server answers refer=1 without data.
        # file.offset is ignored: the whole file always comes back.
        # dest: stream to that path (verified against the server MD4), else return bytes.
        extra = {"target_sync_id": version} if version else {}
        sink = os.path.dirname(os.path.abspath(dest)) if dest else None
        res = self.call("download", path="id:" + str(node["file_id"]), file={"offset": 0}, sync_id=0,
                        max_id=node["max_id"], c2_offload=False, force_current_version=False,
                        sink=sink, **extra)
        f = res.get("file") or {}
        data = f.get("data")
        if not dest or data is None:
            return data
        if md4_file(data) != f.get("hash"):
            os.unlink(data)
            raise ValueError("downloaded content does not match server hash")
        os.replace(data, dest)
        return dest

    def versions(self, path):
        return self.call("list_version", 0x1C, view_id=self.view_id, path=path)["items"]

    def events(self, since, path):
        # Compacted to the latest event per file. type: modify | move | remove.
        res = self.call("pull_event", view_id=self.view_id, sync_id=since, path=path, recursive=True,
                        file={"offset": 0}, mtime={"offset": 0}, mac_attribute={"offset": 0},
                        exec_bit={"offset": 0})
        return res.get("event_list", []), res.get("next_sync_id")

    def long_poll(self, since, path, digest, timeout=30):
        # timeout must be >= 30. Wakes on any change in the view, not just under path.
        return self.call("long_poll", timeout=timeout, profile_digest=digest,
                         subscribe=[{"sync_id": since, "path": path, "view_id": self.view_id, "recursive": True}])


# ---------------------------------------------------------------- scenarios
# Each runs in its own folder under /test, asserts what it learned, and removes the folder.

def sc_lifecycle(d, root):
    a = d.upload(root + "/a.txt", b"v1\n")
    b = d.upload(root + "/a.txt", b"v2\n", sync_id=a["sync_id"])
    assert b["file_id"] == a["file_id"] and b["sync_id"] > a["sync_id"], "modify keeps file_id"
    n = d.node(root + "/a.txt")
    assert d.download(n) == b"v2\n"
    e = d.upload(root + "/empty.txt", b"")
    assert e["hash"] == "31d6cfe0d16ae931b73c59d7e0c089c0", "empty file hash is MD4('')"
    name = unicodedata.normalize("NFD", "Schéma été 日本 #1.txt")
    d.upload(root + "/" + name, b"u\n")
    listed = d.node(root + "/" + name)
    assert listed and unicodedata.is_normalized("NFC", listed["name"]), "server stores names as NFC"
    d.mkdir(root + "/sub")
    moved = d.rename(n, root + "/sub/b.txt")
    assert moved["file_id"] == n["file_id"] and moved["path"] == root + "/sub/b.txt"
    d.remove(d.node(root + "/sub"))
    assert d.node(root + "/sub") is None, "remove on a folder is recursive"

def sc_large(d, root):
    data = os.urandom(8 * 1024 * 1024)
    d.upload(root + "/big.bin", data)
    n = d.node(root + "/big.bin")
    assert n["file_hash"] == md4(data)
    assert d.download(n) == data, "8 MB one-shot round trip"

def sc_events(d, root):
    since = d.cursor()
    d.upload(root + "/e.txt", b"e\n")
    d.rename(d.node(root + "/e.txt"), root + "/f.txt")
    d.mkdir(root + "/gone")
    d.upload(root + "/gone/x.txt", b"x\n")
    d.remove(d.node(root + "/gone"))
    evs, nxt = d.events(since, root)
    by_path = {e["path"]: e for e in evs}
    assert nxt > since
    assert by_path[root + "/e.txt"]["type"] == "move"
    assert by_path[root + "/e.txt"]["destination"]["path"] == root + "/f.txt"
    assert by_path[root + "/gone"]["type"] == "remove"
    assert root + "/gone/x.txt" not in by_path, "children of a removed folder get no event"
    first = d.long_poll(d.cursor(), root, "")
    digest = first.get("profile_digest", "")
    assert first.get("profile_changed"), "no digest -> immediate profile_changed"
    res = {}
    def poll():
        res["r"] = Drive(d.cfg, d.view_id).long_poll(d.cursor(), root, digest)
    t = threading.Thread(target=poll)
    t.start()
    time.sleep(3)
    d.upload(root + "/wake.txt", b"w\n")
    t.join(40)
    assert d.view_id in res["r"].get("changes", []), "long_poll reports the changed view"

def sc_conflicts(d, root):
    a = d.upload(root + "/c.txt", b"base\n")
    b = d.upload(root + "/c.txt", b"other device\n", sync_id=a["sync_id"])
    try:
        d.upload(root + "/c.txt", b"stale edit\n", sync_id=a["sync_id"])
        raise AssertionError("stale sync_id was accepted")
    except RuntimeError as e:
        assert "(0x6003)" in str(e), e
    vs = d.versions(root + "/c.txt")
    assert [v["sync_id"] for v in vs][:2] == [b["sync_id"], a["sync_id"]], "versions newest first"
    n = d.node(root + "/c.txt")
    old = d.download(n, version=a["sync_id"])
    assert old == b"base\n"
    # Restore = re-upload the old content on top of the current version.
    r = d.upload(root + "/c.txt", old, sync_id=n["sync_id"])
    assert d.download(d.node(root + "/c.txt")) == b"base\n" and r["sync_id"] > n["sync_id"]

def sc_stream(d, root):
    import resource
    size = 64 * 1024 * 1024
    with tempfile.TemporaryDirectory() as tmp:
        src, dst = os.path.join(tmp, "src.bin"), os.path.join(tmp, "dst.bin")
        with open(src, "wb") as f:
            for _ in range(size // CHUNK):
                f.write(os.urandom(CHUNK))
        rss0 = resource.getrusage(resource.RUSAGE_SELF).ru_maxrss
        d.upload(root + "/stream.bin", FileRef(src))
        d.download(d.node(root + "/stream.bin"), dest=dst)
        grew = (resource.getrusage(resource.RUSAGE_SELF).ru_maxrss - rss0) / 2**20  # bytes on macOS
        assert md4_file(src) == md4_file(dst)
        assert grew < 32, f"peak memory grew {grew:.0f} MB for a 64 MB file"
        print(f"  64 MB streamed, peak memory +{grew:.0f} MB")

SCENARIOS = {"lifecycle": sc_lifecycle, "stream": sc_stream, "large": sc_large, "events": sc_events, "conflicts": sc_conflicts}

def run_scenarios(names):
    cfg = keychain_load()
    failed = 0
    for name in names or SCENARIOS:
        d = Drive(cfg, TEST_VIEW)
        root = f"{TEST_DIR}/relais-{name}-{int(time.time())}"
        t = time.time()
        try:
            d.mkdir(root)
            SCENARIOS[name](d, root)
            print(f"PASS {name} ({time.time() - t:.1f}s)")
        except Exception as e:
            failed += 1
            print(f"FAIL {name}: {type(e).__name__}: {e}")
        finally:
            leftover = Drive(cfg, TEST_VIEW).node(root)
            if leftover:
                Drive(cfg, TEST_VIEW).remove(leftover)
    sys.exit(1 if failed else 0)

def selftest():
    sample = {"_action": "list", "view_id": 1, "big": 1 << 40, "ok": True, "none": None,
              "name": "Schéma", "arr": [1, "a", {"x": 2}], "blob": b"\x00\x01"}
    wire = encode(sample)
    assert wire[:1] == b"\x42" and b"\x10\x00\x06action" in wire
    i = 0
    def read(n):
        nonlocal i
        i += n
        return wire[i - n:i]
    back = Reader(read).value()
    expected = dict(sample, action="list", ok=1)
    del expected["_action"]
    assert back == expected, back
    assert encode(300) == b"\x01\x02\x01\x2c"
    assert md4(b"abc") == "a448017aaf21d8525fc10ae87aa6729d"
    assert md4(b"hello") == "866437cb7a794bce2b727acc0362ee27"
    blob = os.urandom(200_001)
    h = MD4()
    for i in range(0, len(blob), 777):
        h.update(blob[i:i + 777])
    assert h.hexdigest() == md4(blob), "incremental MD4 matches one-shot"
    print("selftest ok")

if __name__ == "__main__":
    cmd = sys.argv[1] if len(sys.argv) > 1 else ""
    if cmd == "login":
        login(sys.argv[2] if len(sys.argv) > 2 else "192.0.2.10")
    elif cmd == "find-test":
        find_test()
    elif cmd == "scenarios":
        run_scenarios(sys.argv[2:])
    elif cmd == "selftest":
        selftest()
    else:
        print(__doc__)
