#!/bin/sh
# 下载 VLCKit 4.0 二进制（imxieyi/vlckit 的官方源码构建产物，约 627MB）。
# 二进制不进 git：首次编译前跑本脚本下载到 Vendor/VLCKit/。
#
# 为什么从 3.6.0 升上来：
#   - 3.6.0 是 VLC 3.0.21 引擎，视频输出走 OpenGL ES（iOS 12 起被 Apple 废弃）
#   - 3.6.0 有 AV1 解码崩溃（3.6.1b1 才修）
#   - 3.6.0 在 iOS 27 上中文 glyph 会丢（PingFang 只有 hvgl 轮廓，FreeType 渲染不出；4.0.0v4 修）
set -e
cd "$(dirname "$0")/../Vendor/VLCKit"
[ -d VLCKit.xcframework ] && { echo "已存在 VLCKit.xcframework"; exit 0; }

URL=https://github.com/imxieyi/vlckit/releases/download/4.0.0v4/VLCKit.xcframework.zip
MIRROR_URL=https://ghproxy.net/$URL

# 单连接 curl 拉 627MB 很慢；有 aria2 就走 16 线程分段（通常快 3-8 倍）。
# aria2 只在 CI 装了的时候用，本机/兜底仍走 curl，不引入硬依赖。
download_with_curl() {
  rm -f vlckit.zip
  curl -4 -L --fail --connect-timeout 20 --retry 3 --retry-all-errors -o vlckit.zip "$1"
}

if command -v aria2c >/dev/null 2>&1; then
  echo "检测到 aria2，16 线程分段下载…"
  rm -f vlckit.zip
  if aria2c -x 16 -s 16 -k 1M --min-split-size=1M --retry=3 --retry-wait=2 \
       --connect-timeout=20 --timeout=60 --summary-interval=0 \
       --console-log-level=warn -d . -o vlckit.zip "$URL"; then
    echo "aria2 下载完成"
  else
    echo "aria2 失败，回退 curl 直连…"
    if ! download_with_curl "$URL"; then
      echo "GitHub 直连失败，改用镜像下载…"
      download_with_curl "$MIRROR_URL"
    fi
  fi
else
  echo "未装 aria2，用 curl 单连接下载…"
  if ! download_with_curl "$URL"; then
    echo "GitHub 直连失败，改用镜像下载…"
    download_with_curl "$MIRROR_URL"
  fi
fi

# 上游重传构建产物时 SHA 会变，固定 SHA 会让 CI 假失败；改用 zip 完整性测试。
unzip -t -q vlckit.zip > /dev/null

rm -rf .vlckit-extract
unzip -q vlckit.zip -d .vlckit-extract
SRC=$(find .vlckit-extract -maxdepth 3 -name "*.xcframework" | head -1)
[ -n "$SRC" ] || { echo "❌ zip 里没找到 .xcframework"; exit 1; }
rm -rf VLCKit.xcframework
mv "$SRC" VLCKit.xcframework
rm -rf .vlckit-extract vlckit.zip
echo "✅ VLCKit 4.0 就绪（$(du -sh VLCKit.xcframework | cut -f1)）"
