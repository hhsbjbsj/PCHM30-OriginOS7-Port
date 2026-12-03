#!/usr/bin/env python3
"""
Fast HTTP-Range extractor for vivo/iQOO Android 17 full OTA ZIPs where payload.bin is STORED.
Uses persistent HTTP/HTTPS keep-alive connections across vivo's official CDN mirror pool
(sysuptxdl / sysupwsdl / sysupwrdl) with automatic failover and per-host concurrency caps.
Supports both standard AOSP field 2 operations and vivo vendor-extension field 8 operations,
including op_type 0 (REPLACE), 1 (REPLACE_BZ), 6 (ZERO), 8 (REPLACE_XZ), 14 (REPLACE_ZSTD).
"""
import bz2, concurrent.futures, http.client, lzma, os, ssl, struct, sys, threading, time
from pathlib import Path
from urllib.parse import urlparse
import zstandard as zstd

VIVO_MIRROR_HOSTS = (
    "sysuptxdl.vivo.com.cn",
    "sysupwsdl.vivo.com.cn",
    "sysupwrdl.vivo.com.cn",
)

_tls_ctx = ssl.create_default_context()
_thread_local = threading.local()

class MirrorPool:
    def __init__(self, primary_url, per_host_cap=16):
        u = urlparse(primary_url)
        self.path = u.path + (f"?{u.query}" if u.query else "")
        self.mirrors = []
        candidates = []
        if u.hostname and u.hostname.endswith(".vivo.com.cn"):
            # Try HTTP first (zero TLS overhead, identical signed CDN path), fallback to HTTPS
            for h in [u.hostname, *[m for m in VIVO_MIRROR_HOSTS if m != u.hostname]]:
                candidates.append(("http", h, 80))
            candidates.append((u.scheme, u.hostname, u.port or (443 if u.scheme == "https" else 80)))
        else:
            candidates.append((u.scheme, u.hostname, u.port or (443 if u.scheme == "https" else 80)))

        seen_hosts = set()
        for scheme, host, port in candidates:
            if host in seen_hosts:
                continue
            if self._probe(scheme, host, port):
                seen_hosts.add(host)
                self.mirrors.append((scheme, host, port, threading.Semaphore(per_host_cap)))
                print(f"  [CDN] Verified mirror: {scheme}://{host}", flush=True)
        if not self.mirrors:
            self.mirrors.append((u.scheme, u.hostname, u.port or (443 if u.scheme == "https" else 80), threading.Semaphore(per_host_cap)))
        self._rr = 0
        self._rr_lock = threading.Lock()

    def _make_conn(self, scheme, host, port, timeout=45):
        if scheme == "https":
            return http.client.HTTPSConnection(host, port, timeout=timeout, context=_tls_ctx)
        return http.client.HTTPConnection(host, port, timeout=timeout)

    def _probe(self, scheme, host, port):
        try:
            c = self._make_conn(scheme, host, port, timeout=8)
            c.request("GET", self.path, headers={"Range": "bytes=0-63", "User-Agent": "Mozilla/5.0"})
            r = c.getresponse()
            data = r.read()
            c.close()
            return r.status in (200, 206) and len(data) == 64
        except Exception:
            return False

    def _get_conn(self, scheme, host, port):
        conns = getattr(_thread_local, "conns", None)
        if conns is None:
            conns = {}
            _thread_local.conns = conns
        key = (scheme, host, port)
        c = conns.get(key)
        if c is None:
            c = self._make_conn(scheme, host, port, timeout=45)
            conns[key] = c
        return c

    def _drop_conn(self, scheme, host, port):
        conns = getattr(_thread_local, "conns", None)
        if conns:
            c = conns.pop((scheme, host, port), None)
            if c:
                try:
                    c.close()
                except Exception:
                    pass

    def get_total_size(self):
        scheme, host, port, sem = self.mirrors[0]
        with sem:
            c = self._make_conn(scheme, host, port, timeout=30)
            c.request("GET", self.path, headers={"Range": "bytes=0-63", "User-Agent": "Mozilla/5.0"})
            r = c.getresponse()
            cr = r.getheader("Content-Range", "")
            r.read()
            c.close()
            return int(cr.split("/")[-1])

    def fetch_range(self, start, end, retries=12):
        expected = end - start + 1
        with self._rr_lock:
            base_idx = self._rr
            self._rr += 1
        n = len(self.mirrors)
        last_err = None
        for attempt in range(retries):
            scheme, host, port, sem = self.mirrors[(base_idx + attempt) % n]
            try:
                with sem:
                    c = self._get_conn(scheme, host, port)
                    c.request(
                        "GET",
                        self.path,
                        headers={
                            "Range": f"bytes={start}-{end}",
                            "User-Agent": "Mozilla/5.0 (Linux; Android 17)",
                            "Connection": "keep-alive",
                        },
                    )
                    r = c.getresponse()
                    if r.status not in (200, 206):
                        status = r.status
                        r.read()
                        self._drop_conn(scheme, host, port)
                        raise RuntimeError(f"HTTP {status} from {host}")
                    chunks = []
                    got = 0
                    while got < expected:
                        buf = r.read(min(1048576, expected - got))
                        if not buf:
                            break
                        chunks.append(buf)
                        got += len(buf)
                    if got == expected:
                        return b"".join(chunks)
                    self._drop_conn(scheme, host, port)
                    raise RuntimeError(f"Short read {got}/{expected} from {host}")
            except Exception as e:
                last_err = e
                self._drop_conn(scheme, host, port)
                time.sleep(min(8.0, 0.5 * (attempt + 1)))
        raise RuntimeError(f"Range {start}-{end} failed after {retries} retries: {last_err}")

def read_varint(buf, i):
    res, shift = 0, 0
    while True:
        b = buf[i]; i += 1
        res |= (b & 0x7F) << shift
        if not (b & 0x80):
            return res, i
        shift += 7

def iter_fields(buf):
    i = 0
    n = len(buf)
    while i < n:
        tag, i = read_varint(buf, i)
        fnum, wtype = tag >> 3, tag & 7
        if wtype == 0:
            val, i = read_varint(buf, i)
        elif wtype == 2:
            ln, i = read_varint(buf, i)
            val = buf[i:i + ln]; i += ln
        elif wtype == 1:
            val = buf[i:i + 8]; i += 8
        elif wtype == 5:
            val = buf[i:i + 4]; i += 4
        else:
            raise ValueError(f"Unsupported protobuf wire type {wtype}")
        yield fnum, wtype, val

def parse_zip_entries(pool):
    total = pool.get_total_size()
    tail = pool.fetch_range(max(0, total - 65536), total - 1)
    eocd = tail.rfind(b"PK\x05\x06")
    assert eocd != -1, "ZIP EOCD not found"
    loc = tail.rfind(b"PK\x06\x07", 0, eocd)
    if loc != -1:
        z64_off = struct.unpack_from("<Q", tail, loc + 8)[0]
        z64 = pool.fetch_range(z64_off, z64_off + 55)
        assert z64[:4] == b"PK\x06\x06"
        cd_size, cd_off = struct.unpack_from("<QQ", z64, 40)
    else:
        cd_size, cd_off = struct.unpack_from("<II", tail, eocd + 12)
    cd = pool.fetch_range(cd_off, cd_off + cd_size - 1)
    entries = {}
    pos = 0
    while pos < len(cd):
        assert cd[pos:pos + 4] == b"PK\x01\x02"
        comp_method = struct.unpack_from("<H", cd, pos + 10)[0]
        comp_sz, uncomp_sz = struct.unpack_from("<II", cd, pos + 20)
        fn_len, ex_len, cm_len = struct.unpack_from("<HHH", cd, pos + 28)
        lh_off = struct.unpack_from("<I", cd, pos + 42)[0]
        fn = cd[pos + 46:pos + 46 + fn_len].decode("utf-8", "replace")
        extra = cd[pos + 46 + fn_len:pos + 46 + fn_len + ex_len]
        ep = 0
        while ep + 4 <= len(extra):
            eid, esz = struct.unpack_from("<HH", extra, ep)
            if eid == 0x0001:
                ed = extra[ep + 4:ep + 4 + esz]
                o = 0
                if uncomp_sz == 0xFFFFFFFF:
                    uncomp_sz = struct.unpack_from("<Q", ed, o)[0]; o += 8
                if comp_sz == 0xFFFFFFFF:
                    comp_sz = struct.unpack_from("<Q", ed, o)[0]; o += 8
                if lh_off == 0xFFFFFFFF:
                    lh_off = struct.unpack_from("<Q", ed, o)[0]; o += 8
            ep += 4 + esz
        entries[fn] = (lh_off, comp_sz, uncomp_sz, comp_method)
        pos += 46 + fn_len + ex_len + cm_len
    return total, entries

def get_entry_data_offset(pool, lh_off):
    lh = pool.fetch_range(lh_off, lh_off + 255)
    assert lh[:4] == b"PK\x03\x04"
    fn_len, ex_len = struct.unpack_from("<HH", lh, 26)
    return lh_off + 30 + fn_len + ex_len

def parse_manifest(pool, p_start):
    ph = pool.fetch_range(p_start, p_start + 23)
    assert ph[:4] == b"CrAU", f"Bad CrAU magic: {ph[:4]!r}"
    ver, manifest_len, meta_sig_len = struct.unpack_from(">QQI", ph, 4)
    manifest_bytes = pool.fetch_range(p_start + 24, p_start + 24 + manifest_len - 1)
    data_blob_start = p_start + 24 + manifest_len + meta_sig_len

    block_size = 4096
    partitions = {}
    for fnum, wtype, val in iter_fields(manifest_bytes):
        if fnum == 3 and wtype == 0:
            block_size = val
        elif fnum == 13 and wtype == 2:
            pname, new_sz, ops = "", 0, []
            for pf, pw, pv in iter_fields(val):
                if pf == 1 and pw == 2:
                    pname = pv.decode("utf-8", "replace")
                elif pf == 7 and pw == 2:
                    for ifn, iw, iv in iter_fields(pv):
                        if ifn == 1 and iw == 0:
                            new_sz = iv
                elif pf in (2, 8) and pw == 2:
                    op_type, data_off, data_len, dst_exts = 0, 0, 0, []
                    for of, ow, ov in iter_fields(pv):
                        if of == 1 and ow == 0:
                            op_type = ov
                        elif of == 2 and ow == 0:
                            data_off = ov
                        elif of == 3 and ow == 0:
                            data_len = ov
                        elif of == 6 and ow == 2:
                            sb, nb = 0, 0
                            for ef, ew, ev in iter_fields(ov):
                                if ef == 1 and ew == 0: sb = ev
                                elif ef == 2 and ew == 0: nb = ev
                            dst_exts.append((sb, nb))
                    ops.append((op_type, data_off, data_len, dst_exts))
            partitions[pname] = (new_sz, ops)
    return block_size, data_blob_start, partitions

def decompress_op(op_type, raw):
    if op_type == 0:      # REPLACE
        return raw
    elif op_type == 1:    # REPLACE_BZ
        return bz2.decompress(raw)
    elif op_type == 8:    # REPLACE_XZ
        return lzma.decompress(raw)
    elif op_type == 14:   # REPLACE_ZSTD (Android 15/16/17)
        dctx = zstd.ZstdDecompressor()
        with dctx.stream_reader(raw) as r:
            return r.read()
    else:
        raise ValueError(f"Unsupported payload op_type={op_type}")

def extract_partition(pool, block_size, data_blob_start, pname, new_sz, ops, out_path, workers=24):
    t0 = time.time()
    comp_total = sum(op[2] for op in ops if op[2] > 0)
    print(f"=== Extracting [{pname}] raw={new_sz/1024/1024:.1f} MiB, download={comp_total/1024/1024:.1f} MiB ({len(ops)} ops, {workers}x workers across {len(pool.mirrors)} mirrors) ===", flush=True)

    with open(out_path, "wb") as f:
        f.truncate(new_sz)

    data_ops = [op for op in ops if op[0] != 6 and op[2] > 0]
    data_ops.sort(key=lambda o: o[1])
    batches = []
    cur_batch = []
    cur_start, cur_end = 0, 0
    MAX_BATCH = 8 * 1024 * 1024
    for op in data_ops:
        s = op[1]
        e = op[1] + op[2] - 1
        if not cur_batch:
            cur_batch = [op]; cur_start, cur_end = s, e
        elif s == cur_end + 1 and (e - cur_start + 1) <= MAX_BATCH:
            cur_batch.append(op); cur_end = e
        else:
            batches.append((cur_start, cur_end, cur_batch))
            cur_batch = [op]; cur_start, cur_end = s, e
    if cur_batch:
        batches.append((cur_start, cur_end, cur_batch))

    fd = os.open(out_path, os.O_RDWR)
    done_bytes = 0
    last_log = t0

    def process_batch(batch):
        b_start, b_end, b_ops = batch
        blob = pool.fetch_range(data_blob_start + b_start, data_blob_start + b_end)
        mv = memoryview(blob)
        for op_type, d_off, d_len, dst_exts in b_ops:
            rel = d_off - b_start
            raw_chunk = bytes(mv[rel:rel + d_len])
            dec = decompress_op(op_type, raw_chunk)
            pos = 0
            for sb, nb in dst_exts:
                nbytes = nb * block_size
                piece = dec[pos:pos + nbytes]
                if len(piece) < nbytes:
                    piece = piece + b"\x00" * (nbytes - len(piece))
                os.pwrite(fd, piece, sb * block_size)
                pos += nbytes
        return b_end - b_start + 1

    try:
        with concurrent.futures.ThreadPoolExecutor(max_workers=workers) as ex:
            futs = [ex.submit(process_batch, b) for b in batches]
            for fut in concurrent.futures.as_completed(futs):
                done_bytes += fut.result()
                now = time.time()
                if now - last_log >= 5.0 or done_bytes == comp_total:
                    dt = max(0.1, now - t0)
                    pct = (done_bytes * 100.0 / comp_total) if comp_total else 100.0
                    print(f"  [{pname}] {done_bytes/1024/1024:.1f} / {comp_total/1024/1024:.1f} MiB ({pct:.1f}%, {(done_bytes/1024/1024)/dt:.1f} MiB/s)", flush=True)
                    last_log = now
    finally:
        os.close(fd)
    print(f"  [PASS] Extracted {pname} -> {out_path} in {time.time()-t0:.1f}s", flush=True)

def main():
    url = sys.argv[1]
    out_dir = Path(sys.argv[2])
    wanted = sys.argv[3:]
    out_dir.mkdir(parents=True, exist_ok=True)

    workers = int(os.environ.get("VIVO_WORKERS", "24"))
    per_host_cap = max(8, workers // 2)
    pool = MirrorPool(url, per_host_cap=per_host_cap)

    total, entries = parse_zip_entries(pool)
    print(f"OTA ZIP total={total:,} B ({total/1024**3:.2f} GiB), entries={len(entries)}", flush=True)
    assert "payload.bin" in entries, "payload.bin not in ZIP"
    lh_off, comp_sz, uncomp_sz, method = entries["payload.bin"]
    assert method == 0, f"payload.bin not stored (method={method})"
    p_start = get_entry_data_offset(pool, lh_off)
    block_size, data_blob_start, partitions = parse_manifest(pool, p_start)
    print(f"Manifest parsed: block_size={block_size}, partitions={len(partitions)}", flush=True)

    for pname in wanted:
        if pname.startswith("zip:"):
            zname = pname[4:]
            if zname in entries:
                zlh, zcsz, zusz, zm = entries[zname]
                zoff = get_entry_data_offset(pool, zlh)
                raw = pool.fetch_range(zoff, zoff + zcsz - 1)
                if zm == 8:
                    import zlib
                    raw = zlib.decompress(raw, -zlib.MAX_WBITS)
                dst = out_dir / Path(zname).name
                dst.write_bytes(raw)
                print(f"  [PASS] Extracted ZIP entry {zname} -> {dst} ({len(raw):,} B)", flush=True)
            continue
        if pname not in partitions:
            print(f"  [WARN] Partition {pname} not in payload.bin, skipping", flush=True)
            continue
        new_sz, ops = partitions[pname]
        extract_partition(pool, block_size, data_blob_start, pname, new_sz, ops, str(out_dir / f"{pname}.img"), workers=workers)

if __name__ == "__main__":
    main()
