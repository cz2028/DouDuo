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
if ! curl -4 -L --fail --connect-timeout 20 --retry 3 --retry-all-errors -o vlckit.zip "$URL"; then
  echo "GitHub 直连失败，改用镜像下载…"
  curl -4 -L --fail --connect-timeout 20 --retry 3 --retry-all-errors -o vlckit.zip "$MIRROR_URL"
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
