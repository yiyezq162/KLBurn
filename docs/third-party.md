# 许可证与第三方分发边界

仓库根目录的 MIT 许可证只覆盖 KLBurn 自有原创代码与文档。
Ubuntu 系统、Linux 内核、固件、字体、运行库和第三方工具保留各自许可证与归属，
不能把整张 ISO 宣称为 MIT。

## 当前审查事实

本次公开前审查仍未完成，尚不能据此宣布现有 ISO 已满足公开再分发条件。
历史内部构建通过、哈希一致或工具可运行，均不构成分发权利证明。

| 组件类别 | 当前证据与限制 |
|---|---|
| Ubuntu、Linux、GNU 工具、memtest86+ 等 | 存在 GPL/LGPL 等组件；需按具体包版本保留许可证，并落实适用的对应源码提供方式。核对范围包括包的 Source、Built-Using／Static-Built-Using，以及独立于根文件系统的启动程序。仅链接上游首页不是完整源码交付证明。 |
| 固件与 CPU 微码 | 许可随具体固件包而异，不能由内核 GPL 推断全部固件适用 GPL。 |
| UEFI 启动链 shim | 实际 EFI 文件已与 Ubuntu 的 `shim-signed 1.58+15.8-0ubuntu1` 对账，其 Built-Using 指向 `shim 15.8-0ubuntu1`。完整源码版权声明还包含 OpenSSL／SSLeay 等条款，不能仅按签名包的简短 BSD 声明处理。当前源码保留[完整原文](licenses/shim-15.8.COPYRIGHT)及相应致谢；旧私有 ISO 尚未补入这份完整声明，不据此宣称可公开分发。 |
| Noto Sans Mono CJK SC（Ubuntu Noble 的 `fonts-noto-cjk`） | full 和 mem 共用。字体按 SIL Open Font License 1.1 分发，保留包内 `/usr/share/doc/fonts-noto-cjk/copyright`。 |
| FbTerm（`fbterm`） | 两版共用的帧缓冲显示程序。上游程序 GPL-2，Debian 打包文件 GPL-2+；保留 `/usr/share/doc/fbterm/copyright`、GPL-2 正文并按实际包版本提供对应源码。 |
| OpenBLAS、字体、zlib、zstd | 保留对应许可证、版权及适用的再分发说明。静态或动态链接方式须按实际产物核对。 |
| NVIDIA 驱动和 CUDA 运行库 | 已从哈希核对一致的 595.84 安装包提取 Driver License Agreement（2025-02-25）。第 1.1(d) 条有条件允许用于开源内核的分发，要求不修改二进制并向接收者提供协议；另有硬件与用途限制。实际 ISO 条件符合性及 CUDA 运行库条款尚未全部核清，不能把 open 内核模块许可套用于全部组件。 |
| gpu-burn、cuda-samples、OpenDCDiag | 已取得 cuda-samples 固定源码版本的 BSD-3 文本，及 OpenDCDiag 固定版本的 Apache-2.0 与附带 MIT/BSD-3 声明；必须保留全部适用归属。当前私有候选的 gpu-burn 来源记录为 `0d19c94dcb2e9b6858b7586a4c327674cd67113b`，保留 BSD-2 原文及实际 CUDA 工具链 EULA；来源记录不替代静态链接组件的分发审查，也不能证明其他旧二进制的来源。 |
| Intel LINPACK | 已阅读 oneMKL 2025.3 配套的 Intel Simplified Software License（October 2022）；文本 SHA256 `c182e56595e59c88a2561ca442f7cb088cab5575a3f1c9fdebc09688d0748bd2` 与 1.11.8 构建输入清单一致。主许可明确有条件允许原样二进制再分发，须保留条款、归属及不背书要求；实际二进制与嵌入第三方组件条件仍须分别核对，不将其笼统视为禁止分发。 |
| Intel MLC 3.12 | `redist.txt` 列出 `mlc`；官方 v2022.04.27 协议有条件允许 Redistributables 随产品分发。精确 3.12 协议绑定、实际用途及下游条件尚未全部确认；不能以 `redist.txt` 或其他版本的下载页替代这些证据。 |
| Broadcom StorCLI 007.2705.0000.0000 | 2026-10-18 核对 [Broadcom 官方下载元数据](https://docs.broadcom.com/api/document/download/1232743397)：编号 `1232743397` 指向同版本 ZIP，`eula_type` 为 `Shareable License`，对应标题为 `Download Agreement - Public Use License`。主体条款有条件允许复制和二进制分发，要求保留声明、不修改等；开源部分仍遵守各自许可。不能再笼统称为没有主体授权依据，但实际文件对应、静态 glibc 的源码／重新链接材料等义务尚未闭合，不据此宣布现有 ISO 可直接公开。其他厂商工具需独立核查。 |

审查发现现有 MLC 离线目录中一个以许可协议 PDF 命名的文件实际为旧版压缩包，
因此该文件不能作为当前版本的许可证明。保留原始证据，不将其改名冒充有效许可。

已核对的启动组件版权原文与版本来源见[启动组件版权索引](licenses/boot-components.json)。
索引绑定当前锁定的 Ubuntu 源 ISO SHA256；更换基础 ISO 时不能直接沿用旧版本
声明。文件逐字节保留上游格式，包括个别行末空白，不将第三方原文重新格式化。
此集合只覆盖所列启动组件，不是整张 ISO 的组件清单或许可通过证明。
1.11.3 构建入口校验集合、原文哈希及基础 ISO 哈希后，将索引与原文复制到
`/usr/share/doc/klburn/licenses/`，两版一致；不匹配时停止构建。
1.11.2 及更早的私有 ISO 尚未随附这一完整集合，不能用当前源码文档替代盘内检查。

### 已安装包的版权路径

1.11.5 实际 ISO 的只读清点中，full 的 885 个已安装包有 871 个、mem 的 676 个
有 662 个在标准 `/usr/share/doc/<包名>/copyright` 路径可读；两版相同的 14 个包
存在缺路径或断链，需要复核。部分原文已在选定启动声明中保留，但不能据此
宣布全部包的版权和归属已经覆盖。

1.11.6 构建入口在全部装包和清理操作之后、打包之前运行 `package-notices.py`。
它使用[基础包版权索引](licenses/base-packages/base-packages.json)中与固定源 ISO
及精确二进制版本对应的原文，恢复已确认的标准路径缺口，包括源镜像遗留的
OpenSSL 断链；不恢复安装器程序。已有可读声明不覆盖，缺少适用精确版本时停止。
随后逐包检查全部已安装 dpkg 包，结果留在盘内
`/usr/share/doc/klburn/licenses/base-packages/presence.json`。
这是源码中的构建规则；实际 ISO 的覆盖分母以该候选的独立盘内审查为准。

1.11.6 私有候选（构建提交 `55b3c49`）已独立读取最终双版 ISO，full 885/885、
mem 676/676 个已安装包的标准版权路径非空可读，逐包哈希与构建收据一致。
实际 Source/Built-Using 及保留启动组件版本所需的 570 个源码版本组合均在现有
私有源码索引中；本次对账未重新验证全部归档字节或 DSC 签名。
上述结果不能解除厂商组件分发权、全部嵌入代码归属或对应源码实际交付的发布闸门。

索引原文来自锁定 Ubuntu 源 ISO 的 squashfs 层。OpenSSH 的服务端与 SFTP 包
使用同一精确版本客户端的共享版权文本；OpenSSL 使用同一精确版本 libssl3t64
的共享文本，直接恢复其标准路径，不依赖已经失效的 libssl3 链接。
路径解析限定在目标根文件系统，允许文档目录与 common-licenses 内的合法链接，
不能让绝对链接落到构建宿主机。此检查只证明所查包的版权文本存在且可读，
不证明所有手工安装组件、嵌入代码、许可条件或对应源码义务已完成。

## 发布边界

1.11.1 的源码编译助手将许可原文和附带声明复制到离线组件目录；
成对发布入口同时要求这些文件进入哈希清单。gpu-burn 许可入盘位置为
`/opt/klburn/tools/licenses/gpu_burn/`，基准工具许可随各自目录保留。
这项检查只证明指定文件被保留，不证明厂商 EULA、静态链接组件许可、
对应源码提供义务或全部分发条件已经满足；旧二进制不能凭补一份当前上游
许可证就冒充来源已经核实。许可内容必须与实际版本对应。
两版 ISO 的 `/usr/share/doc/klburn/` 保留 KLBurn 自有代码的 MIT 原文和本说明；
该位置的 MIT 不覆盖其他工具、驱动、固件或整个系统。
GPU 工具编译助手还要求实际 CUDA 工具链根目录中的 `EULA.txt`，并将原文与
静态链接的程序一同保留。其来源版本必须匹配编译工具链；不能拿另一版本的
网页、驱动协议或 BSD 许可证替代 CUDA 协议。保留协议仍不等于所有分发条件已满足。

- 不删除第三方版权声明、许可证或必要归属。
- 不把客户原始报告、私有测试样本、凭据或内部构建日志作为公共 Release 附件。
- 新版公开下载元数据只包含版本、tag、源码 commit、日期、文件名、大小、SHA256
  与公开资产 URL；内部 manifest 与失败记录保留在私有验收资料中。
- 历史 tag、历史源码与历史二进制也属于仓库可见性变更的审查范围。
- 尚未解决的具体许可或敏感资料问题不能通过勾选“检查通过”来消除。

这份文档记录技术审查边界，不替代权利人的授权或法律意见。
