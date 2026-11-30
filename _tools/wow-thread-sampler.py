import os, sys, time, glob
pid = int(sys.argv[1]); out = sys.argv[2]; hz = os.sysconf('SC_CLK_TCK')
def threads():
    r = {}
    for p in glob.glob(f'/proc/{pid}/task/*/stat'):
        try:
            s = open(p).read()
        except OSError:
            continue
        comm = s[s.index('(')+1:s.rindex(')')]; f = s[s.rindex(')')+2:].split()
        r[p.split('/')[4]] = (comm, int(f[11]), int(f[12]), f[0])
    return r
def io():
    try:
        return {k: int(v) for k, v in (l.strip().split(': ') for l in open(f'/proc/{pid}/io'))}
    except OSError:
        return {}
prev, pio, pt = threads(), io(), time.time()
end = pt + 10*3600
with open(out, 'a', buffering=1) as fh:
    while time.time() < end and os.path.exists(f'/proc/{pid}'):
        time.sleep(1)
        cur, cio, now = threads(), io(), time.time(); dt = now - pt
        rows = []
        for tid, (comm, u, s, st) in cur.items():
            if tid in prev:
                du = (u - prev[tid][1]) / hz / dt * 100; ds = (s - prev[tid][2]) / hz / dt * 100
                if du + ds >= 3: rows.append((du + ds, f'{comm}{"*" if tid == str(pid) else ""}:{du:.0f}u+{ds:.0f}s'))
        rows.sort(reverse=True)
        rd = (cio.get('read_bytes', 0) - pio.get('read_bytes', 0)) / 1e6 / dt
        rc = (cio.get('rchar', 0) - pio.get('rchar', 0)) / 1e6 / dt
        fh.write(f'{time.strftime("%H:%M:%S")} gap={dt:.1f}s disk={rd:.1f}MB/s read={rc:.1f}MB/s threads={len(cur)} | ' + ' '.join(x[1] for x in rows[:8]) + '\n')
        prev, pio, pt = cur, cio, now
