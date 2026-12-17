# 报销记账 App —— 功能开发需求文档（FRD）

- 版本：v1.0
- 日期：2026-12
- 定位：**用途一（练手 / 作品集 / 展示「独立交付能力」）**，不是商业上线产品。
- 一句话：拍照/分享/语音把账单记进去，AI 自动识别填表，超过红线自动挂起等管理员批准，能「大白话问账」出图表，支持 AA 分账；配一个电脑网页后台做审批和导出。

---

## 0. 目标与非目标（先把边界划死）

**目标（这个项目要证明什么）**
1. 一个人能在 3–4 周内，从 0 到可演示地交付一个「移动端 + 网页后台 + AI 后端 + 审批闭环」的完整产品。
2. 证明三件事：结构化输出（AI 不会乱填）、人机审批（超额自动挂起）、多端独立交付（不依赖运维团队）。
3. 产出可复用的作品：一段 5 分钟演示 + 一个 README + 一份这份文档。

**非目标（明确不做，防止范围爆炸）**
- 不做税局接口、不做发票真伪鉴伪、不代报税（个人开发者也拿不到接口）。
- 不做企业级多部门/多角色权限、不做财务打款、不做对公账户。
- 不做复杂的 OCR 版面模板引擎（用多模态大模型直接读图）。
- 不在中国区做生产级推送（FCM 在国内不可靠，演示用实时推送即可）。

---

## 1. 技术选型（全部 2026-12 可商用）

| 层 | 选型 | 理由 | 备选 |
|---|---|---|---|
| 移动端 | Flutter 3.44（Android + iOS） | 你熟练；2026 已成熟，Impeller 默认 | 无 |
| 网页后台 | React 18 + TypeScript + Vite + Tailwind CSS + shadcn/ui | 你熟练；shadcn/ui 是 2026 后台标配 | Next.js |
| 后台图表 | Recharts | 声明式、够用 | ECharts |
| AI 后端 | Python 3.12 + FastAPI + **Pydantic AI v2.12** + Pydantic v2 | 结构化输出 + deferred tools（人机审批）是你的核心亮点 | LangGraph |
| 后端部署 | **Google Cloud Run（首选）或 Railway / Fly.io** | Pydantic AI 是普通 Python 对象，需要完整 Python 进程；Workers 跑不动 `pydantic-core` | Railway 有官方 Pydantic AI 模板 |
| 数据库 / 认证 / 实时 | **Supabase（PostgreSQL + Auth + Realtime）** | 账单/审批/分账是关系型数据；SQL 聚合做问账和报表最强；2026 独立开发默认 | Firebase（见 §10） |
| 文件存储 | **Cloudflare R2**（S3 兼容） | 无出站流量费，存发票图/PDF 最省钱 | Supabase Storage |
| 前端托管 | **Cloudflare Pages** | 免费、全球 CDN | Vercel |
| 大模型（识图/结构化） | 多模态模型（Gemini 2.5 Flash 或 GPT-4o-mini） | 直接读发票版面，不靠脆弱的坐标模板 OCR | 先跑云 OCR 再喂文本 |
| 语音记账 | 系统语音识别（speech_to_text） + LLM 抽取 | 普通话识别免费且够用 | 讯飞/Whisper |
| 推送（MVP） | Supabase Realtime（应用内实时） | 免去 FCM 国内不可靠的问题，演示够用 | 生产版上 FCM + APNs |
| 离线存储 | drift（SQLite）+ 系统文件目录 | 断网先存本地，联网自动传 | Hive |

> **关键纠正**：你 PRD 里写「后台大腦用 Python + Cloudflare」。技术上成立的做法是拆开——**Python（FastAPI + Pydantic AI）部署在 Cloud Run / Railway / Fly.io，Cloudflare 只负责 R2（存图）、Pages（托管后台）、CDN 和域名**。别硬把 Pydantic AI 塞进 Cloudflare Workers，那会撞上内存、CPU 和 `pydantic-core`（Rust）不兼容的墙。

---

## 2. 系统架构（请求流）

```
手机 App (Flutter)
   │  拍照/相册/分享/语音
   ▼
[本地离线队列 drift] ──(联网)──▶  Python 后端 (FastAPI + Pydantic AI, 部署在 Cloud Run)
                                     │
                                     ├─ 多模态 LLM 识别 → Pydantic 结构化输出
                                     ├─ 确定性代码校验（金额 Decimal / 去重 / 阈值）
                                     ├─ 超限 → 写入 approvals 表 → 状态机挂起
                                     ├─ 图片上传 R2（后端签发预签名 URL）
                                     ├─ 数据读写 Supabase(Postgres)
                                     └─ Supabase Realtime 广播状态变化
                                                     │
网页后台 (React, Cloudflare Pages) ◀── 同一套 API ──┘
                                                     │
                                          手机端收到实时通知
```

要点：
- **后端是唯一信任边界**：LLM 只负责「认字 + 填字段」，金额合法性、去重、阈值、审批决策全部由确定性 Python 代码判断。
- **图片走 R2 私有桶 + 预签名 URL**，客户端不直接持有存储密钥。
- **状态机是唯一事实来源**：`bills.status` + `approvals.status` 决定卡片颜色，实时订阅同步两端。

---

## 3. 数据模型（Supabase / PostgreSQL）

| 表 | 关键字段 | 说明 |
|---|---|---|
| `profiles` | id, email, display_name, role(`user`/`admin`), avatar_url | 用户；「管理员」就是 role=admin 的普通用户 |
| `categories` | id, name, icon, is_default, owner_id | 分类（餐饮/交通/办公…），默认分类 + 用户自定义 |
| `bills` | id, owner_id, category_id, merchant_name, amount(decimal), bill_date, status, note, source, is_split, dedup_hash | 账单主表；status ∈ `draft`/`pending_approval`/`approved`/`rejected` |
| `receipts` | id, bill_id, storage_key, file_type, ocr_raw(json), model_name, model_version | 原始票据 + 识别留痕（审计用） |
| `approvals` | id, bill_id, requester_id, approver_id, threshold, reason, status, decided_at, comment | 审批流水；超限才产生 |
| `splits` | id, bill_id, payer_id, member_id, amount, status(`pending`/`settled`) | AA 分账 / 待收款 |
| `settings` | owner_id, threshold_amount, enabled | 用户自己的红线（默认 500） |
| `messages` | id, user_id, role, content, card_payload(json) | 问账对话（可选，做「聊天式」观感） |
| `notification_tokens` | id, user_id, platform, token | 生产版推送预留 |

金额统一用 PostgreSQL `numeric(12,2)`（等价 Python `Decimal`），**绝不用 float**。

---

## 4. 功能与页面清单

### 4.1 移动端（Flutter，10 个页面）

#### P1 登录 / 注册
- 元素：邮箱 + 密码、登录按钮、第三方登录（演示可用 Google/GitHub OAuth，或内置演示账号）。
- 技术：`supabase_flutter` Auth；登录后缓存 session。
- 验收：登录后进首页；`admin` 账号能看到「审批中心」入口。

#### P2 首页（记账主页）
- 元素：本月支出汇总卡；四个入口按钮【拍照记账】【相册批量】【导入电子发票】【🎙 按住说话】；离线队列状态条（「有 3 张待同步」）；最近 10 条账单流。
- 技术：`go_router` 路由；`fl_chart` 汇总卡；`connectivity_plus` 判断网络；`drift` 读本地队列。
- 验收：断网时状态条出现，联网后消失。

#### P3 拍照页
- 元素：相机取景、快门、拍完预览、重拍/使用、上传进度。
- 技术：`camera` 插件；权限处理（`permission_handler`）。
- 验收：拍照 → 预览 → 上传 → 跳转确认卡片。

#### P4 相册批量页
- 元素：多选网格（最多 10 张）、已选计数、批量提交。
- 技术：`image_picker`（`pickMultipleMedia`）。
- 验收：一次选 10 张，后端排队识别，逐张生成确认卡片。

#### P5 分享导入落地页
- 元素：显示来源文件（PDF/图片）、文件名、确认导入按钮。
- 技术：`receive_sharing_intent` 接收微信/支付宝「用其他应用打开」分享进来的文件；`file_picker` 作为兜底。
- 验收：从微信把电子发票 PDF 分享进来，本页能识别并继续。

#### P6 识别确认卡片（聊天式，四种状态）
- 元素：
  - 白色卡片（≤ 红线）：店名 / 金额 / 分类 / 日期 + 【确认无误】【改一下】。
  - 黄色卡片（> 红线）：同信息 + 「金额超过 500，已发管理员审批」。
  - 绿色卡片：审批通过后回显「已入账」。
  - 红色卡片：识别失败/金额非法，提示手动补全。
- 技术：卡片组件复用；状态由 `bills.status` 驱动；实时订阅自动变色。
- 验收：拍一张 320 发票 → 白卡；拍一张 800 发票 → 黄卡；管理员同意后 → 绿卡。

#### P7 手动编辑 / 纠错页
- 元素：金额（数字键盘，Decimal 输入）、分类下拉、日期选择、备注。
- 技术：表单校验（金额 > 0、日期合法）。
- 验收：AI 识别错金额，能手工改对再提交。

#### P8 账单列表页
- 元素：按月分组、分类筛选、关键字搜索、单条点击进详情。
- 技术：Supabase 查询 + 分页；`fl_chart` 月合计。
- 验收：能按月份和分类过滤出正确结果。

#### P9 账单详情页
- 元素：原始发票图（R2 预签名 URL 加载）、识别字段、审批状态时间线、AA 分摊明细。
- 技术：预签名 URL 拉图；关联 `receipts`/`approvals`/`splits`。
- 验收：能回看原图 + 审批历史。

#### P10 问账 / 对话页（大白话查账）
- 元素：聊天框输入「上个月吃饭花了多少」→ 气泡 + **图表卡片**（红绿对比柱状图）。
- 技术：后端 `POST /v1/query`：LLM 生成 SQL/工具调用 → **确定性代码查数据库算数**（严禁 LLM 心算）→ 返回 chart payload → Flutter 渲染。
- 验收：问「上个月餐饮花了多少，比前月多还是少」，得到正确的柱状图卡片。

#### P11 审批中心页
- 元素：管理员视角 = 待审批列表 + 【同意】【拒绝】；普通用户视角 = 「我提交的」审批状态。
- 技术：角色判断 `profiles.role`；实时订阅 `approvals`。
- 验收：管理员点同意，普通用户手机端卡片 1–2 秒内变绿。

#### P12 AA 分账页
- 元素：选一笔账单 → 选成员 → 输入分摊金额 → 生成「XX 欠我 XX 元」待收款列表。
- 技术：`splits` 表；语音记账可自动生成（见 §5.6）。
- 验收：450 元三人 AA，自动生成两笔 150 元待收款。

#### P13 设置页
- 元素：审批红线金额、默认分类、离线开关、账号信息、退出登录。
- 技术：`settings` 表读写。
- 验收：把红线改成 300，拍 320 发票会变黄卡。

---

### 4.2 网页后台（React，6 个页面）

#### A1 登录页
- 元素：邮箱密码登录；管理员身份校验。
- 技术：Supabase Auth + 路由守卫。

#### A2 仪表盘
- 元素：总支出 / 本月支出 / 环比涨跌卡；分类占比饼图；近 30 天支出趋势线；待审批数角标。
- 技术：`Recharts`；后端 `GET /v1/summary`。
- 验收：数字与数据库一致。

#### A3 账单管理
- 元素：表格（店名/金额/分类/日期/状态）、搜索、分类筛选、分页、行点击展开详情抽屉（含原图）。
- 技术：TanStack Query + 服务端分页。
- 验收：能筛选、能看原图、能改状态。

#### A4 审批中心
- 元素：待审 / 已审两个 Tab；每笔超限单点【同意】【拒绝】并填意见。
- 技术：与后端 `approvals` 接口对接，操作后实时刷新。
- 验收：同意后，对应账单状态变 `approved`。

#### A5 导出
- 元素：【导出 Excel】按钮（当前筛选范围）；导出记录列表。
- 技术：后端生成 `.xlsx`（`openpyxl`），前端下载。
- 验收：导出的 Excel 能正常打开、金额列是数字不是文本。

#### A6 设置
- 元素：分类管理（增删改）、默认红线、成员角色管理。
- 技术：`categories` / `settings` / `profiles` 增删改。
- 验收：改默认分类，手机端立即生效。

---

### 4.3 后端 API（FastAPI，全部需 JWT 鉴权）

| 方法 | 路径 | 作用 |
|---|---|---|
| POST | `/v1/receipts/extract` | 传图/PDF → LLM 识别 → 返回结构化账单草稿（含是否超限） |
| POST | `/v1/bills` | 创建账单（可带 dedup_hash） |
| GET | `/v1/bills` | 列表（月份/分类/关键字/分页） |
| GET | `/v1/bills/{id}` | 详情（含票据、审批、分账） |
| PATCH | `/v1/bills/{id}` | 手动纠错 |
| POST | `/v1/bills/{id}/submit` | 提交，超限则生成审批记录并挂起 |
| GET | `/v1/approvals` | 待审列表（admin） |
| POST | `/v1/approvals/{id}/decision` | 同意 / 拒绝 |
| POST | `/v1/splits` | 创建 AA 分账 |
| POST | `/v1/query` | 自然语言问账 → 工具查库 → 返回图表 payload |
| GET | `/v1/summary` | 仪表盘统计 |
| POST | `/v1/receipts/upload-url` | 签发 R2 预签名上传 URL |

---

## 5. 关键技术实现要点

### 5.1 识图 + 结构化输出（核心亮点）
- 用 Pydantic AI 定义输出模型：
  ```python
  class ExtractedReceipt(BaseModel):
      merchant_name: str
      amount: Decimal
      bill_date: date
      category: str          # 枚举：餐饮/交通/办公/...
      raw_lines: list[str]   # 留痕
  ```
- `Agent(model, output_type=ExtractedReceipt)` 直接得到经过 Pydantic 校验的结构化对象。
- **LLM 只填字段，不做决策**：金额 > 0、日期合法、分类枚举、`sum(line_items)==total` 的算术校验，全部写成确定性代码，违规就转「红色卡片」人工纠错。

### 5.2 去重
- 上传时对文件算内容哈希（`sha256`），存 `bills.dedup_hash`；新单先查同 hash，命中则提示「这张票已经记过」。

### 5.3 审批：状态机为主，deferred tools 作演示加分项
- **生产正确做法 = 持久化状态机**：超限 → `bills.status='pending_approval'` + 写 `approvals` 记录 → 管理员几小时后点同意 → 状态改 `approved`。**不要让一个 agent 长时间挂起等人**。
- **展示加分项 = Pydantic AI deferred tools**：额外写一个演示接口，用 `requires_approval=True` 的工具让 agent 在「写入账本」这一步暂停，人工批准后 agent 继续执行——正好展示你 PRD 里提到的「延迟审批」能力。两者都保留，文档里写清各自适用场景。

### 5.4 离线队列
- 断网时：图片存本地，元数据写 `drift`，标记 `pending_sync`。
- 联网后：`workmanager`/`background_fetch` 批量重传；用客户端生成的 UUID 保证幂等（重复重试不会重复入账）。
- 注意：**识别必须在线**（LLM 在后端），所以离线只能「先拍后传」，识别结果联网后回推。

### 5.5 实时同步
- 审批状态、新账单用 Supabase Realtime（websocket）广播；Flutter 端订阅，卡片自动变色。
- MVP 不做后台系统推送；生产版才接 FCM + APNs（并注明国内 FCM 不可靠）。

### 5.6 语音记账 + AA（弯道超车功能）
- `speech_to_text` 把「刚才跟老王小李吃火锅 450，我付的，三人 AA」转成文字。
- 后端 LLM 抽 `{amount: 450, category: 餐饮, participants: [老王, 小李], payer: 我}`。
- 确定性代码生成：1 笔支出 + 2 笔 `splits`（每人 150 待收款）。
- 开发量极小，演示惊艳度最高。

### 5.7 导出 Excel
- 后端 `openpyxl` 生成 `.xlsx`；金额列写数字（保留 2 位小数），不是字符串，方便用户二次求和。

### 5.8 问账图表
- LLM 把自然语言转成结构化查询意图 → 后端用 SQL 聚合 → 返回 `{type: 'bar', labels: [...], values: [...], comparison: {...}}` → Flutter/React 渲染。
- **铁律：数字由数据库算，LLM 只负责理解问题、不负责算数。**

---

## 6. 安全与合规红线

1. **金额全程 Decimal**，服务端二次校验，拒绝负数/非法日期。
2. **LLM API key 只放后端**，绝不出现在客户端代码里。
3. **限流 + 防刷**：识别接口每用户每天上限（如 50 次），防羊毛党刷爆 token。
4. **R2 私有桶 + 预签名 URL**，上传限大小（如 10MB）、限类型（jpg/png/pdf）。
5. **发票含个人信息**：R2 桶私有、访问走鉴权；`receipts.ocr_raw` 与 `model_version` 留痕用于审计。
6. **绝不碰**：税局接口、发票鉴伪、代报税、代扣缴（法律红线 + 个人拿不到接口）。
7. 数据库启用 Supabase RLS，行级隔离每个用户只能看自己的账单。

---

## 7. 里程碑（4 周，按可演示拆解）

| 周 | 交付物 | 验收 |
|---|---|---|
| W1 | 骨架 + 认证 + 数据表 + 拍照上传 + R2 + 手动记账闭环（白卡） | 拍照能记一笔账 |
| W2 | Pydantic AI 识别 + 去重 + 超限黄卡 + 审批状态机 + 后台账单/审批页 | 超限能挂起、后台能批 |
| W3 | 分享导入 + 离线队列 + 问账图表 + AA 分账 + 语音记账 | 全功能打通 |
| W4 | 仪表盘 + 导出 Excel + 打磨 + 部署上线 + README + 5 分钟演示脚本 | 能对外演示 |

---

## 8. 验收标准与演示脚本（作品集用）

**5 分钟演示动线**
1. 拍照一张 320 元餐饮小票 → 3 秒出白卡 → 点确认入账。
2. 拍照一张 800 元发票 → 出黄卡「已发管理员审批」。
3. 切到网页后台 → 审批中心 → 点同意 → 手机端卡片 1–2 秒变绿。
4. 从微信把一张电子发票 PDF「用其他应用打开」分享进 App → 识别成功。
5. 按住说话：「跟老王小李吃火锅 450，我付，三人 AA」→ 自动记一笔 + 两条待收款。
6. 聊天框问「上个月餐饮花了多少」→ 弹出红绿对比柱状图卡片。

**硬指标验收**
- 识别准确率（演示集 20 张）金额 ≥ 90% 全对，分类 ≥ 85%。
- 离线：飞行模式拍 3 张 → 联网自动补传，不重复不丢失。
- 审批闭环端到端延迟 ≤ 2 秒（实时推送）。
- 导出 Excel 金额列为数字。

---

## 9. 备选技术方案（Firebase 路线）

如果你更想复用「firebase 熟练」的存量，可替换：
- Supabase → **Firebase（Auth + Firestore + FCM + Storage）**。
- 优点：你熟、移动端集成顺、FCM 推送开箱即用。
- 代价：Firestore 是 NoSQL，跨账单聚合（月合计、分类占比、问账 SQL）明显变弱，需要客户端聚合或换 BigQuery；且 Firebase 在中国大陆不可靠。
- 建议：**作品以 Supabase 为主**（Postgres 的关系聚合是这份 PRD 的骨架），把 Firebase 留作「换皮」备选，文档里写清差异即可。二者二选一，不要混用。
