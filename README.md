# Hyper-V Isolation · 给 Agent 一台自己的 Windows

我很喜欢把一个陌生项目扔给 Agent，说一句“你先把它跑起来”。

等它开始装第二套 Python、改环境变量、问我要不要重启的时候，我就没那么潇洒了。毕竟这台电脑明天还要干活。

所以我给它单独装了一套 Windows 11。它在里面装软件、跑任务，我在外面照常用电脑。**网络出口分开管，电脑的算力一起用。**

这个想法受 [GoldCage](https://github.com/jidouqie/goldcage) 启发。它把工具和浏览器放进 Docker 桌面。我想多走一步，让 Agent 也能装那些只有 Windows 版本的软件，哪怕要重启，也能单独重启它自己的系统。

**[下载一键部署包](https://github.com/outeaige/HyperV-Isolation/releases/download/v0.3.0-preview.2/HyperV-Isolation-0.3.0-preview.2.zip)**　[校验和版本说明](https://github.com/outeaige/HyperV-Isolation/releases/tag/v0.3.0-preview.2)　[让 Agent 帮我装](AGENT.md)　[直接看安装步骤](#开始安装)　[怎么用上显卡](docs/算力共享.md)

**先试试看？** [单独下载离线图解](https://github.com/outeaige/HyperV-Isolation/releases/download/v0.3.0-preview.2/HyperV-Isolation-Guide-0.3.0-preview.2.html)，或解压部署包后双击 `先看这里.html`。点一下“只断节点”，看哪条线会断。再填自己的线程数、总内存和可用内存，试算能分给虚拟机多少。页面不读取硬件、不联网，也不会启动安装。

> **0.3 预览版，征集独立测试机反馈。** 脚本、镜像构建和模拟故障已做离线验证。这版还没在真实电脑上跑完安装、断链和 GPU 测试。请先用有备份、能恢复的测试机，别直接上工作主力机。

## 网络隔离，谁走哪条路？

想象一下，你在开视频会，Agent 在另一套 Windows 里下载依赖。这时它的出口节点掉线了。**我希望会议照开，下载暂停。** 哪怕电脑的宽带还通着，虚拟机也不该偷偷换成我的日常出口。

<a href="docs/images/network.svg">
  <picture>
    <source media="(max-width: 640px)" srcset="docs/images/network-mobile.svg">
    <img src="docs/images/network.svg" width="100%" alt="蓝线是你的桌面，沿用原有网络。绿线是 Agent 虚拟机，唯一网卡经私有交换机和 Linux 网关连接指定节点。只断开节点时，预期你的桌面仍能上网，虚拟机无法直连外网。">
  </picture>
</a>

**蓝线是你平时的上网方式。** 你的浏览器、会议软件照旧用原来的网络。脚本不会把主机的默认路由改到虚拟机里，也不用为了 Agent 切换整台电脑的出口。

**绿线留给 Agent。** 它的 Windows 11 只有一张网卡，接在私有交换机上。交换机的另一端是专门管出口的 Linux 网关。网关有两张网卡，一张接 Agent，另一张接现有网络。Agent 要访问外网，得先经过网关，走通往指定节点的隧道。[查看转发规则](gateway/firewall.nft)

**如果隧道断了呢？** Agent 没有第二张网卡可以换，网关的防火墙也不允许它绕过隧道直接上网。想验证这层保护，关键是让电脑保持联网，只停掉指定节点。

<details>
<summary><b>怎么验证正常、断开和恢复？</b></summary>

在获准使用的测试机上，保持上联畅通，让两台虚拟机都继续运行。先从独立渠道确认预期出口，再在 **Agent 虚拟机**里按[验收清单](docs/验收.md)运行工具盘里的 `Verify-Network.ps1 -Online`。准备好另一台能停用和恢复测试节点的设备。

| 测试阶段 | 你的桌面 | Agent 虚拟机应有的表现 |
| --- | --- | --- |
| 节点正常 | 原来的网络可用 | 两种 HTTPS 探测都显示预期出口，DNS 正常 |
| 只停节点 | 仍能联网 | 连测两轮，DNS、域名 HTTPS 和固定地址 HTTPS 都应无响应 |
| 恢复节点 | 无需切换网络 | 再次测到预期出口，DNS 恢复 |

只看到网页转圈还不够。要独立确认上联始终可用、节点确实停过，并核对网关外侧流量。看到 `READY` 只说明网关本地就绪。结果不明确时先停下敏感任务，保留“未通过”或“未测”。

</details>

两条路径可以共用一条宽带。主机上的 VPN 或 TUN 仍可能改变网关连出去的路径。剪贴板、共享盘和设备重定向也能把数据带出虚拟机，请按需关闭。

## 算力共享，主机还够用吗？

比如手头有十段采访要加字幕。我可以在虚拟机里让 Agent 跑语音转写，自己留在主机上剪片。**两边用同一套硬件，省下一台电脑。** 要是两边都在跑重活，剪片也可能变卡。

<a href="docs/images/hardware.svg">
  <picture>
    <source media="(max-width: 640px)" srcset="docs/images/hardware-mobile.svg">
    <img src="docs/images/hardware.svg" width="100%" alt="示例主机有 16 线程和 32 GiB 内存，启动前至少 12 GiB 可用。新建的 Agent 虚拟机配置 12 个共享调度的虚拟处理器，内存从 8 GiB 启动，可在 4 到 24 GiB 间调整，动态硬盘上限 120 GiB。GPU-P 可选，需实测。">
  </picture>
</a>

以图里这台 **16 线程、32 GiB 内存**的电脑为例。假设新建时至少有 12 GiB 内存可用，向导会这样分配资源。

- **CPU**　虚拟机看得到 12 个虚拟处理器。这个数量在运行中固定，物理核心仍由两边共享。Agent 等你输入时用掉的处理时间很少，开始转写后占用才会上升。
- **内存**　图里开机先用 8 GiB。加载大模型时，Hyper-V 可以根据需求和主机剩余内存往上加，最高 24 GiB。任务结束后可逐步回收，最低 4 GiB。另有一台小网关使用 2 个虚拟处理器和 1.5 GiB 固定内存。
- **硬盘**　虚拟机有自己的系统盘，默认上限 120 GiB。下载模型、安装软件时，主机上的虚拟磁盘文件才会逐渐变大。删掉模型后，主机空间未必马上回来。
- **显卡**　向导会核对 NVIDIA、AMD 或 Intel 显卡的型号、驱动和分区能力。匹配成功后，你可以用 GPU-P 让虚拟机共享这张卡，也可以先跳过，用 CPU 跑任务。

**想看看它到底用了多少？** 在主机打开 `Start.cmd` 选 **3**，记下空闲时的 CPU 占用、已分配内存和磁盘文件大小。在虚拟机里启动转写软件，趁它在跑时再查一次。如果你只在虚拟机里打开一个网页，处理音频的程序可能还在主机或云端。打开虚拟机的任务管理器，看看转写进程在哪儿。

<details>
<summary><b>怎么确认显卡真的在干活？从选卡到跑一次自己的任务</b></summary>

1. 先正常关闭 Agent 虚拟机。在主机打开 `Start.cmd`，选 **7**。有多张卡时按型号和 PCI 位置确认，输入 `GPU` 接入分区。只在有权使用对应驱动时才选 `GPU+DRIVER`。
2. 主机选 **4** 启动虚拟机。在虚拟机内打开 `HVI_TOOLS → Compute.cmd`，让显卡实际计算并核对 256 个结果。NVIDIA 设备还会单独测试 CUDA。
3. 再跑一小段自己的素材。查看转写软件选用的计算后端和任务管理器里的 GPU 引擎。基础测试通过，具体软件仍可能在用 CPU。
4. 如果接入后无法启动，确认虚拟机已关机，在主机选 **8** 撤回分区，再选 **4** 回到 CPU 模式。

</details>

**Windows 11 桌面端的 GPU-P 仍是实验功能。** 先核对[微软支持范围](https://learn.microsoft.com/en-us/troubleshoot/windows-server/virtualization/troubleshoot-hyper-v-gpu-assignment-partitioning-passthrough-issues)，再看[其他配置能分到多少、驱动怎么装、结果怎么看](docs/算力共享.md)。

## 开始安装

启用 Hyper-V 可能影响其他虚拟化软件。请先备份，在独立测试机上准备好下面三样。

- **电脑**　支持完整 Hyper-V 的 Windows 11 x64，管理员权限，固件虚拟化和 SLAT 已开启。当前至少空闲 8 GiB 内存。建议系统数据盘空余 150 GiB 以上，给镜像、内存和后续写入留余地。
- **系统盘**　[微软原版 Windows 11 x64 ISO](https://www.microsoft.com/zh-cn/software-download/windows11) 和合法授权。已有镜像就放进解压目录里的 `ISO` 文件夹。还没下也没关系，向导里按 `D` 去微软官网。[选盘说明](ISO/README.md)
- **网络**　已有可用 DHCP 的默认交换机或外部交换机，以及你有权使用的独立测试节点。目前支持公网 IPv4 的 VLESS / TCP / REALITY / Vision。节点链接只在本机隐藏输入框里填。

### 双击「一键部署.cmd」

1. 下载上面的 ZIP，核对摘要，**完整解压到本机 NTFS 固定盘**。双击 `一键部署.cmd`，看清 UAC 和变更范围后输入 `YES`。首次会按需下载约 88.5 MiB 公开依赖。提示重启时手动重启，再双击同一个文件。
2. 选 Windows 版本。输入列出的编号意味着同意在**新建的空白虚拟盘**上尝试自动分区。想手动选就回车。留意来宾窗口首次从光盘启动的按键提示，自己完成许可、账户和登录。
3. 进桌面后，在**来宾里面**正常关机。回到原窗口输入 `DONE`，卸下安装盘。向导会按型号和驱动列出可尝试的显卡。第一次建议回车先用 CPU，也可以此时选 GPU。
4. 来宾重启后，打开 `HVI_TOOLS` 光盘。用 `Compute.cmd` 看算力，按[验收清单](docs/验收.md)运行 `Verify-Network.ps1 -Online`。把你常用的 Agent 装在来宾里，就可以开工了。

窗口不小心关了？双击 **Start.cmd**。安装没结束选 **1**，装好且已经关机选 **6** 再选 **4**，查状态选 **3**。[完整菜单与排错](docs/操作手册.md)

## 如果卡住了

[把这段话交给测试机上的 Agent](AGENT.md)，或者[提一个 Issue](https://github.com/outeaige/HyperV-Isolation/issues/new?template=installation.md)。告诉我系统版本、卡在哪一步、选过哪一项，以及脱敏后的错误码，这几件事最有用。

**请不要发节点、原始日志或整屏截图。** 网关 ISO 里有可还原的凭据。注销虚拟机仍会留下磁盘和私人介质，记得按[操作手册](docs/操作手册.md)处理。

[离线复测与教程](docs/发布与教程.md) · [依赖清单](dependencies.lock.json) · [MIT 开源许可](LICENSE)

感谢 [GoldCage](https://github.com/jidouqie/goldcage) 的启发。这套实现独立编写，无需安装 Docker。Windows、驱动和第三方组件各自遵循原有许可。
