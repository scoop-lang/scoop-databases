# 连接、类型和协议边界

## 公共约定

在 `eventLoop().run { ... }` 中创建和使用连接，由事件循环提供 `Context<EventLoop>`。驱动使用创建连接的事件循环，单个连接按顺序提交请求。需要并发时分别建立连接。用 `useAsync` 在事件循环或所属协程作用域退出前关闭连接、语句和流。不要跨线程共享连接或在另一个任务取行期间关闭结果集。

- MySQL、PostgreSQL、MongoDB 使用 `DbCallOptions` 设置单次调用的相对超时。缺省无限，负值报参数错误，零在发包前报 `DbTimeoutException`。在途 TCP 读写发生取消、超时、断链或协议失步时放弃连接。写入是否已生效需要应用确认。
- TCP 驱动的 `WireTls` 借用调用方的 `TlsClientContext` 和预期对端名。MySQL 先发送 SSLRequest，PostgreSQL 先协商 SSL，MongoDB 直接建立 TLS。指定 TLS 后握手失败会终止连接。没有自动获取或信任服务器公钥的路径。
- PostgreSQL 与 MongoDB 共享 [SCRAM-SHA-256](https://www.rfc-editor.org/rfc/rfc7677.html) 实现，校验服务端随机数扩展和最终签名。密码按输入的 UTF-8 字节使用，需 SASLprep 的密码由调用方预先处理。迭代次数接受 4096 至 1000000。未实现通道绑定。
- TCP 报文读取会处理短读和同一次读取包含多个报文的情况。MySQL 消息和 PostgreSQL 单帧的接收上限为 64 MiB。单次命令不自动重试。

## SQL

MySQL 和 PostgreSQL 共用 `scoop.db.sql.wire.SqlProtocol`。协议实现的 `wire`、`inTransaction` 和 `aborted` 只读取本地状态，getter 的效应行是 `!{}`。挂起操作允许 `!{Context<EventLoop>, Throw<Throwable>}`。传给 `Wire.connect` 的握手回调和传给 `timed` 的操作回调会把各自的效应传播给调用方。

两个驱动实现 `scoop.db.sql` 会话。一次准备一条 SQL，执行一次得到一组行或受影响行数。SQL 文本和参数分开发送。每次 `execute` 必须完整绑定，`RowValue.Null` 表示 SQL NULL。类型提示请写在 SQL 类型转换中，`nativeTypeName` 参数须留空。

- `SqlResult.Rows` 即使没有数据也提供有序列信息。`next` 按需读行，外层 `None` 表示结束。提前关闭结果集会读完剩余响应以恢复协议边界。读完或关闭前，其他操作会得到 `DbBusyException`。行是独立快照，重名列按序号取。
- `SqlResult.Update` 的 `affectedRows` 为 `Some(0L)` 表示明确零行，为 `None` 表示命令没有可靠计数。
- 使用 `db.transaction { tx -> ... }` 或 `beginTransaction`。事务独占会话，旧语句不能混入，活动事务关闭时回滚。不要手发事务控制语句或在 MySQL 事务中执行隐式提交的 DDL。检测到服务端事务状态与会话不符时连接失效。
- `scoop.db.sql.wire.SqlServerException` 保留 `sqlState`、MySQL 的 `number` 和消息。直接匹配此类型的应用要在清单中添加 `"scoop:scoop.db.sql.wire" = "0.2.0"`。一般错误可捕获 `scoop.db.DbException`，网络和取消错误按底层类型抛出。

### MySQL

使用 [HandshakeV10](https://dev.mysql.com/doc/dev/mysql-server/8.4.8/page_protocol_connection_phase_packets_protocol_handshake_v10.html)、[COM_STMT_EXECUTE](https://dev.mysql.com/doc/dev/mysql-server/8.4.8/page_protocol_com_stmt_execute.html) 以及[二进制结果集](https://dev.mysql.com/doc/dev/mysql-server/8.4.8/page_protocol_binary_resultset.html)。字符集为 utf8mb4。支持 `caching_sha2_password` 和 `mysql_native_password`，前者的完整认证只在已验证的 TLS 中发送密码。使用匿名 `?` 和位置绑定。未启用 LOCAL INFILE、多语句或多结果集。

整数保留有无符号及数值，浮点保留单精度或双精度。二进制列返回字节，字符列、DECIMAL、JSON 和日期时间返回文本。布尔参数按 TINYINT 发送，TINYINT 结果按整数读取。列的 `nativeTypeName` 保存类型编号的十进制文本。

### PostgreSQL

使用 [v3 扩展查询协议](https://www.postgresql.org/docs/17/protocol-flow.html)。Parse 和 Describe 取得服务端参数信息，Bind、Describe、Execute、Sync 交付结果。出错后读到 ReadyForQuery。支持 SCRAM-SHA-256、MD5、无密码认证及 TLS 内的明文密码认证。可按序绑定，也可用精确名称 `$1`、`$2` 等绑定。COPY 数据流不在这个接口内。

结果采用 UTF-8 文本格式，按 OID 将 bool、int2/4/8、oid、float4/8 和十六进制 bytea 转成对应标量。其他类型保留数据库文本，例如精确 numeric 和时间类型。列的 `nativeTypeName` 保存 OID 的十进制文本。bytea 需要 `bytea_output=hex`。

## MongoDB

通过 [OP_MSG](https://www.mongodb.com/docs/manual/reference/mongodb-wire-protocol/) 直连单个服务端。连接时发送 hello，可使用 SCRAM-SHA-256，默认认证库为 admin。没有集群发现、选主、连接池、压缩或自动重试。

- `Document` 有序保存 [BSON](https://bsonspec.org/spec.html) 元素。`doc["key"]` 对缺失返回 `None`，显式 null 返回 `Some(Bson.Null)`。ObjectId 为 12 字节，DateTime 为 Unix 毫秒，二进制值保留 subtype，Decimal128 保留 16 个原始字节。
- `command` 的首字段是命令名，驱动添加 `$db`。命令和批量写入使用一个 BSON 文档，上限 16 MiB，调用者自行拆分更大的批次。写命令返回原始成功文档。命令失败、写入错误和写关注错误会抛出带错误码的 `MongoException`。
- `find`、`aggregate` 返回文档流，消费完当前批次后才发送 getMore。提前关闭会发送 killCursors，连接正常关闭时也回收仍活动的集合游标。直接用 `command` 获取的原始游标由调用者管理。

## SurrealDB

使用 [HTTP RPC](https://surrealdb.com/docs/reference/rest-api/rpc-protocol) 与 JSON 编码，支持匿名、Basic 和 Bearer。每次请求都携带命名空间与数据库，不跨请求维持 WebSocket 会话。默认总超时 30 秒，单次请求或响应正文上限 16 MiB，均可在 `open` 中配置。关闭自动跳转和重试。

`select/create/update/merge/delete` 接收表名或记录 ID 字符串。使用 `rpc` 可直接调用其他无状态方法。`query` 将变量对象作为独立参数发送，按语句返回结果。JSON 无法保留所有专有类型，记录 ID 等值以 JSON 表示为准。未实现实时订阅。

在 2.3.10 上，HTTP 响应可省略请求编号。3.3.0 会回传编号，驱动对存在的编号执行匹配。HTTP 状态错误和 RPC 错误由 `SurrealException.code` 标识，语句错误携带从零开始的 `statement`。多语句执行有错误不代表其他语句未生效。
