#!/usr/bin/env python3
# -*- coding: utf-8 -*-
"""Bilingual (zh | en) text dictionary and R1 Obsidian Slate stylesheet for KLBurn 2.0.0 reports."""

R1_CSS = """
:root{
  --fg:#0f172a;--muted:#475569;--subtle:#64748b;--line:#e2e8f0;--bg:#f1f5f9;--card:#ffffff;--panel:#f8fafc;
  --slate-950:#020617;--slate-900:#0f172a;--slate-800:#1e293b;--slate-700:#334155;--slate-400:#94a3b8;--slate-300:#cbd5e1;
  --cyan:#0891b2;--cyan-bright:#38bdf8;--cyan-soft:#ecfeff;
  --pass:#047857;--pass-bg:#ecfdf5;--pass-bd:#6ee7b7;
  --fail:#b91c1c;--fail-bg:#fef2f2;--fail-bd:#fca5a5;
  --warn:#b45309;--warn-bg:#fffbeb;--warn-bd:#fcd34d;
  --skip:#475569;--skip-bg:#f1f5f9;--skip-bd:#cbd5e1;
  --accent:#0891b2;
}
*{box-sizing:border-box}
body{margin:0;padding:20px 16px 60px;background:var(--bg);color:var(--fg);
font-family:"Noto Sans CJK SC","Microsoft YaHei","PingFang SC","Hiragino Sans GB",-apple-system,"Segoe UI",sans-serif;
font-size:13.5px;line-height:1.6;-webkit-font-smoothing:antialiased}
.wrap{max-width:1120px;margin:0 auto;background:var(--card);border:1px solid var(--line);
border-radius:12px;box-shadow:0 4px 24px rgba(15,23,42,.06);overflow:hidden}
.r1-body{padding:18px 32px 34px}
header.r1-header{
  background:linear-gradient(135deg,#0f172a 0%,#162133 100%);
  color:#f8fafc;padding:26px 32px 24px;margin:0;
  -webkit-print-color-adjust:exact;print-color-adjust:exact;
}
.r1-eyebrow{display:flex;flex-wrap:wrap;align-items:center;gap:10px 14px;margin-bottom:10px}
.r1-scope-pill{display:inline-flex;align-items:center;gap:5px;padding:3px 11px;border-radius:6px;
background:rgba(255,255,255,.08);border:1px solid rgba(148,163,184,.32);
color:#e2e8f0;font-size:12px;font-weight:600;letter-spacing:.2px}
.company{font-size:13px;font-weight:500;color:#94a3b8;letter-spacing:.3px}
.logo{max-height:40px;margin-bottom:10px;background:#fff;padding:4px 8px;border-radius:6px;display:block}
.r1-hero-row{display:flex;flex-wrap:wrap;justify-content:space-between;align-items:center;gap:18px 26px}
.r1-hero-main{flex:1 1 0;min-width:0}
header.r1-header h1{font-size:25px;font-weight:800;margin:0 0 10px;color:#ffffff;letter-spacing:.3px;line-height:1.25}
header.r1-header .sub{color:#94a3b8;font-size:13px;margin-top:4px;font-variant-numeric:tabular-nums;
display:flex;flex-wrap:wrap;gap:6px 18px}
header.r1-header .sub b{color:#ffffff;font-weight:600}
.r1-hero-cards{flex:0 0 auto;display:flex;flex-wrap:wrap;align-items:stretch;gap:12px;min-width:0;max-width:100%}
.verdict{display:inline-flex;flex-direction:column;justify-content:center;align-items:center;
min-width:136px;padding:12px 22px;border-radius:10px;text-align:center;
-webkit-print-color-adjust:exact;print-color-adjust:exact}
.verdict-main{font-size:25px;font-weight:800;letter-spacing:2.2px;line-height:1.15}
.verdict-sub{font-size:12px;font-weight:500;margin-top:4px;letter-spacing:.2px;opacity:.92;white-space:nowrap}
.v-PASS{background:rgba(16,185,129,.16);border:1.5px solid #10b981;color:#34d399}
.v-FAIL{background:rgba(239,68,68,.18);border:1.5px solid #ef4444;color:#fca5a5}
.v-INFO{background:rgba(148,163,184,.16);border:1.5px solid #94a3b8;color:#e2e8f0}
.v-INFO .verdict-main{font-size:17px;letter-spacing:1px}
.r1-qr-card{display:inline-flex;align-items:center;gap:12px;padding:9px 14px;border-radius:10px;
background:rgba(255,255,255,.06);border:1px solid rgba(148,163,184,.28);max-width:290px;
min-width:0;flex:0 1 auto}
.qr-box{flex-shrink:0;background:#ffffff;padding:4px;border-radius:6px;line-height:0}
.qr-svg{display:block;width:60px;height:60px}
.r1-qr-meta{min-width:0;flex:1 1 auto;overflow-wrap:anywhere;word-break:break-all}
.r1-qr-title{font-size:12.5px;font-weight:600;color:#f8fafc;margin-bottom:4px;
overflow-wrap:anywhere;word-break:break-all}
.r1-share-pill,.r1-share-url{font-size:11.5px;line-height:1.4;color:#38bdf8;
min-width:0;max-width:100%;overflow-wrap:anywhere;word-break:break-all}
.r1-share-pill code,.r1-share-url code{display:block;background:transparent;color:#38bdf8;
font-family:"Noto Sans Mono CJK SC",Consolas,Monaco,monospace;font-size:11.5px;padding:0;
min-width:0;max-width:100%;white-space:normal;overflow-wrap:anywhere;word-break:break-all}
.r1-rtc-note{margin-top:12px;display:inline-block;padding:4px 11px;border-radius:6px;
background:rgba(245,158,11,.16);border:1px solid rgba(251,191,36,.42);color:#fde68a;font-size:12px}
.r1-summary-strip{background:#f8fafc;border-bottom:1px solid var(--line);padding:12px 32px;
display:flex;flex-wrap:wrap;justify-content:space-between;align-items:baseline;gap:6px 18px;font-size:13px;color:#334155}
.r1-summary-strip b{color:#0f172a}
.r1-summary-counts{font-size:12.5px;color:#475569;font-variant-numeric:tabular-nums;white-space:nowrap}
.r1-kpi-grid{display:grid;grid-template-columns:repeat(4,minmax(0,1fr));gap:12px;padding:20px 32px 4px}
.r1-kpi-card{background:#f8fafc;border:1px solid var(--line);border-radius:10px;padding:13px 16px}
.r1-kpi-label{font-size:12px;color:#64748b;font-weight:500;margin-bottom:4px}
.r1-kpi-val{font-size:16px;font-weight:800;color:#0f172a;line-height:1.3;word-break:break-word}
.r1-kpi-sub{font-size:12px;color:#64748b;margin-top:4px;font-variant-numeric:tabular-nums}
h2{font-size:16.5px;font-weight:800;margin:28px 0 12px;padding:0 0 8px 0;
border:none;border-bottom:1.5px solid #0f172a;color:#0f172a;background:none;letter-spacing:.2px}
h3{font-size:14px;font-weight:700;margin:20px 0 8px;color:#1e293b}
.sub{color:var(--muted);font-size:12.5px}
.kv{display:grid;grid-template-columns:repeat(auto-fill,minmax(310px,1fr));gap:2px 24px;
margin:10px 0 14px;background:#ffffff;border:1px solid var(--line);border-radius:8px;padding:8px 16px}
.kv div{display:flex;gap:10px;padding:5px 0;border-bottom:1px dotted var(--line)}
.kv b{min-width:112px;color:#475569;font-weight:500}
.kv span{color:#0f172a;word-break:break-word}
table{border-collapse:collapse;width:100%;margin:10px 0 16px;font-size:13px;background:#ffffff}
th,td{padding:9px 11px;text-align:left;vertical-align:top;border:none;border-bottom:1px solid var(--line)}
thead th,th{background:#f1f5f9;color:#1e293b;font-weight:700;white-space:nowrap;font-size:12.5px;
border-top:1px solid #cbd5e1;border-bottom:1.5px solid #94a3b8;
-webkit-print-color-adjust:exact;print-color-adjust:exact}
td{color:#0f172a}
tbody tr:nth-child(even) td{background:#fcfcfd}
td.num{text-align:right;font-variant-numeric:tabular-nums}
.tablewrap{overflow-x:auto}
.sn{font-family:"Noto Sans Mono CJK SC",Consolas,Monaco,monospace;font-size:12.5px;font-variant-numeric:tabular-nums}
tr.dup td{background:#fef2f2}
td.dupcell{color:var(--fail);font-weight:700}
.duptag{display:inline-block;margin-left:8px;padding:1px 7px;border-radius:4px;
background:var(--fail);color:#fff;font-size:11px;font-weight:700;letter-spacing:.5px}
.verdict-bar{display:flex;flex-wrap:wrap;align-items:center;gap:14px 18px;margin:14px 0 10px;
padding:14px 18px;background:var(--card);border:1px solid var(--line);border-radius:10px}
.badge{display:inline-block;min-width:54px;text-align:center;padding:2px 10px;
border-radius:5px;font-weight:700;font-size:11.5px;letter-spacing:.6px;line-height:1.45;
-webkit-print-color-adjust:exact;print-color-adjust:exact}
.b-PASS{background:var(--pass-bg);color:var(--pass);border:1px solid var(--pass-bd)}
.b-FAIL{background:var(--fail-bg);color:var(--fail);border:1px solid var(--fail-bd)}
.b-WARN{background:var(--warn-bg);color:var(--warn);border:1px solid var(--warn-bd)}
.b-SKIP{background:var(--skip-bg);color:var(--skip);border:1px solid var(--skip-bd)}
table.check-table th:first-child{width:23%}
table.check-table th:nth-child(2){width:86px;text-align:center}
table.check-table td.ck-name{font-weight:700;color:#0f172a}
table.check-table td.ck-st{text-align:center;white-space:nowrap}
table.check-table td.ck-detail{color:#1e293b}
tr.result-row.r-FAIL td{background:#fff7f7}
tr.result-row.r-WARN td{background:#fffdf4}
.muted{color:var(--subtle)}
.chart{width:100%;height:auto;background:#fff;border:1px solid var(--line);border-radius:8px;margin:10px 0 14px}
.grid{stroke:#e2e8f0;stroke-width:1}
.axis{font-size:11px;fill:#64748b;font-family:sans-serif}
.legend{font-size:11px;fill:#1e293b;font-family:sans-serif}
details{margin:10px 0;border:1px solid var(--line);border-radius:8px;background:#ffffff}
summary{cursor:pointer;padding:9px 14px;font-weight:600;user-select:none;font-size:13px;color:#1e293b}
details>div{padding:0 14px 14px}
pre{background:#f8fafc;color:#1e293b;border:1px solid #cbd5e1;padding:12px;border-radius:6px;overflow-x:auto;
font-size:11.5px;line-height:1.45;max-height:460px;font-family:"Noto Sans Mono CJK SC",Consolas,Monaco,monospace}
.notice{padding:11px 14px;border-radius:8px;margin:12px 0;border:1px solid;font-size:13px}
.notice-warn{background:var(--warn-bg);border-color:#f59e0b;color:#78350f}
.notice-info{background:var(--cyan-soft);border-color:#67e8f9;color:#155e75}
footer{margin-top:36px;padding-top:14px;border-top:1px solid var(--line);
color:var(--subtle);font-size:12px;line-height:1.7}
.footer-row{display:flex;justify-content:space-between;align-items:baseline;flex-wrap:wrap;gap:6px 18px;margin-top:4px}
footer code{font-family:Consolas,Monaco,monospace;font-size:11.5px;background:var(--panel);
padding:1px 5px;border-radius:3px;color:var(--slate-800)}
@media screen and (max-width:860px){
  .r1-hero-row{flex-direction:column;align-items:flex-start}
  .r1-hero-cards{flex-wrap:wrap}
  .r1-kpi-grid{grid-template-columns:repeat(2,minmax(0,1fr))}
}
@media screen and (max-width:640px){
  body{padding:0 0 40px}
  .wrap{border-radius:0;border:none;box-shadow:none}
  header.r1-header{padding:18px 16px 16px}
  .r1-summary-strip,.r1-kpi-grid,.r1-body{padding-left:16px;padding-right:16px}
  .r1-kpi-grid{grid-template-columns:minmax(0,1fr)}
  header.r1-header .sub{overflow-wrap:anywhere;word-break:break-word}
  .r1-hero-cards{flex-direction:column}
  .kv{grid-template-columns:minmax(0,1fr)}
}
@page{size:A4;margin:12mm 10mm}
@media print{
  body{background:#fff;font-size:10pt;padding:0}
  .wrap{border:none;box-shadow:none;border-radius:0;max-width:none;overflow:visible}
  header.r1-header{border-radius:6px;padding:15px 18px 13px}
  /* 打印布局不依赖 flex gap 与 CSS Grid minmax(0,1fr)，改用 table 与显式外边距避免叠字与卡片竖堆。 */
  .r1-hero-row{display:table;width:100%;table-layout:fixed}
  .r1-hero-main{display:table-cell;vertical-align:middle;padding-right:14px}
  .r1-eyebrow{display:block;margin-bottom:7px;line-height:1.4}
  .r1-scope-pill{display:inline-block;margin-right:12px;padding:2px 9px;vertical-align:middle;font-size:10.5px}
  .r1-scope-pill b{margin-left:5px}
  .company{display:inline-block;vertical-align:middle;font-size:11px}
  header.r1-header h1{font-size:20px;margin:0 0 8px;line-height:1.25}
  header.r1-header .sub{display:block;font-size:11px;line-height:1.65;margin-top:2px}
  header.r1-header .sub > span{display:inline-block;margin-right:14px}
  .r1-hero-cards{display:table-cell;width:216px;vertical-align:middle;text-align:right}
  .verdict{display:block;width:100%;min-width:0;padding:9px 12px;border-radius:8px;box-sizing:border-box}
  .verdict-main{font-size:21px;letter-spacing:2px}
  .verdict-sub{font-size:10.5px;margin-top:2px}
  .r1-qr-card{display:table;width:100%;min-width:0;max-width:216px;table-layout:fixed;margin-top:8px;
    padding:7px 10px;border-radius:8px;box-sizing:border-box;text-align:left}
  .qr-box{display:table-cell;width:50px;vertical-align:middle;background:transparent;padding:0;border-radius:0}
  .qr-svg{width:44px;height:44px}
  .r1-qr-card .qr-svg{display:block;background:#ffffff;padding:3px;border-radius:5px;box-sizing:content-box}
  .r1-qr-meta{display:table-cell;vertical-align:middle;padding-left:10px;padding-right:2px;
    min-width:0;overflow-wrap:anywhere;word-break:break-all}
  .r1-qr-title{font-size:9.5px;line-height:1.3;margin-bottom:3px;white-space:nowrap}
  .r1-share-pill,.r1-share-url{font-size:8.5px;line-height:1.35;max-width:100%;min-width:0;
    overflow-wrap:anywhere;word-break:break-all}
  .r1-share-pill code,.r1-share-url code{font-size:8.5px;line-height:1.35;display:block;max-width:100%;
    white-space:normal;overflow-wrap:anywhere;word-break:break-all}
  .r1-summary-strip{display:table;width:100%;table-layout:auto;padding:8px 18px;font-size:11px;box-sizing:border-box}
  .r1-summary-strip > div{display:table-cell;vertical-align:baseline}
  .r1-summary-counts{text-align:right;padding-left:14px;font-size:10.5px;white-space:nowrap}
  .r1-kpi-grid{display:table;width:100%;table-layout:fixed;border-collapse:separate;
    border-spacing:8px 0;padding:10px 10px 2px;margin:0;box-sizing:border-box}
  .r1-kpi-card{display:table-cell;width:25%;vertical-align:top;padding:9px 11px;border-radius:8px;
    box-sizing:border-box}
  .r1-kpi-label{font-size:9.5px;margin-bottom:3px}
  .r1-kpi-val{font-size:12.5px;line-height:1.25;word-break:break-word}
  .r1-kpi-sub{font-size:9.5px;margin-top:3px;line-height:1.35}
  .r1-body{padding:10px 18px 0}
  thead{display:table-header-group}
  tr,.chart,.result-row,details,.verdict-bar,.r1-kpi-card{break-inside:avoid;page-break-inside:avoid}
  h2,h3{break-after:avoid;page-break-after:avoid}
  .verdict-bar{display:block}
  .result-row{display:block}
  tr.result-row{display:table-row}
  .kv{display:block;padding:6px 12px}
  .kv div{display:block}
  .kv b{display:inline-block;min-width:138px;padding-right:10px}
  details:not([open]) > *:not(summary){display:none !important}
  details:not([open]) > summary::after{
    content:"  (full output in accompanying .html)";font-weight:400;
    color:var(--muted);font-size:11px}
  pre{white-space:pre-wrap;word-break:break-all;overflow:visible;max-height:none}
  .tablewrap{overflow:visible}
  table{table-layout:fixed;font-size:8pt}
  th,td{padding:4px 5px;white-space:normal;overflow-wrap:break-word;word-break:break-all}
  thead th,th{background:#f1f5f9;color:#1e293b;border-top:1px solid #cbd5e1;border-bottom:1.5px solid #94a3b8;
    font-size:7.5pt;white-space:normal;overflow-wrap:break-word;word-break:break-word}
}
"""

EN_SCOPE = {
    "full": "Full Burn-in Test",
    "cpu": "CPU Dedicated Test",
    "mem": "Memory Dedicated Test",
    "gpu": "GPU Dedicated Test",
    "disk": "Disk Dedicated Test",
    "info": "Hardware Inventory Only",
}

EN_SCOPE_COVER = {
    "full": None,
    "cpu": "This run only stress-tested and validated the <b>CPU</b>. Memory, disks, and GPUs were not burn-in tested; this report makes no reliability claim on those components.",
    "mem": "This run only stress-tested <b>Memory</b> and checked ECC counters. CPU, disks, and GPUs were not burn-in tested; this report makes no reliability claim on those components.",
    "gpu": "This run only stress-tested and diagnosed <b>GPUs</b>. CPU, memory, and disks were not burn-in tested; this report makes no reliability claim on those components.",
    "disk": "This run only stress-tested <b>Disks</b> and checked SMART counters. CPU, memory, and GPUs were not burn-in tested; this report makes no reliability claim on those components.",
    "info": "This run performed <b>no burn-in stress testing</b>; it only collected hardware inventory and ran configuration checks. This document is an inventory snapshot and <b>cannot be used as a factory acceptance pass</b>.",
}

EN_PROFILE = {
    "QUICK": "Quick",
    "STANDARD": "Standard",
    "EXTENDED": "Extended",
    "LONG": "Long",
    "SOAK": "Soak",
    "ENDURANCE": "Endurance",
    "INVENTORY": "Inventory Only",
}

EN_COL_MAP = {
    # System
    "整机厂商": "System Manufacturer", "整机型号": "Product Name", "整机序列号": "System Serial",
    "主板厂商": "Board Manufacturer", "主板型号": "Board Model", "主板序列号": "Board Serial",
    "机箱序列号": "Chassis Serial", "FRU 序列号": "FRU Serial", "BMC IP": "BMC IP",
    "机箱类型": "Chassis Type", "BIOS 厂商": "BIOS Vendor", "BIOS 版本": "BIOS Version",
    "BIOS 日期": "BIOS Date",
    # CPU
    "插槽": "Socket", "型号": "Model", "厂商": "Manufacturer", "物理核心": "Cores",
    "线程数": "Threads", "最大频率": "Max Speed", "当前频率": "Current Speed", "状态": "Status",
    "逻辑处理器": "Logical CPUs", "每核线程": "Threads/Core", "每路核心": "Cores/Socket",
    "物理插槽": "Sockets", "NUMA 节点": "NUMA Nodes", "架构": "Architecture",
    "L3 缓存": "L3 Cache", "虚拟化": "Virtualization", "功耗上限": "Power Limit",
    "功耗上限 (TDP)": "Power Limit (TDP)", "配置功耗上限": "Configured Power Limit",
    # Memory
    "插槽位置": "Slot", "容量": "Capacity", "类型": "Type", "频率": "Speed",
    "颗粒/型号": "Part Number", "序列号": "Serial Number", "Rank": "Rank",
    "装机容量": "Installed Capacity", "系统识别容量": "OS Visible Capacity",
    "槽位": "Slot", "生产日期": "Manufactured", "ECC": "ECC", "运行频率": "Configured Speed",
    "标称频率": "Rated Speed",
    # Disk
    "设备": "Device", "固件": "Firmware", "接口": "Interface", "介质": "Media",
    "当前温度": "Temperature", "SMART健康": "SMART Health", "本次压测": "Stressed",
    # RAID
    "控制器": "Controller", "控制器自报": "Controller Self-ID", "固件版本": "Firmware Version",
    "逻辑盘": "Virtual Drives",
    # Network
    "接口名": "Interface", "MAC 地址": "MAC Address", "驱动": "Driver", "总线地址": "PCI Address",
    "协商速率": "Link Speed", "双工": "Duplex", "链路状态": "Link State", "IP 地址": "IP Address",
    "默认网关": "Gateway", "连通性测试": "Connectivity",
    # GPU
    "显存": "Memory", "BIOS版本": "VBIOS", "驱动版本": "Driver Version",
    "PCIe最大代数": "PCIe Max Gen", "PCIe链路": "PCIe Link", "GSP固件": "GSP Firmware",
    "InfoROM映像": "InfoROM Image", "PCI地址": "PCI BDF", "驱动状态": "Driver State",
    # PSU
    "位置": "Location", "额定功率": "Max Power", "交流输入": "AC Input",
    # Misc
    "部件": "Component", "位置 / 型号": "Location / Model", "版本": "Version",
    "分组": "Group", "指标": "Metric", "数值": "Value", "项目": "Item", "实测值": "Measured",
    "测试项": "Workload", "目标": "Target", "读带宽": "Read BW", "读IOPS": "Read IOPS",
    "写带宽": "Write BW", "写IOPS": "Write IOPS", "错误数": "Errors",
    "硬盘": "Disk", "测试口径": "Caliber", "顺序读带宽": "Seq Read BW", "顺序写带宽": "Seq Write BW",
    "物理 CPU": "Physical CPU", "峰值温度": "Peak Temp", "平均温度": "Avg Temp",
    "内存位置": "DIMM Location", "可纠正错误（测前）": "CE (Pre)", "可纠正错误（测后）": "CE (Post)",
    "不可纠正错误（测前）": "UE (Pre)", "不可纠正错误（测后）": "UE (Post)", "本轮新增": "Delta",
    "重分配扇区": "Reallocated", "待处理扇区": "Pending", "不可修正错误": "Uncorrectable",
    "接口 CRC 错误": "CRC Errors", "介质错误": "Media Errors",
}

EN_VAL_MAP = {
    "正常": "OK",
    "异常": "Fault",
    "未接入": "No AC",
    "在位": "Present",
    "未在位": "Not Present",
    "已安装": "Populated",
    "未安装": "Not Installed",
    "已启用": "Enabled",
    "已禁用": "Disabled",
    "已连接": "Connected",
    "未连接": "Disconnected",
    "固态盘": "SSD",
    "机械盘": "HDD",
    "阵列卡逻辑盘": "RAID Logical",
    "阵列卡直通": "RAID Passthrough",
    "阵列卡": "RAID",
    "是": "Yes",
    "否": "No",
    "未配置": "None",
    "未提供": "Not Provided",
    "BIOS 未上报": "Not Reported by BIOS",
    "BIOS 未填写": "Not Set in BIOS",
    "驱动未识别": "Driver Unrecognized",
    "已由驱动识别": "Driver Active",
    "PCI 可见，驱动未识别": "PCI Visible, Unbound",
    "PCIe 总线掉线": "PCIe Bus Lost",
    "固件启动失败": "Firmware Init Failed",
    "适配器初始化失败": "Adapter Init Failed",
    "驱动版本不匹配": "Driver Mismatch",
    "初始化告警": "Init Warning",
    "固件历史错误记录（BERT）": "Firmware Historical Error Record (BERT)",
    "平台未提供温度读数": "Platform did not report temperature",
    "不参与判定（本机管理控制器提供的虚拟网口）": "Excluded (BMC Virtual NIC)",
    "已连通": "Reachable",
    "未连接链路（未接网线）": "No Link (Unplugged)",
    "链路已连接，但未获取到 DHCP 地址": "Link Up, No DHCP",
    "已获取地址，但 DHCP 未下发网关": "IP Assigned, No Gateway",
    "已获取地址，但 ping 网关不通": "IP Assigned, Gateway Unreachable",
    "未测试（当前测试环境不具备该项检测条件）": "Not Tested (Environment)",
}


VALID_CLOCK_QUALITIES = frozenset(("synced", "rtc", "valid"))


def is_clock_invalid(meta, manifest=None):
    """Return True only when the run clock is invalid, suspect, or undated."""
    meta = meta or {}
    manifest = manifest or {}
    if str(meta.get("clock_suspect") or "").strip().lower() in ("1", "true", "yes"):
        return True
    q = str(meta.get("clock_quality") or manifest.get("clock_quality") or "").strip().lower()
    if q:
        return q not in VALID_CLOCK_QUALITIES
    stamp = str(meta.get("run_stamp") or "").strip().lower()
    if stamp.startswith("undated_"):
        return True
    return False


def normalize_lang(lang):
    s = str(lang or "zh").strip().lower()
    return "en" if s.startswith("en") else "zh"


def translate_key(k, lang):
    if lang != "en":
        return k
    return EN_COL_MAP.get(k, k)


def translate_val(v, lang):
    if lang != "en" or v is None:
        return v
    s = str(v)
    if s in EN_VAL_MAP:
        return EN_VAL_MAP[s]
    if s.startswith("阵列卡 PD"):
        return "RAID PD" + s[len("阵列卡 PD"):]
    if s.startswith("第 ") and s.endswith(" 颗"):
        return "CPU " + s[2:-2]
    return s
