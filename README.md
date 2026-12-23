# demo-weather
基于地理位置获取天气的服务

一个 HTTP 服务：接收城市名称，返回该城市的实时天气（JSON）。

天气与地理编码数据来自 [Open-Meteo](https://open-meteo.com)（免费、无需 API Key）。

## 环境要求

- Perl 5.14+（Windows 下 Git Bash 自带的 `perl` 即可）
- 所需模块：`HTTP::Daemon`、`HTTP::Tiny`、`JSON::PP`、`Encode`、`URI::Escape`、`Getopt::Long`（Git for Windows 自带 Perl 均已有）
- 可访问外网：`geocoding-api.open-meteo.com`、`api.open-meteo.com`

## 启动

```bash
perl weather-server.pl                          # 默认监听 http://127.0.0.1:8080
perl weather-server.pl --port 9000              # 指定端口
perl weather-server.pl --host 0.0.0.0 -p 8080   # 指定监听地址和端口
perl weather-server.pl --help                   # 查看帮助
```

也可以用环境变量 `HOST`、`PORT` 配置。按 `Ctrl+C` 停止服务。

## 接口

### 查询城市天气

```
GET /weather?city=<城市名>
GET /weather/<城市名>
```

`city` 支持中文或英文城市名，例如 `北京`、`上海`、`London`、`New York`。

```bash
# 查询中文城市（推荐用 --data-urlencode，自动处理编码）
curl -G 'http://127.0.0.1:8080/weather' --data-urlencode 'city=北京'

# 查询英文城市
curl 'http://127.0.0.1:8080/weather?city=London'

# 路径形式（城市名需 URL 编码，这里是“深圳”）
curl 'http://127.0.0.1:8080/weather/%E6%B7%B1%E5%9C%B3'
```

响应示例（`200 OK`）：

```json
{
   "city" : "北京",
   "country" : "中国",
   "region" : "北京市",
   "latitude" : 39.9075,
   "longitude" : 116.39723,
   "timezone" : "Asia/Shanghai",
   "updated_at" : "2026-12-23T17:35",
   "current" : {
      "temperature" : -0.6,
      "apparent_temperature" : -4.7,
      "humidity" : 36,
      "precipitation" : 0,
      "weather_code" : 0,
      "condition" : "晴",
      "wind_speed" : 4,
      "wind_direction" : 207,
      "wind_direction_text" : "西南风"
   },
   "today" : {
      "max_temperature" : 3.9,
      "min_temperature" : -6.4
   },
   "units" : {
      "temperature" : "°C",
      "humidity" : "%",
      "precipitation" : "mm",
      "wind_speed" : "km/h"
   },
   "source" : "open-meteo.com"
}
```

字段说明：

| 字段 | 说明 |
| --- | --- |
| `city` / `country` / `region` | 城市、国家、省/州（来自地理编码结果） |
| `latitude` / `longitude` | 城市经纬度 |
| `timezone` | 当地时区 |
| `updated_at` | 观测时间（当地时间） |
| `current.temperature` | 当前气温 |
| `current.apparent_temperature` | 体感温度 |
| `current.humidity` | 相对湿度（%） |
| `current.precipitation` | 降水量（mm） |
| `current.weather_code` / `current.condition` | WMO 天气代码及其中文描述（晴、多云、小雨等） |
| `current.wind_speed` / `wind_direction` / `wind_direction_text` | 风速（km/h）、风向角度、风向中文描述 |
| `today.max_temperature` / `min_temperature` | 今日最高 / 最低气温 |

### 健康检查

```bash
curl 'http://127.0.0.1:8080/health'
# {"status": "ok"}
```

### 根路径

`GET /` 返回服务名与可用接口列表。

### 错误响应

错误统一返回 JSON：`{"error": "...", "code": "..."}`。

| HTTP 状态码 | `code` | 场景 |
| --- | --- | --- |
| 400 | `missing_city` / `invalid_city` | 未提供城市名 / 城市名过长 |
| 404 | `city_not_found` | 找不到该城市 |
| 404 | `not_found` | 未知路径 |
| 405 | `method_not_allowed` | 使用了 GET/HEAD 以外的方法 |
| 502 | `upstream_error` | 天气数据源请求失败或返回异常 |
| 500 | `internal_error` | 服务内部错误 |

## 实现说明

- 单文件实现：`weather-server.pl`，仅使用 Perl 核心模块。
- 并发：每个连接 `fork` 一个子进程处理，互不阻塞。
- 编码：城市名优先按 UTF-8 解码，失败时回退 `cp936`（GBK），因此在中文 Windows 终端里直接 `curl --data-urlencode 'city=北京'` 也能正常工作。
- 每次请求会调用两次上游接口：地理编码（城市名 → 经纬度）→ 天气预报（经纬度 → 实时天气）。
