#!/bin/sh
# 编一个没签名的安装包：build/Awe.ipa。要 Xcode 27.1 以上和 xcodegen
# 编译结果按内容存在 build/cache，没改过的下次直接取
set -e
cd "$(dirname "$0")/.."
xcodegen generate -q
xcodebuild -project Awe.xcodeproj -scheme Awe -configuration Release -destination "generic/platform=iOS" \
  -derivedDataPath build/derived CODE_SIGNING_ALLOWED=NO COMPILER_INDEX_STORE_ENABLE=NO \
  COMPILATION_CACHE_ENABLE_CACHING=YES COMPILATION_CACHE_CAS_PATH="$PWD/build/cache" -quiet build
rm -rf build/Payload build/Awe.ipa
mkdir build/Payload
cp -R build/derived/Build/Products/Release-iphoneos/Awe.app build/Payload/
(cd build && zip -qry Awe.ipa Payload && rm -r Payload)
echo "build/Awe.ipa"

# queue-slot 1 1798449517

# queue-slot 2 1798449523

# retry-slot 1 1798506765

# retry-slot 2 1798506771
