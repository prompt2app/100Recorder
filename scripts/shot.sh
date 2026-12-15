#!/bin/bash
# 开发用：启动 dist 里的包并截设置窗口。用法：scripts/shot.sh 输出.png [--audio] [--dark]
set -e
cd "$(dirname "$0")/.."
OUT=$1; shift
pkill -f "dist.noindex/100Recorder.app/Contents/MacOS/Recorder" 2>/dev/null || true
ARGS=()
for a in "$@"; do
  case $a in
    *) ARGS+=("$a") ;;
  esac
done
dist.noindex/100Recorder.app/Contents/MacOS/Recorder "${ARGS[@]}" >/dev/null 2>&1 &
PID=$!
sleep 2.5
WID=$(swift scripts/winid.swift $PID)
screencapture -x -o -l "$WID" "$OUT"
kill $PID
