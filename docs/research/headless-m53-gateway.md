# 第 5 版 M5.3：无头权威空房休眠/按需唤醒网关与点卡 Token 部署指南（D112）

> **实现文件**：[`tools/headless/token_store.py`](../../tools/headless/token_store.py)、[`tools/headless/room_gateway.py`](../../tools/headless/room_gateway.py)、[`tests/test_room_gateway.py`](../../tests/test_room_gateway.py)  
> **运行依赖**：纯 Python 3.10+ 标准库（`sqlite3`、`http.server.ThreadingHTTPServer`、`urllib.request`、`hashlib`、`secrets`），零第三方包，跨 Windows / Linux。  
> **合规红线**：始终保持 **BYO 正版目录模式**（由宿主自行挂载正版 `Hades II\Ship`），绝不打包、修改或去壳 `Hades2.exe` / `.bind`，绝不触碰真实 `Saved Games\Hades II`。

---

## 1. 架构概览

```text
房主客户端 / 控制页                    队友客户端
  │ POST /api/rooms/wake                │ GET /api/join/<joinCode>
  │ (Bearer h2t_tk_... 或 --no-billing) │ (仅返回 endpoint / Steam Lobby，不泄露房主 Token)
  ▼                                     ▼
┌─────────────────────────────────────────────────────────────────────────┐
│  RoomGateway (tools/headless/room_gateway.py, ThreadingHTTPServer)     │
│  ├─ TokenStore (SQLite WAL): 仅存 SHA-256(token)、单 Token 互斥租约、   │
│  │  分钟级扣点、<=5min 提醒、0min 硬止损、订单号挂失补发               │
│  ├─ PortAllocator + 并发唤醒合并 (In-flight Coalescing)                 │
│  ├─ 后台巡检线程: 轮询权威 /api/status (onlineSeats/onlineCount)        │
│  │  连续 idle_sleep_seconds(300s) 无人 或 余额归零 ->                   │
│  │  POST /api/cmd {"cmd":"h2tsave now"} -> 原子归档 .cur/.prev -> 停机  │
│  └─ ProcessBackend: LaunchAuthorityBackend (launch_authority.ps1/Wine) │
│                     MockProcessBackend (离线全测 & 本地干跑)            │
└─────────────────────────────────────────────────────────────────────────┘
        │ 按房间隔离目录与端口 (H2T_INSTANCE_ID / H2T_SAVED_GAMES_DIR)
        ▼
  <data_root>/rooms/<room_id>/
    ├─ saved_games/                   # H2T_SAVED_GAMES_DIR（禁止指向真实 Saved Games）
    ├─ profile/Hades2Together/        # USERPROFILE -> h2tsave.cur / h2tsave.prev
    └─ archive/                       # 休眠时原子复制 + SHA-256 manifest.json 校验备份
```

### 核心安全与防刷单保障
1. **无账号点卡、后端仅存哈希**：Token 格式为 `h2t_tk_<高熵随机串>`，明文仅在签发或补发时返回一次；SQLite 内只持久化 `SHA-256(token)`，即使数据库泄露也无法反推出可用明文。
2. **单 Token 互斥防双开**：同一 Token 同一时刻最多绑定 1 个 `active_room_id`。并发 10 路唤醒会自动合并（只拉起 1 个进程）；已运行状态下重复唤醒直接返回当前房间信息支持断线重连。
3. **预付费硬止损**：余额 `<= 5 分钟` 写入 `low_balance_alert` 告警并在接口返回 `lowBalanceWarning: true`；归零瞬间立即触发 `h2tsave now` 原子落盘并优雅停机（状态转 `quota_exhausted`），二次唤醒返回 HTTP `402`，杜绝后付费刷爆云账单。
4. **房主 Token 与队友入房码分离**：每次唤醒签发短期 8 位随机 `joinCode`，队友经 `GET /api/join/<joinCode>` 只能拿到 `endpoint`、`steamLobbyId`、`region` 与 `roomId`，永远拿不到房主 Token、余额或内部运维 `webPort`。
5. **凭外部订单号挂失补发**：`reissue_by_order(order_id)` 原子作废旧 Token 哈希，并将剩余分钟数、默认房间目录及活跃租约无缝迁移至新 Token。

---

## 2. HTTP JSON API 参考

| 方法与路径 | 鉴权 | 说明 |
| :--- | :--- | :--- |
| `GET /api/health` | 公开 | 返回节点地域 `region`、`nodeId`、`billingMode`、`activeRooms`、`maxActiveRooms`、`availableSlots`、`capacityFull` 与近期低余额告警，供客户端就近测速选区 |
| `POST /api/rooms/wake` | 点卡模式需 `token` 或 `Authorization: Bearer <token>`；`--no-billing` 模式仅需 `roomId` | 按需唤醒（并发自动合并）。可选传 `roomId`、`steamLobbyId`。就绪后返回 `{ok, roomId, state:"running", endpoint, playerPort, webPort, joinCode, region, remainingMinutes, lowBalanceWarning, reused}` |
| `GET /api/rooms` | 节点公开摘要（不含 Token） | 列出当前节点所有活跃/休眠房间状态 |
| `GET /api/rooms/<roomId>` | 节点公开摘要（不含 Token） | 查询指定房间运行状态、在线席位、空闲秒数、剩余分钟数及最近一次存档归档清单 |
| `POST /api/rooms/<roomId>/sleep` | 点卡模式需房主 `token` 或 `X-Admin-Key`；免计费模式开放 | 主动触发 `h2tsave now` 落盘、归档 `.cur`/`.prev`、优雅停机、回收端口与租约并结算扣点 |
| `GET /api/join/<joinCode>` | 公开（短期有效） | 队友凭入房码查询连接端点 `{ok, joinCode, roomId, state:"running", endpoint, steamLobbyId, region, expiresAt}`；房间休眠或过期后返回 `404` |
| `POST /api/admin/tokens/issue` | `X-Admin-Key`（需配置 `--admin-key`） | 签发新点卡 Token：`{"minutes": 180, "orderId": "ORD-001", "lowBalanceThresholdMinutes": 5}` |
| `POST /api/admin/tokens/reissue` | `X-Admin-Key` | 按 `orderId` 挂失补发：`{"orderId": "ORD-001"}` |
| `GET /api/admin/tokens/audit` | `X-Admin-Key` | 查询扣点与租约审计流水（支持 `?tokenId=...&roomId=...&limit=100`） |

### 常见错误码
- `400 bad_request`：非法 JSON 或非法 `roomId`（仅允许 `1..48` 位 `[A-Za-z0-9._-]`）。
- `401 invalid_token` / `token_revoked`：Token 无效或已挂失作废。
- `402 quota_exhausted`：Token 余额归零（硬止损拒绝唤醒）。
- `403 forbidden`：非房间所属 Token 尝试操作他人房间。
- `503 capacity_exceeded`：已达本机 `max_active_rooms` 并发上限。

---

## 3. Token 账本离线 CLI 用法

```powershell
# 1. 签发 180 分钟点卡（绑定外部订单号，明文仅此一次打印）
python tools/headless/token_store.py --db D:\h2t-gw\tokens.sqlite3 issue --minutes 180 --order-id WX202612040001

# 2. 按外部订单号查询余额与状态（不暴露明文）
python tools/headless/token_store.py --db D:\h2t-gw\tokens.sqlite3 inspect --order-id WX202612040001

# 3. 玩家丢失 Token 时凭订单号挂失补发（旧 Token 立即作废，余额无缝转移）
python tools/headless/token_store.py --db D:\h2t-gw\tokens.sqlite3 reissue --order-id WX202612040001

# 4. 查看扣点与租约审计流水
python tools/headless/token_store.py --db D:\h2t-gw\tokens.sqlite3 audit --limit 50
```

---

## 4. 部署示例

### 场景 A：国内深圳 / 杭州无卡 Windows 轻量云（4C8G，点卡 Token 模式）

适合腾讯云/阿里云轻量应用服务器（深圳 `cn-shenzhen`、杭州 `cn-hangzhou`，4 vCPU / 8 GB RAM，无 GPU，配 M5.2 WARP + Null-Render/Null-Texture `d3d12.dll` 与 BYO 正版 `Hades II\Ship` 目录）：

```powershell
# 建议用 NSSM / Windows 任务计划程序守护运行
# 单机 4C8G 设 --max-active-rooms 6，预留 OS 与单实例 Steam 客户端内存余量
python tools/headless/room_gateway.py `
  --host 0.0.0.0 `
  --port 8780 `
  --public-host 119.29.x.x `
  --web-bind 127.0.0.1 `
  --data-root D:\h2t-gateway-data `
  --region cn-shenzhen `
  --node-id tencent-sz-01 `
  --require-token `
  --max-active-rooms 6 `
  --idle-sleep-seconds 300 `
  --player-port-start 27800 `
  --player-port-end 27820 `
  --web-port-start 28800 `
  --web-port-end 28820 `
  --ship-dir "C:\Games\Hades II\Ship" `
  --admin-key "<高熵管理密钥，仅内网/支付回调访问>"
```

- **防火墙放行**：仅对外开放网关端口 `8780/TCP`（建议前置 HTTPS 反向代理）与玩家联机端口段 `27800-27820/TCP`；权威运维端口 `28800-28820` 严格绑定 `127.0.0.1` 不对外暴露。
- **杭州节点**：将 `--region cn-hangzhou --node-id aliyun-hz-01 --public-host <杭州公网IP>` 替换即可，客户端通过并发请求多节点 `GET /api/health` 测 RTT 与 `availableSlots` 自动择优选区。

### 场景 B：海外多区节点（香港 / 美中 / 欧洲）+ 分时启停降本

对于晚间活跃的固定亲友/海外区节点（`cn-hongkong`、`us-central1`、`eu-west1`），可在 Linux（Wine/Proton + `Xvfb` + Lavapipe + BYO 只读卷）或 Windows 云主机上结合分时启停降低非高峰小时费：

```bash
# Linux BYO 节点启动示例（以美中节点为例，需提前启动 Xvfb :99）
export DISPLAY=:99
export WINEDLLOVERRIDES="d3d12=n,b"
python3 tools/headless/room_gateway.py \
  --host 0.0.0.0 \
  --port 8780 \
  --public-host us-central.example.com \
  --web-bind 127.0.0.1 \
  --data-root /var/lib/h2t-gateway \
  --region us-central1 \
  --node-id gcp-us-central1-a \
  --require-token \
  --max-active-rooms 6 \
  --idle-sleep-seconds 300 \
  --ship-dir /mnt/byo-hades2/Ship
```

**分时安全停机钩子（cron / 云厂商定时关机脚本）**：
- 关机前发送 `SIGINT`/`SIGTERM` 给 `room_gateway.py`：`main()` 的 `finally` 会自动对所有活跃房间执行 `sleep_room(reason="gateway_shutdown")`，确保逐房完成 `h2tsave now` + `archive/` SHA-256 归档与精确扣点后再退出。
- 示例 cron（仅当 `activeRooms == 0` 时允许凌晨 04:00–10:00 关机，避免打断通宵局）：

```bash
# 每 15 分钟检查：若处于低峰窗口且无活跃房间，则安全停止实例（配合云 API 定时开机）
*/15 4-9 * * * curl -sf http://127.0.0.1:8780/api/health | python3 -c "import json,sys; d=json.load(sys.stdin); sys.exit(0 if d['activeRooms']==0 and d['wakingRooms']==0 else 1)" && systemctl stop h2t-gateway && shutdown -h now
```

### 场景 C：亲友团 / 玩家闲置主机自建免计费模式（`--no-billing`）

无需 Token 账本，直接按自定义房号唤醒与 5 分钟空房自动休眠：

```powershell
python tools/headless/room_gateway.py `
  --host 0.0.0.0 `
  --port 8780 `
  --public-host 192.168.1.50 `
  --data-root D:\h2t-friends-data `
  --region home-lan `
  --no-billing `
  --max-active-rooms 4 `
  --idle-sleep-seconds 300 `
  --ship-dir "C:\Program Files (x86)\Steam\steamapps\common\Hades II\Ship"
```

唤醒房间示例：

```powershell
Invoke-RestMethod -Method Post -Uri http://127.0.0.1:8780/api/rooms/wake `
  -ContentType 'application/json' -Body '{"roomId":"friday_coop"}'
```

### 场景 D：纯离线本地验证（`--mock-backend`，零游戏进程）

```powershell
python tools/headless/room_gateway.py --data-root C:\Temp\h2t-mock-gw --no-billing --mock-backend --region local-dev
```

---

## 5. 离线测试验证

```powershell
python -m unittest tests/test_room_gateway.py tests/test_headless_launcher.py -v
```
