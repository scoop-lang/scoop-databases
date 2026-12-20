# scoop-databases

四个可单独依赖的异步数据库客户端。驱动、协议编解码和集成测试程序均用 Scoop 实现。客户端不含 C 源码、FFI、原生构建项，也无需安装数据库 SDK 或命令行工具。网络、TLS、摘要及 HTTP 使用现成的 Scoop 基础库，这些库和 Scoop 运行时自身有原生实现。

| Cone | 连接入口 | 数据与操作 |
| --- | --- | --- |
| [scoop.db.mysql](packages/scoop.db.mysql/src/login.scoop) | `MySqlDataSource` | 二进制预编译语句、`?`、按需读行、事务 |
| [scoop.db.postgresql](packages/scoop.db.postgresql/src/startup.scoop) | `PostgresDataSource` | 扩展查询协议、`$1`、`RETURNING`、按需读行、事务 |
| [scoop.db.mongodb](packages/scoop.db.mongodb/src/collection.scoop) | `MongoDataSource` | 有序 BSON、集合读写、聚合、分批游标、原生命令 |
| [scoop.db.surrealdb](packages/scoop.db.surrealdb/src/client.scoop) | `SurrealClient.open` | HTTP(S) RPC、记录读写、带变量的 SurrealQL |

MySQL 和 PostgreSQL 实现 `scoop.db.sql.TransactionalSqlConnection`。MongoDB 和 SurrealDB 使用各自的数据模型和操作，只复用 `scoop.db` 的通用连接或结果流接口。内部两个共享 Cone 分别放置 [TCP 与 SCRAM](packages/scoop.db.wire/src) 和 [SQL 会话与资源管理](packages/scoop.db.sql.wire/src)。

## 接入项目

以下假设应用目录与本仓库同级。在应用的 `Cone.toml` 里保留用到的直接依赖。这里列出了示例所需的四个库和辅助 API。完整的消费项目见 [integration](integration/Cone.toml)。

```toml
[dependencies]
"scoop:scoop.asyncio" = "0.1.4"
"scoop:scoop.db" = "0.1.2"
"scoop:scoop.db.sql" = "0.1.2"
"scoop:scoop.json" = "0.1.4"
"scoop:scoop.tls" = "0.1.3"
"scoop:scoop.tls.asyncio" = "0.1.3"
"scoop:scoop.db.wire" = { path = "../scoop-databases/packages/scoop.db.wire", version = "0.1.0" }
"scoop:scoop.db.mysql" = { path = "../scoop-databases/packages/scoop.db.mysql", version = "0.1.0" }
"scoop:scoop.db.postgresql" = { path = "../scoop-databases/packages/scoop.db.postgresql", version = "0.1.0" }
"scoop:scoop.db.mongodb" = { path = "../scoop-databases/packages/scoop.db.mongodb", version = "0.1.0" }
"scoop:scoop.db.surrealdb" = { path = "../scoop-databases/packages/scoop.db.surrealdb", version = "0.1.0" }
```

在 `eventLoop().run { ... }` 内创建和使用连接。示例中的 `host`、`user`、`password` 和 `token` 由应用提供。TCP 驱动传入 `Some(WireTls(...))` 时必须通过证书和对端名称验证，省略则直接使用明文 TCP。外部网络请配置 TLS 和 HTTPS。MySQL 全量密码认证要求 TLS。自签 CA 的加载方式见 [连接示例](integration/src/main.scoop)。

### MySQL 与 PostgreSQL

共用一段查询逻辑，保留各自方言的参数标记。值在协议中独立绑定。语句和返回的结果集都由调用方关闭。

```scoop
import scoop.asyncio.*
import scoop.db.row.*
import scoop.db.sql.*
import scoop.db.mysql.MySqlDataSource
import scoop.db.postgresql.PostgresDataSource
import scoop.db.wire.WireTls
import scoop.tls.TlsPeerName
import scoop.tls.asyncio.openTlsClientContext

suspend fun lookup(db: SqlSession, sql: String) {
    val args = SqlArguments.positional([SqlParameter(RowValue.Signed(7L))])
    db.prepare(sql).useAsync { stmt ->
        when (stmt.execute(args)) {
            case SqlResult.Rows(val rows) -> rows.useAsync { result ->
                while (true) {
                    val row = result.next() ?: break
                    println(RowCell(row.get("name")).readString())
                }
            }
            case SqlResult.Update(_) -> throw IllegalStateException(Some("expected rows"))
        }
    }
}

suspend fun readUsers(host: String, user: String, password: String) {
    openTlsClientContext().use suspend { context ->
        val tls = Some(WireTls(context, TlsPeerName.Dns(host)))
        MySqlDataSource(host, "app", user, password, tls = tls).connect().useAsync { db ->
            lookup(db, "SELECT name FROM users WHERE id = ?")
        }
        PostgresDataSource(host, "app", user, password, tls = tls).connect().useAsync { db ->
            db.transaction { tx -> lookup(tx, "SELECT name FROM users WHERE id = $1") }
        }
    }
}
```

### MongoDB

`find` 和 `aggregate` 返回 `ResultStream<Document>`。提前关闭时驱动会释放服务端游标。完整的新增、过滤、更新和删除示例见 [documents.scoop](integration/src/documents.scoop)。

```scoop
import scoop.asyncio.*
import scoop.db.mongodb.*
import scoop.db.wire.WireTls

suspend fun readBooks(host: String, user: String, password: String, tls: WireTls) {
    val source = MongoDataSource(host, "app", Some(MongoCredentials(user, password)), tls = Some(tls))
    source.connect().useAsync { client ->
        val books = client.collection("books")
        val filter = Document([("published", Bson.Bool(true))])
        books.find(filter, batchSize = 32).useAsync { cursor ->
            while (true) {
                val book = cursor.next() ?: break
                println(book.require("title").stringValue())
            }
        }
    }
}
```

### SurrealDB

传入完整的 `/rpc` 地址。命名空间、数据库和身份随每个请求发送。应用负责选择已有库或显式初始化。查询返回按语句排序的 JSON 值。

```scoop
import scoop.asyncio.*
import scoop.db.surrealdb.*
import scoop.json.*

suspend fun readItem(scope: CoroutineScope, endpoint: String, token: String) {
    SurrealClient.open(scope, endpoint, "test", "app", SurrealAuth.Bearer(token)).useAsync { db ->
        val item = db.select("item:example")
        println(Json.stringify(item))
        val vars = JsonValue.fromObject([("min", JsonValue.fromLong(2L))])
        val results = db.query("SELECT * FROM item WHERE score >= $min;", vars)
        println(Json.stringify(results[0L]))
    }
}
```

协议、认证、类型转换、关闭和失败行为见[客户端合同](docs/protocols.md)。

## 构建与验证

使用 Scoop 0.1.4，在仓库根目录执行。首次构建由包管理器解析并下载依赖。默认测试只运行本地 Cone 测试。

```sh
scoop fmt --workspace --check
scoop check --workspace --release
scoop build --workspace --release
scoop test --release
```

真库测试使用可通过 SSH 登录的 Linux 宿主机，远端需要 Docker、Bash 和 openssl。本机只运行 Scoop 客户端和 SSH 隧道。本机回环端口 43306、45432、47017、48000 需空闲。

```sh
bash integration/remote.sh mds
bash integration/remote.sh mds 2.3.10
```

[脚本](integration/remote.sh)在远端用随机口令、临时 TLS 证书和随机回环端口启动 MySQL 8.4、PostgreSQL 17、MongoDB 8.0 及 SurrealDB 3.3.0 或 2.3.10。退出时清理本次容器、匿名卷、隧道与临时文件，保留 Docker 镜像。测试只应针对这些临时实例运行，会在测试库中写入和删除数据。

## CI 与发布

[CI](https://github.com/scoop-lang/scoop-databases/actions/workflows/ci.yml) 使用同一版 Scoop 在 Linux x64、Linux ARM64、macOS ARM64 和 Windows x64 上检查、构建和测试。Linux x64 还在 GitHub 托管的临时环境中启动四个数据库做集成测试。打包作业在模拟 S3 中验证每个包的上传、重试与版本冲突处理。

[Release](https://github.com/scoop-lang/scoop-databases/actions/workflows/release.yml) 复用同一提交已通过的 main CI。手动运行时填入标签，只生成并验证候选包。推送标签才会进入 `publish`。

- `v0.1.0` 要求六个库的版本均为 0.1.0，按根清单 `default-members` 顺序先发布两个共享库，再发布四个客户端。集成程序不参与发布。
- `scoop/scoop.db.mysql/v0.1.0` 这类标签用于单独发布某个库，所需的共享库版本应已发布。

仓库 Actions 变量为 `R2_ENDPOINT_URL`、`R2_BUCKET_NAME`，密钥为 `R2_ACCESS_KEY_ID`、`R2_SECRET_ACCESS_KEY`。密钥为空或仍是占位值时，发布作业会在上传前退出。更新密钥后在原运行页选择 **Re-run failed jobs**，沿用已验证的 `registry-candidate`。
