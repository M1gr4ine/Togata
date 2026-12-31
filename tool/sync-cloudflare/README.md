# Togata Cloudflare 同步与更新服务

## 多用户部署

[多用户配置](wrangler.spaces.jsonc)将 Worker 命名为 `togata-sync`。使用 Wrangler 部署时指定这份配置，首次部署会创建独立的 SQLite Durable Object 命名空间。将 `ratelimits` 中的 `namespace_id` 设为 Cloudflare 账号内唯一的值。`SYNC_AUTH_SHA256` 只用于私人试用配置。 [Wrangler 文档](https://developers.cloudflare.com/workers/wrangler/)

应用内填入实际部署的 HTTPS `workers.dev` 服务根地址。客户端使用 `/v1/sync.dat` 传输同步文件，使用 `/v1/pair` 协调扫码后的首次同步。可用编译参数 `TOGATA_SYNC_ORIGIN` 预填已部署的地址。地址从运营者的 Cloudflare 部署中取得。 [客户端构建说明](../../BUILDING.md#cloudflare-同步服务地址)

客户端生成配对码，并使用 HMAC-SHA-256 派生独立的访问密码与同步加密口令。配对码的生成与派生细节以[客户端实现](../../lib/sync/pairing.dart)为准。HTTP Basic 的应用密码是无填充的 43 字符 Base64url 文本。对这个文本的 UTF-8 字节计算 SHA-256，取前 16 字节的小写十六进制作为用户名。Worker 验证用户名与密码是否匹配，用完整摘要定位各自的文件。Worker 不保存或记录密码与认证头，也不接收同步加密口令。

空间尚无文件时，授权读取返回 404。客户端首次成功执行条件 PUT 后云端才有同步记录。每个空间的数据独立，同一运营账号内的各空间共用 Cloudflare Workers 和 Durable Objects 的适用额度。超出账号额度可能影响该账号下其他用户的同步。 [Workers 额度](https://developers.cloudflare.com/workers/platform/limits/) · [Durable Objects 额度](https://developers.cloudflare.com/durable-objects/platform/limits/)

入口按 Cloudflare 提供的来源 IP 限流。每个来源在每个 Cloudflare 节点的阈值为每分钟 120 次，超限返回 429。缺少来源地址的请求共用一个计数桶。多台设备共用出口时共用计数。各节点独立计数，结果为近似值。 [Cloudflare 限流文档](https://developers.cloudflare.com/workers/runtime-apis/bindings/rate-limit/)

### 更新查询

多用户 Worker 提供四个公开的版本查询 HTTPS GET 地址，不接受查询参数。稳定版请求 [最新正式版](https://togata-sync.togata.workers.dev/v1/releases/latest)。Beta 从 [发布列表第一页](https://togata-sync.togata.workers.dev/v1/releases/1) 开始，每页 100 条，满页才继续请求 `/v1/releases/2` 和 `/v1/releases/3`。四端在本机选择适用版本，直接向 GitHub Releases 获取 `SHA256SUMS.txt` 和安装包。私人试用 Worker 仅提供同步。

[更新器](../../lib/update.dart)只使用固定的官方 Worker 地址。版本查询与同步、配对分开计数，沿用每个来源每个节点每分钟 120 次的阈值，超限返回 429。查询直接读取随 Worker 部署的公开版本清单，不需要同步凭据或 GitHub 令牌。

各个 [Cloudflare 节点](https://developers.cloudflare.com/workers/runtime-apis/cache/) 独立缓存每个地址的响应 300 秒，客户端响应带 `no-store`。缓存键包含清单的 SHA-256，新清单部署生效后立即使用新键。缓存过期时从同一份清单重新填充，不访问 GitHub API。

### 独立更新来源拦截规则

[客户端](../../lib/catalog/source_blocklist.dart)只向官方 Worker 的 `/v1/source-blocklist` 发出不带参数的 HTTPS GET。服务直接返回[随 Worker 部署的完整清单](source-blocklist.json)，不查同步空间或第三方情报服务，不接收用户片源或观看记录。请求按来源 IP 单独限流，响应带 `no-store`。客户端在本机保存上次校验通过的规则和检查状态。信任边界是固定的 HTTPS 服务和本机资料目录，清单没有单独的数字签名。

首版四条规则覆盖 [localtest.me](https://prod-static-asp-blogs.azurewebsites.net/owscott/introducing-testing-domain-localtest-me/) 和 [localhost.direct](https://github.com/Upinel/localhost.direct/blob/master/README.md) 及其子域。两者提供指向本机回环地址的开发测试域名。禁止将这两组域名用作公网片源，可以在交给代理解析前拦下此类地址。规则涵盖整个域名范围，包括后者为开发者下载预留的 `get` 子域。这项限制针对片源用途，不代表这些开发服务本身有恶意。

1. 核实新增风险域名的证据、影响范围和误拦风险。按需更新 `source-blocklist.json` 中的 `blocked` 数组，保留四条内置规则。只写规范的小写 ASCII 域名，国际化域名使用 Punycode。`*.` 只匹配子域名。不得禁止清单服务本身、整类公共后缀或未经核实的共享站点。最多 128 条，域名字符合计不超过 12 KiB，响应最多 16 KiB。
2. 每次变动都递增清单的整数 `version`，与应用版本无关。撤销误报也要递增。客户端拒收低版本和同版本不同内容，失败时继续使用本机已有规则。关闭自动检查只停用自动请求。
3. 在仓库根目录执行 `node tool/sync-cloudflare/check-source-blocklist.mjs` 和下方离线测试。再运行 `flutter test --no-pub test/source_blocklist_test.dart`，核对客户端可接收这份清单。
4. 获得整个多用户 Worker 的部署授权后，按[同步发布清单](#同步发布清单)部署并核对。无需重新发布客户端。构建先校验规则，再刷新应用发布清单。部署后复核 HTTPS GET 的版本和内容，确认同步、配对及版本查询仍正常。

### 同步发布清单

在 GitHub 上发布、修订或撤回版本后，由有部署权限的发布人在仓库根目录执行以下命令。需要 Node.js 24、下文的本地 Wrangler 和 Cloudflare 登录。把示例标签替换为预期的 Latest 或当前最高的有效 Beta。部署前确认工作区中的同步和配对代码也可以上线，这条命令会更新整个多用户 Worker。

```powershell
$env:TOGATA_RELEASE_TAG = 'v3.2.5-beta.1'
node .tools/cloudflare-trial/node_modules/wrangler/bin/wrangler.js deploy --cwd tool/sync-cloudflare --config wrangler.spaces.jsonc --keep-vars
```

仅试打包时在命令末尾加 `--dry-run`。[Wrangler 构建步骤](https://developers.cloudflare.com/workers/wrangler/custom-builds/)会运行[清单生成器](prepare-releases.mjs)，读取 `M1gr4ine/Togata` 的公开 Latest 和发布列表，核对当前正式版、较新的最高 Beta 的平台附件与 `SHA256SUMS.txt`，再把 `release-snapshot.json` 打入 Worker。生成文件不提交。网络请求失败、预期标签不匹配或校验失败会中止构建，线上继续使用上次发布的清单。

在同一节点连续请求上面的正式版和列表地址，核对 `X-Togata-Revision` 与构建输出一致。`X-Togata-Cache` 首次填充为 `MISS`，再次访问为 `HIT`。未带凭据访问 `/v1/sync.dat`、`/v1/pair` 仍应返回 401。

### 扫码通知

`/v1/pair` 接受空请求体的 POST，与同步文件共用认证和限流。`X-Togata-Pair` 是二维码中的 32 位小写十六进制临时编号。两端按顺序发送 `X-Togata-Step`，以挂起请求接收对方的通知。

| 步骤 | 发起时机 | 返回 204 的时机 |
| --- | --- | --- |
| `wait` | 电脑显示二维码 | 手机发出 `join` |
| `join` | 手机扫码加入 | 电脑首次上传后发出 `ready` |
| `ready` | 电脑首次上传完成 | 手机合并完成并发出 `done` |
| `done` | 手机合并完成 | 电脑取回合并结果并发出 `ack` |
| `ack` | 电脑取回合并结果 | 立即返回 |

手机邀请第二台电脑时，用 `add` 完成 `join` 阶段。`add` 必须附带 `X-Togata-Invite`，其值使用与同步文件相同的 `togata1.` 密文外层格式，最多 1024 字符。其他步骤携带该头会返回 400。Worker 只在同空间、同编号的 `wait` 成功响应中回传一次同名头。Worker 不保存或记录邀请。

每个空间只在内存中保留一个等待请求，单次等待约 85 秒。新 `wait` 会结束当前等待。匹配编号的 `cancel` 结束当前等待，自身返回 204。等待超时、被结束或找不到编号时返回 410，编号匹配但步骤乱序时返回 409。请求参数无效返回 400，方法错误返回 405。扫码通知无须轮询。

## 私人试用部署

[wrangler.jsonc](wrangler.jsonc) 的 `togata-sync-trial` Worker 对应一份私有同步文件。每个部署供一套凭据使用。现有[跨设备同步](../../使用说明.md#跨设备同步)表单可直接连接。

1. 打开部署域名的首页，确认显示「Togata 同步测试服务可访问」。在 Togata 选择「跨设备同步 → WebDAV」，填入以 `/sync.dat` 结尾的完整 HTTPS 文件地址。
2. 输入本次部署的用户名、应用密码，再设置一个不同的同步口令，至少 8 个字符。两端需填写相同的四项。口令由客户端使用，不交给 Worker。
3. 在 Togata 3.2.3 中，第一台设备点「立即同步」，第二台设备再同步。若有冲突或删除，核对后点「确认同步」。手动同步成功后，可开启本次解锁期间的前台自动同步。

[临时部署](https://developers.cloudflare.com/workers/platform/claim-deployments/)须在 60 分钟内完成认领，否则该空间和数据将被删除。仅用测试资料，保管好认领链接和应用密码。

为每次独立试用生成新的随机应用密码，至少 128 位随机数。对 UTF-8 编码的「用户名、半角冒号、应用密码」做标准 Base64 编码，加上 `Basic ` 前缀，计算整个请求头值的 SHA-256 小写十六进制摘要，作为 Worker 密钥 `SYNC_AUTH_SHA256`。不配置时拒绝访问文件。不要把凭据或认领链接放进源码和日志。

## 传输与复测

[客户端](../../lib/sync/transport.dart)首次上传使用 `If-None-Match: *`，更新使用 `If-Match`。每份文件由自己的 SQLite Durable Object 比较版本并执行原子写入。条件不满足时返回 412。服务校验密文外层格式和 2 MiB 上限，内容由客户端解密验证。

用 Node.js 24 在仓库根目录运行离线测试。首次安装依赖需要联网。测试使用 Wrangler 附带的 Miniflare 和隔离存储，覆盖私人试用、多用户空间隔离、认证拒绝、并发条件写、按来源限流、两端配对通知，以及发布清单校验、缓存命中、过期和换版。

```powershell
npm install --prefix .tools/cloudflare-trial --no-save --no-package-lock --no-audit --no-fund wrangler@4.177.0
$env:NODE_PATH = (Resolve-Path -LiteralPath '.tools/cloudflare-trial/node_modules').Path
node --test tool/sync-cloudflare/prepare-releases.test.mjs tool/sync-cloudflare/source-blocklist.test.mjs tool/sync-cloudflare/worker.test.cjs
```
