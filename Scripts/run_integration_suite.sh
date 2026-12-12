#!/usr/bin/env bash
set -euo pipefail

PORT="${LOTUS_TEST_PORT:-18080}"
RESULTS_DIR="build/test_results"
mkdir -p "${RESULTS_DIR}"

echo "=== Starting Independent Fault-Injection HTTP TestServer on 127.0.0.1:${PORT} ==="
python3 TestServer/server.py --host 127.0.0.1 --port "${PORT}" > "${RESULTS_DIR}/test_server.log" 2>&1 &
SERVER_PID=$!

cleanup() {
  if kill -0 "${SERVER_PID}" >/dev/null 2>&1; then
    kill "${SERVER_PID}" >/dev/null 2>&1 || true
    wait "${SERVER_PID}" 2>/dev/null || true
  fi
}
trap cleanup EXIT

for i in $(seq 1 40); do
  if curl -sf "http://127.0.0.1:${PORT}/health" >/dev/null 2>&1; then
    echo "TestServer ready!"
    break
  fi
  sleep 0.25
done

curl -sf "http://127.0.0.1:${PORT}/health" | tee "${RESULTS_DIR}/server_health.json"
echo ""

echo "=== Running LotusDownloadEngine Unit & Fault-Injection Integration Tests ==="
LOTUS_TEST_SERVER_URL="http://127.0.0.1:${PORT}" \
  swift test --package-path Packages/LotusDownloadEngine --verbose \
  2>&1 | tee "${RESULTS_DIR}/swift_test.log"

echo "=== Building Release LotusBenchmarkCLI ==="
swift build --package-path Packages/LotusDownloadEngine -c release --product LotusBenchmarkCLI

BENCH_BIN="$(swift build --package-path Packages/LotusDownloadEngine -c release --show-bin-path)/LotusBenchmarkCLI"

# Pick raw benchmark size safely according to available runner disk space
AVAIL_GB="$(df -g /tmp | awk 'NR==2 {print $4}')"
echo "Available /tmp space: ${AVAIL_GB} GB"
RAW_SIZE="256m"
if [ "${AVAIL_GB:-0}" -ge 8 ]; then
  RAW_SIZE="512m"
fi

echo "=== Running Real Concurrency Benchmarks (1, 4, 8, 16, 32 + Adaptive) ==="
"${BENCH_BIN}" \
  --server "http://127.0.0.1:${PORT}" \
  --shaped-size "64m" \
  --conn-rate-kbps "4096" \
  --raw-size "${RAW_SIZE}" \
  --json-out "${RESULTS_DIR}/benchmark.json" \
  2>&1 | tee "${RESULTS_DIR}/benchmark_summary.txt"

echo "=== Integration Tests & Benchmarks Completed Successfully ==="
