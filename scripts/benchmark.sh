#!/bin/bash
# 性能基准（设计文档 9.3）：冷启动、空载内存、100MB 吞吐
# 结果手工抄录到 agent_docs/性能回归表.md
set -euo pipefail

ROOT="$(cd "$(dirname "$0")/.." && pwd)"
RUNLOG="$ROOT/agent_scripts/tmp/bench-app.log"

echo "== 1/3 吞吐基准（Rust 回调路径）=="
(cd "$ROOT/rust" && cargo test --release --test bench -- --ignored --nocapture 2>&1 | grep "吞吐:" || echo "吞吐测试未产出")

echo "== 2/3 冷启动（exec 至开窗自证日志）=="
cd "$ROOT/app"
swift build >/dev/null 2>&1
: > "$RUNLOG"
START_NS=$(python3 -c 'import time; print(time.time_ns())')
./.build/debug/Squall > "$RUNLOG" 2>&1 &
APP_PID=$!
for _ in $(seq 1 200); do
    if grep -q "冒烟" "$RUNLOG" 2>/dev/null; then break; fi
    sleep 0.05
done
END_NS=$(python3 -c 'import time; print(time.time_ns())')
if grep -q "冒烟" "$RUNLOG"; then
    python3 -c "print(f'冷启动(exec→开窗): {($END_NS-$START_NS)/1e9:.2f}s')"
else
    echo "冷启动: 10 秒内未见开窗自证日志"
fi

echo "== 3/3 空载内存（窗口打开、无会话）=="
sleep 1
RSS=$(ps -o rss= -p "$APP_PID" | tr -d ' ')
python3 -c "print(f'空载 RSS: {$RSS/1024:.1f} MB')"

kill "$APP_PID" 2>/dev/null || true
echo "== 完成 =="
