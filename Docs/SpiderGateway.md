# 安卓蜘蛛网关接入

沅沅影视提供 `marco-spider-gateway-v1` 客户端。若某个 JAR 必须调用 Android API 或设备原生库，可以把该站点交给自己的安卓设备处理。普通站点可继续在 iPhone 上运行，网关默认关闭。

## 连接已有设备

1. 准备一台能运行目标站点的安卓设备，打开支持该协议的 Marco Movie 蜘蛛网关或兼容服务。安卓版服务和订阅须自行配置，iOS 安装包不包含安卓服务端。
2. 两端导入同一份订阅，先在安卓端确认该站点能用。安卓服务需要的 JAR、扩展配置和网盘登录都在安卓端准备。配对不会复制 iPhone 上的登录状态。
3. 在 iPhone 的「设置 → 片源」信任订阅，再进「设置 → 安卓网关」。填写安卓端显示的地址和访问令牌，例如 `http://192.168.1.20:9981`。端口可能变化。真机上的 `127.0.0.1` 指向手机自身。
4. 点「测试连接」，勾选要交给网关的 JAR 站点并保存。测试只确认设备和协议可用，还要用目标站点实际播放验证。服务需保持在线。手动配对不会扫描局域网。

网关能看到勾选站点的标识、搜索词、筛选项和影片编号，包括跨站搜索触发的查询。部分站点可能在安卓端产生转存等副作用。HTTP 会明文传输令牌，请只在自己信任的局域网使用，跨网络连接应使用带有效证书的 HTTPS。

勾选后该站点走网关。失败时不会再次在手机上执行同一次播放请求。可在设置里取消勾选并保存，或点「停用网关并删除令牌」让全部站点恢复本地路径。停用无需设备在线。更新订阅、撤销信任或恢复上一版后，原绑定失效。配对信息仅保存在本机钥匙串，片库保存随机连接编号和站点键。

## 服务接口

基地址只包含协议、主机和端口。健康检查和调用均需以下请求头，不跟随重定向。调用接口使用 UTF-8 JSON，单次请求正文上限 128 KiB，响应上限 8 MiB。

```http
Authorization: Bearer <设备访问令牌>
X-Marco-Gateway-Protocol: marco-spider-gateway-v1
```

### 检查服务

`GET /marco-gateway/v1/health` 成功时返回 HTTP 200，`ok` 和 `protocol` 为必填项。

```json
{"ok":true,"protocol":"marco-spider-gateway-v1","deviceName":"客厅电视","supportsNativeSo":true}
```

### 调用站点

`POST /marco-gateway/v1/invoke` 使用 `Content-Type: application/json`。客户端只传 `site.key`、`site.api` 和 `site.type`。服务端应按站点键和 CSP 类名匹配本机订阅。若多个站点共用一个类名，请核对两端的站点键，避免安卓端按类名选到另一份配置。

```json
{
  "protocol": "marco-spider-gateway-v1",
  "action": "play",
  "site": {"key": "jar", "api": "csp_LocalVideo", "type": 3},
  "params": {"flag": "main", "id": "episode"}
}
```

| action | params 示例 | data 中的主要字段 |
| --- | --- | --- |
| `home` | `{}` | `class`、`filters`、`list` |
| `homeVod` | `{}` | 首页缺少影片时补充 `list` |
| `category` | `{"tid":"movie","pg":1,"filter":{"year":"2026"}}` | `list`、`pagecount` |
| `search` | `{"wd":"潮汐","pg":1}` | `list`、`pagecount` |
| `detail` | `{"id":"video"}` | `list` 内的影片和线路 |
| `play` | `{"flag":"main","id":"episode"}` | `url`、`parse`、可选的 `header` |

成功时 `data` 可以是 JSON 对象或包含相同 JSON 的字符串。以下分别是详情和播放响应。

```json
{"ok":true,"data":{"list":[{"vod_id":"video","vod_name":"潮汐","vod_play_from":"main","vod_play_url":"正片$episode"}]}}
```

```json
{"ok":true,"data":{"url":"https://media.example.org/movie.m3u8","parse":0,"jx":0,"header":{"User-Agent":"Example"}}}
```

- 客户端不上传订阅、原始地址、JAR、`ext`、源请求头或网盘账号。推送站点不提供网关选项。请用简短、非敏感的编号，避免把分享链接、带参数的 URL 或整段 JSON 放进 `id`。含这类内容的请求可能被拒绝。
- 播放需返回可用的 HTTP(S) 直链或设备代理地址。需要网页二次解析的结果无法直放。外部媒体仅接受 `User-Agent`、`Referer` 和 `Origin`，后两项不能带查询参数或片段。
- 若依赖安卓端本机代理，返回配对设备同协议、同主机、同端口的 `/marco-gateway/v1/proxy?id=...`。该端点应支持 `GET` 和字节范围读取，接受 Bearer 授权，并由安卓端处理上游跳转。兼容服务应避免在地址中写入配对令牌。
- 对 Marco 安卓端附带的 `token` 查询项，客户端会先移除，再由手机上的本地代理仅向原始设备入口附加授权头。HLS 子资源不会继承该令牌。直链由手机向媒体服务器读取，走设备代理时安卓端要承担媒体流量。
- 建议鉴权失败返回 HTTP 401 或 403，站点失败返回 HTTP 502。失败正文可用 `{"ok":false,"error":"站点不可用"}`。避免在错误和日志中记录令牌或媒体签名。

## 本地协议样例

从仓库根目录运行 `python3 Tests/Playback/server.py`。这是仅监听本机回环地址的测试夹具，模拟健康检查、一次固定的播放调用和受保护的 HLS 地址，不执行 JAR。下面的令牌只用于该夹具。真实设备应使用自己的令牌和已导入的站点标识。

```bash
base=http://127.0.0.1:18746/marco-gateway/v1
headers=(-H 'Authorization: Bearer fixture-only' -H 'X-Marco-Gateway-Protocol: marco-spider-gateway-v1')
curl -fsS "${headers[@]}" "$base/health"
curl -fsS "${headers[@]}" -H 'Content-Type: application/json' "$base/invoke" \
  --data '{"protocol":"marco-spider-gateway-v1","action":"play","site":{"key":"jar","api":"csp_LocalVideo","type":3},"params":{"flag":"main","id":"episode"}}'
curl -fsS -H 'Authorization: Bearer fixture-only' "$base/proxy?id=file"
```

依次应读到设备名 `Fixture`、代理地址和以 `#EXTM3U` 开头的播放列表。夹具分片仅用于校验授权隔离，无法播放。模拟器内的 `ScriptHostsProbe` 会通过实际客户端检查这条路径。

对接依据为 Marco Movie 的 [协议说明](https://github.com/Pilipala9919/MarcoMovie/blob/020e9e6aaa0f1be240dd54d94273e7ddf2b1e6aa/docs/spider-extensions-and-gateway.md) 和 [Android 服务端](https://github.com/Pilipala9919/MarcoMovie/blob/020e9e6aaa0f1be240dd54d94273e7ddf2b1e6aa/android-tv/src/main/java/com/pilipala/marcomovie/SpiderGatewayServer.java)。
