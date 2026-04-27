# RDMA Single-Host File Transfer

本项目支持单机环境下通过 RDMA（默认优先 SIW iWARP，失败时回退到 RXE Soft-RoCE）发送大文件，并抓包统计 `RDMA Write`（iWARP）报文。

## 架构说明（避免概念混淆）

本仓库当前有两条可对照的路线：

- `rdma/` 主路径：内核态 RDMA 路线（RXE/SIW 由内核 RDMA 栈承载，用户程序通过 verbs/cm 使用）
- `dpdk/` 子路径：用户态数据面路线（DPDK + 软件 RoCE，用于对照实现）

说明：

- `dpdk/` 路线强调“用户态数据面”，并不等价于“端到端天然零拷贝”。
- 团队讨论时建议统一使用“内核态 RDMA 路线 vs 用户态 DPDK 路线”这个表述。

## 目录约定

- 源文件目录：`data/client`
- 接收文件目录：`data/server`
- 抓包和日志目录：`output`
- 可执行文件目录：`bin`

## 方式 1：执行传输并实时查看进度

### 1) 启动 1G 传输

在终端 A 执行：

```bash
cd /home/xugang/rdma/rdma
sudo ./run_1g_transfer.sh
```

排障模式（会强制清理残留并打印每一步耗时）：

```bash
cd /home/xugang/rdma/rdma
sudo ./run_1g_transfer.sh --diagnose
```

可选：限制发送阶段超时秒数（默认 600）：

```bash
cd /home/xugang/rdma/rdma
sudo TRANSFER_TIMEOUT=120 ./run_1g_transfer.sh --diagnose
```

说明：
- 脚本会自动准备 netns/veth，优先创建 SIW 链路。
- 如果 `data/client/movie_1g.bin` 不存在，会自动生成 1G 测试文件。
- 传输完成后会输出：
  - 源/接收文件 MD5
- `RDMA Write` 报文数量（按 `iwarp_rdma.opcode == 0` 统计）

### 2) 实时查看进度

在终端 B 执行：

```bash
watch -n 1 'ls -lh /home/xugang/rdma/rdma/data/server/movie_1g.recv.bin /home/xugang/rdma/rdma/output/movie_1g.pcap 2>/dev/null'
```

说明：
- 每秒刷新一次。
- `movie_1g.recv.bin` 持续增大表示接收进度正常。
- `movie_1g.pcap` 持续增大表示抓包进行中。

### 3) 可选：查看运行日志

```bash
tail -f /home/xugang/rdma/rdma/output/movie_1g_client.log /home/xugang/rdma/rdma/output/movie_1g_server.log
```

## 一键执行（Make）

也可以使用：

```bash
cd /home/xugang/rdma/rdma
make transfer-1g
```
