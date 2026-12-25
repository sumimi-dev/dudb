# dudb

[English](README.md) | 简体中文

给 AI agent 用的 DuckDB 发行版。

DuckDB 是引擎；这个是让它能被程序（而不只是被人）用起来的那一部分：
一个读查询计划并挑毛病的 linter · 一个跑 sqllogictest 文件的校验器 ·
一个由 Lua 驱动的数据生成器 · 一扇给 web app 用的 HTTP 门 · 一个 MCP 服务器。

命令叫 `dudb`。

## 装

```sh
cargo install dudb
```

DuckDB 2.0 是链进去的，所以这个二进制是一个自给自足的文件：拷走就能跑。
（第一次编要花点时间，DuckDB 是从源码编的。）

### 用已经编好的那个 DuckDB 来编

`cargo install dudb` 是从源码编 DuckDB 的，而那占了整个编译时间的大头。
发行版不是这样：它们链的是 [duckdbx](https://github.com/sumimi-dev/duckdbx)
按目标编一次、发出来的那份。

```sh
cargo install duckdbx-cli
export DUCKDB_LIB_DIR="$(duckdbx fetch --target x86_64-unknown-linux-gnu)"
export DUCKDB_STATIC=1
cargo build --release --no-default-features --features duckdb-prebuilt
```

**两个变量都要有**，少哪一个，编译器说的都不一样：

| 少了哪个 | 编译时说的是什么 |
| --- | --- |
| `DUCKDB_LIB_DIR` | `DUCKDB_LIB_DIR is not set …` —— build script 停住并把变量名说出来 |
| `DUCKDB_STATIC` | `ld: library 'duckdb' not found`（Apple）· `unable to find library -lduckdb`（lld）· `cannot open input file 'duckdb.lib'`（MSVC） |

**链接失败时**，每个链接器各说各的那张表在
[duckdbx 的 README](https://github.com/sumimi-dev/duckdbx#when-the-link-fails) 里。

## 用

```sh
dudb --db analytics.duckdb sql "SELECT country, count(*) FROM events GROUP BY 1"
dudb --db analytics.duckdb lint "SELECT * FROM events JOIN sessions USING (id)"
dudb validate tests/events.slt
dudb gen script.lua --out events.parquet
dudb --db analytics.duckdb serve --port 8787
dudb --db analytics.duckdb mcp
```

### 跑一条查询

`dudb sql` 默认打一张表，程序读的时候用 `--format json` 或 `--format jsonl`。
`--json` 把整个答案给成一个对象：行、行数、跑了多久。

```sh
dudb --json sql "SELECT 1 AS one, 'two' AS two"
```

```json
{
  "columns": ["one", "two"],
  "rows": [{ "one": 1, "two": "two" }],
  "row_count": 1,
  "elapsed_ms": 0.4
}
```

### 给一条查询挑毛病

`dudb lint` 向 DuckDB 要计划，说出哪里贵：没有过滤条件的整表读、没有条件的 join、
给所有行排序。出现的是 error 而不是 warning 时退出码是 1，所以它能进流水线。

```sh
dudb lint "SELECT * FROM a, b"
```

```
  error  cartesian-product      joins two tables without a condition, so every row meets every row
```

### 校验查询

`dudb validate` 跑 sqllogictest 文件：`statement ok` · `statement error` ·
以及 `query` 后面跟着 `----` 的期望行。排序模式 `rowsort` 与 `valuesort` 都认。

```
statement ok
CREATE TABLE t (a INT, b TEXT);

query IT rowsort
SELECT a, b FROM t;

----
1  one
2  two
```

### 造数

`dudb gen` 跑一个 Lua 脚本。脚本每一行调一次 `emit{...}`；列要么由脚本声明，
要么从第一行推出来。

```lua
columns = { id = "BIGINT", country = "VARCHAR" }

for i = 1, 1000 do
  emit { id = i, country = "US" }
end
```

```sh
dudb gen script.lua --out events.parquet
```

### 扩展

```sh
dudb ext install httpfs
dudb ext list
```

引擎能打开一个扩展并调用它 —— 这个能力在引擎里，而
[duckdbx](https://github.com/sumimi-dev/duckdbx) 发出来的那个 DuckDB 带着它
（包自己的检查会在断网时加载一个）。官方的扩展是**签过名的**，所以加载时不需要
什么设置；自己编的扩展没有签名，要在**开库的时候**给
`allow_unsigned_extensions`（之后再 `SET` 是不行的）。

```sh
dudb --allow-unsigned-extensions sql "LOAD '/path/to/thing.duckdb_extension'"
# 没有地方放参数的服务，用环境变量：
DUCKDB_ALLOW_UNSIGNED_EXTENSIONS=1 dudb sql "LOAD '/path/to/thing.duckdb_extension'"
```

这个开关默认是关的，对官方扩展没有任何影响。没签名的扩展被拒绝时，dudb 会把
「怎么加载它」说出来 —— DuckDB 自己的那句话不会。

### 服务与讲 MCP

`dudb serve` 开一扇带 JSON API 的 HTTP 门：`GET /health` · `GET /tables` ·
`GET /schema` · `POST /query` · `POST /lint`。画图的那个 web app 是另一个项目；
这只是它敲的那扇门。

`dudb mcp` 在 stdin 与 stdout 上讲 MCP，三个工具：`sql` · `lint` · `tables`。
与人从命令行上用的是同一套工具，所以 agent 与人读的是同一个库、同一种读法。

## 发版

版本在 `Cargo.toml` 里。发一版：

```sh
# 先把版本号改掉，然后：
git tag v0.1.2
git push origin v0.1.2
```

GitHub Actions 接着把 crate 发到 crates.io，为 macOS、Linux 与 Windows 编出二进制，
放进一个 GitHub Release。

**这些二进制链的是 [duckdbx](https://github.com/sumimi-dev/duckdbx) 发出来的那个
DuckDB** —— 在那边按目标编一次，发之前先检查过。发版这边自己不编 DuckDB，也没有
兜底：悄悄自己编了一份引擎的发版，就不是本来要发的那一版。

## 许可

Apache-2.0，见 [LICENSE](LICENSE)。
