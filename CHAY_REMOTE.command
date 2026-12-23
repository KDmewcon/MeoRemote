#!/bin/bash
# Bấm đúp để chạy. Lần đầu sẽ cài cloudflared (bản chính thức của Cloudflare qua Homebrew).
cd "$(dirname "$0")" || exit 1
export PATH="/opt/homebrew/bin:/usr/local/bin:$PATH"
if ! command -v cloudflared >/dev/null; then
  echo "Đang cài cloudflared…"
  brew install cloudflared || { echo "Cài cloudflared lỗi"; exit 1; }
fi
[ -d MeoRemote.app ] || ./build.sh || exit 1
open MeoRemote.app
echo "MeoRemote đang chạy, xem biểu tượng màn hình trên thanh menu."
