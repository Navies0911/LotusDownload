# Lotus Download Independent HTTP Test & Fault-Injection Server

`server.py` is a zero-dependency Python 3 multi-threaded HTTP/1.1 test server built for both automated CI testing and physical iPhone LAN acceptance testing (up to 50GB+ virtual files with zero server-side disk allocation).

## Running Locally (for iPhone LAN Testing)

```bash
python3 TestServer/server.py --host 0.0.0.0 --port 18080
```

Then open Lotus Download on your iPhone (connected to the same Wi-Fi/LAN) and test:
- `http://<your-pc-ip>:18080/files/100m` — 100 MB Range-enabled file
- `http://<your-pc-ip>:18080/files/1g` — 1 GB Range-enabled file
- `http://<your-pc-ip>:18080/files/10g` — 10 GB Range-enabled file
- `http://<your-pc-ip>:18080/files/50g` — 50 GB Range-enabled file
- `http://<your-pc-ip>:18080/no-range/100m` — Range unsupported (`200 OK` downgrade test)
- `http://<your-pc-ip>:18080/fault/drop/100m?id=test1&drops=3&drop_after_kb=1024` — Mid-stream TCP resets
- `http://<your-pc-ip>:18080/fault/429/100m?id=test2&fail_count=4&retry_after=1` — HTTP 429 rate limiting
- `http://<your-pc-ip>:18080/fault/503/100m?id=test3&fail_count=3&retry_after=1` — HTTP 503 service errors
- `http://<your-pc-ip>:18080/fault/etag-change/10m?id=test4&switch_after=2` — Remote ETag mutation mid-download
- `http://<your-pc-ip>:18080/files/100m?conn_rate_kbps=4096` — 4 MB/s per-connection shaped stream (ideal for multi-connection scaling comparison)
- `http://<your-pc-ip>:18080/sha256/100m` — Exact expected SHA256 digest JSON
