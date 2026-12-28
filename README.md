<p align="center">
  <img src="docs/icon.png" alt="Awe" width="112" height="112">
</p>

<h1 align="center">Awe</h1>

[![Version](https://img.shields.io/github/v/release/huami1314/Awe?label=version&color=161823)](https://github.com/huami1314/Awe/releases/latest)
[![Platform](https://img.shields.io/badge/iOS-26%2B-161823?logo=apple)](#安装)
[![SwiftUI](https://img.shields.io/badge/Swift-SwiftUI-orange?logo=swift)](https://github.com/huami1314/Awe)
[![License](https://img.shields.io/badge/license-GPLv3-blue)](LICENSE)

第三方抖音客户端，适配 iPhone Duo 与普通 iPhone。

> **测试环境**：iPhone Duo、iPhone 18 Pro Max · iOS `27.2`

> **分支说明**：`awe-based` 分支以 [huami1314/Awe](https://github.com/huami1314/Awe) 为源项目派生，在其源码基础上进行定制；按 GPL-3.0 要求完整保留原作者版权与许可声明，详见 [NOTICE](NOTICE)。

## 功能

- **视频流**：推荐、关注、同城、直播，左右滑切换，可排序、可隐藏；支持图文和实况照片。
- **弹幕倍速**：弹幕显示与发送，倍速、清晰度选档，长按加速可左右换挡、下滑锁定。
- **清屏**：双指放大进入清屏，返回桌面转为画中画。
- **听抖音**：将视频流或搜索结果当作歌单播放，跳过直播和图文，锁屏切换上下条，支持定时停止。
- **互动**：评论、回复、表情、配图、@，点赞、收藏、火花，私信与互动消息，分享给好友可多选。需登录抖音。
- **折叠屏**：外屏、内屏、半折分别适配布局。

## 安装

[Releases](https://github.com/huami1314/Awe/releases/latest) 下载 `Awe.ipa`，用自己的证书签名安装，需要 iOS 26 以上。有新版本时应用内会提醒。

## 编译

需要 Xcode 27.1 以上和 [XcodeGen](https://github.com/yonaskolb/XcodeGen)。

```sh
brew install xcodegen
scripts/build-ipa.sh      # 产物是未签名的 build/Awe.ipa
```

## 反馈

有问题或建议可以在 [Issues](https://github.com/huami1314/Awe/issues) 提出。

## 鸣谢

- 特别感谢源项目作者 [@huami1314](https://github.com/huami1314) 开源 [Awe](https://github.com/huami1314/Awe)。本分支基于该项目源码派生，源码版权归原作者及贡献者所有，在此向源项目作者致谢。
- 部分接口参考了 [DouDuo](https://github.com/81199000/DouDuo) 和 [douyin-tv](https://github.com/Amor5207/douyin-tv)。

## 免责

核心功能基于抖音 Web 端实现，抖音改版后可能出现功能失效、异常等情况，会视情况尽力维护。

使用第三方客户端存在相应风险，不排除账号被封禁、封控等情况。使用即视为同意自行承担全部风险，作者不负任何责任。

## 许可

[GPL-3.0](LICENSE)。与抖音、字节跳动无关，仅供学习研究。
