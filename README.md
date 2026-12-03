# Server Backup Manager

[![Release](https://img.shields.io/github/v/release/a06342637/ali-oss?display_name=tag&sort=semver)](https://github.com/a06342637/ali-oss/releases/latest)
[![Tests](https://github.com/a06342637/ali-oss/actions/workflows/test.yml/badge.svg)](https://github.com/a06342637/ali-oss/actions/workflows/test.yml)
[![License](https://img.shields.io/github/license/a06342637/ali-oss)](LICENSE)

> Dujiao-Next、Komari、哪吒、自定义目录和 MySQL/MariaDB 的统一备份方案；支持本地归档、阿里云 OSS、SFTP/SSH 双远端、定时任务、完整性校验和备份历史。

面向 Debian / Ubuntu 服务器的专业交互式备份管理器。一个脚本统一管理数据源、本地归档、远端同步、保留策略、定时任务、完整性校验和执行历史。当前仍是“一个活动任务配置”，可随时在五种类型之间切换。

当前版本：`v1.5.0`

本次更新：哪吒改用不停机 SQLite 在线快照，保留数据库与配置，排除 TSDB 历史文件；新增删除旧配置和备份计划任务的菜单及 `reset` 命令；兼容旧哪吒归档。Docker/systemd/OpenRC 自动识别、Komari 在线备份及 Region ID 校验继续支持。

## 功能概览

### 备份任务类型

1. **发卡备份（Dujiao-Next）**
   - SQLite + Redis 官方 Compose 方案
   - PostgreSQL + Redis 官方 Compose 方案
   - 官方一键安装和手工二进制/systemd 的 SQLite 方案
   - 数据库、上传文件与关键配置完整归档
2. **探针备份（Komari）**
   - 自动识别 Docker 容器 `/app/data` 的宿主机挂载
   - 自动识别官方二进制/systemd 的工作目录与 `data/`
   - SQLite Online Backup，一致处理 WAL 数据库
   - 完整归档主题和其他 data 文件
3. **自定义目录备份**
   - 自定义任务名称和任意绝对目录
   - 支持目录路径包含空格
   - 归档前检查真实路径、递归风险、可读性和文件类型
4. **MySQL / MariaDB 数据库备份**
   - 自动扫描本机客户端、安装包、systemd 服务和 Docker 数据库容器
   - 支持宿主机 TCP、Unix Socket、远程 MySQL、Docker 容器内本地连接
   - 支持指定数据库、全部业务数据库或全实例备份
5. **探针备份（哪吒 Dashboard）**
   - 自动识别 Docker 数据挂载、systemd 工作目录和官方 OpenRC 部署
   - 不停机 SQLite Online Backup，包含 WAL 中已提交的数据
   - 包含 `data/config.yaml`、`sqlite.db`，及存在时的 `backup.yaml`
   - 保存 Compose、`.env` 和独立部署服务定义，排除 TSDB 历史文件

### 存储目标

- 本地安全归档（始终生成）
- 阿里云 OSS
- SFTP / SSH
- OSS + SFTP 双远端
- 仅本地（不推荐作为唯一副本）

所有任务复用同一条可靠链路：

```text
检查数据源
  -> 创建一致性归档
  -> 生成 SHA256SUMS
  -> 校验本地包
  -> 上传 OSS/SFTP
  -> 核对远端大小与 SHA256
  -> 执行保留策略
  -> 写入结构化历史
```

> 为兼容旧安装，命令、安装目录和 systemd 单元仍使用 `dujiao-backup` 名称。升级不会覆盖配置、SSH 密钥、日志或已有归档。

## 一键安装

使用 `root` 登录服务器：

```bash
curl -fsSL https://raw.githubusercontent.com/a06342637/ali-oss/main/dujiao-backup.sh \
  -o /tmp/dujiao-backup.sh && \
bash /tmp/dujiao-backup.sh install
```

新安装向导会依次完成：

1. 选择 OSS、SFTP、双远端或仅本地
2. 配置并测试远端连接
3. 选择五种备份任务之一
4. 自动识别或交互配置数据源
5. 设置当前任务类型的保留数量
6. 配置 systemd 定时任务
7. 可选立即生成第一份备份

备份类型、已识别的独角数安装目录、部署模式和 PostgreSQL 容器名支持直接回车确认；输入新值即可修改。无法识别的必填项仍需输入。远端凭据与危险操作仍要求明确确认，密码输入不会回显。

## 管理菜单

安装后执行：

```bash
dujiao-backup
```

主菜单：

```text
  1) 立即执行当前备份任务
  2) 查看当前备份任务（数据源/目标/计划/最近结果）
  3) 统一配置中心（任务类型/目录/MySQL/OSS/SFTP/定时）
  4) 定时任务快捷管理
  5) 查看备份历史（执行记录 + 全部本地归档）
  6) 查看远端归档历史（OSS/SFTP）
  7) 校验备份包
  8) 测试远端连接
  9) 查看最近 100 行运行日志
 10) 检查并执行在线升级
 11) 显示宝塔计划任务命令
 12) 卸载管理器
 13) 删除旧配置和备份计划任务
  0) 退出
```

统一配置中心支持随时修改：

- 当前任务类型及其数据源
- 自定义目录任务名称和源目录
- MySQL 连接方式、容器、地址、端口、Socket、用户、密码和备份范围
- 保留数量
- OSS 全部参数和版本控制删除策略
- SFTP 主机、端口、用户、目录、主机指纹和专用密钥
- systemd 定时间隔
- 删除当前配置或本管理器的计划任务

系统当前采用**单个当前任务**模型。切换任务类型不会删除原任务归档；保留策略只清理当前任务类型的标准文件名，历史页面会集中显示五种类型的所有归档。

## 自定义目录备份

在“统一配置中心 -> 管理备份任务类型和数据源”中选择：

```text
3) 自定义目录
```

需要输入：

- 任务名称，例如 `商城附件`
- 源目录绝对路径，例如 `/var/www/shop storage`

每份 `directory-YYYYMMDD-HHMMSS.tar` 包含：

```text
directory.tar.gz
manifest.txt
SHA256SUMS
```

`directory.tar.gz` 内是源目录中的完整相对目录树。`manifest.txt` 记录任务名称、原始目录、主机、时间、文件数量和源数据大小。

### 目录安全策略

脚本会拒绝：

- `/` 根目录
- 含 `..` 的非规范路径
- 备份输出目录及会包含输出目录的父目录，防止递归归档
- 源目录本身为符号链接
- 目录中的符号链接、设备文件、FIFO、Socket 等特殊文件
- 不可读文件

该策略让归档可以做严格的类型和路径校验。若业务目录确实依赖符号链接，应改为备份链接指向的真实数据目录。

目录备份属于文件级快照。高频写入应用应在备份窗口暂停写入，或先创建 LVM/ZFS/Btrfs/云盘快照，再将快照挂载目录配置为数据源。

如果 `tar` 报 `file changed as we read it`，脚本会明确说明源目录在备份时仍有写入，并停止发布、上传和保留清理。不要忽略此错误：正在运行的哪吒请改选 **5) 哪吒备份**，Komari 请改选 **2) Komari**。首次备份失败时配置仍会保存，修正任务后可直接执行 `dujiao-backup backup`，不必重装。

### 恢复目录备份

```bash
mkdir -p /root/restore-directory
cd /root/restore-directory
tar -xf /opt/dujiao-backup/backups/directory-YYYYMMDD-HHMMSS.tar
tar -xzf directory.tar.gz
```

恢复前建议先运行：

```bash
dujiao-backup verify /opt/dujiao-backup/backups/directory-YYYYMMDD-HHMMSS.tar
```

## MySQL / MariaDB 备份

在任务类型中选择：

```text
4) MySQL 数据库
```

### 自动扫描

配置向导会显示：

- 宿主机上的 `mysql` / `mariadb` 查询客户端
- `mysqldump` / `mariadb-dump` 导出工具
- 已运行的 `mysql`、`mariadb`、`mysqld` systemd 服务
- 已安装的 MySQL、MariaDB、Percona 软件包
- 运行中的 MySQL、MariaDB、Percona Docker 容器

如果选择宿主机或远程连接但客户端缺失，向导可使用 `apt-get` 自动安装 `default-mysql-client`，并在必要时回退到 `mariadb-client`。

### 连接模式

1. **宿主机 TCP**
   - 本机监听地址
   - 远程 MySQL / MariaDB
2. **宿主机 Unix Socket**
   - 自动探测常见 Socket 路径
3. **Docker 容器内本地连接**
   - 自动识别常见数据库镜像
   - 在容器内通过本地 Socket 执行客户端

### 数据库范围

- **指定数据库**：英文逗号分隔，例如 `shop,analytics`
- **全部业务数据库**：运行时自动发现，并排除：
  - `information_schema`
  - `performance_schema`
  - `mysql`
  - `sys`
- **全实例**：包括 `mysql`/`sys` 与账户权限数据（虚拟库由服务端生成），需要较高权限

每份 `mysql-YYYYMMDD-HHMMSS.tar` 包含：

```text
database.sql.gz
manifest.txt
SHA256SUMS
```

导出默认使用：

```text
--single-transaction
--quick
--routines
--events
--triggers
--hex-blob
--default-character-set=utf8mb4
```

这会为 InnoDB 表创建不停机一致性逻辑备份，并包含存储过程、事件和触发器。MyISAM 等非事务表无法获得与 InnoDB 相同的事务快照保证；这类数据库建议在备份窗口锁定写入或使用物理快照方案。

### MySQL 权限建议

备份账号至少需要所选数据库的读取和视图权限，并按实际对象授予事件、触发器和存储过程相关权限。全实例备份还需要读取系统对象所需权限。

建议创建专用最小权限账号，不要长期使用业务应用账号。脚本不会把密码放入命令行；运行时使用权限为 `0600` 的临时 `defaults-extra-file`，Docker 模式通过标准输入送入容器内临时文件，退出即删除。

MySQL 密码保存在：

```text
/opt/dujiao-backup/config.conf
```

该文件会强制设置为 `root:root 0600`，菜单和日志只显示“已保存”，不会回显密码。

### 恢复 MySQL 备份

```bash
mkdir -p /root/restore-mysql
tar -xf /opt/dujiao-backup/backups/mysql-YYYYMMDD-HHMMSS.tar \
  -C /root/restore-mysql
gzip -cd /root/restore-mysql/database.sql.gz \
  | mysql --user=root --password
```

请先在隔离实例验证恢复，再用于生产环境。

## Dujiao-Next 发卡备份

按[官方部署文档](https://dujiao-next.com/deploy/)支持：

- 方案 A：SQLite + Redis
- 方案 B：PostgreSQL + Redis
- 官方一键安装、手工二进制/systemd：SQLite，`config.yml`、`db/` 和 `uploads/`

安装向导从 Docker Compose 项目标签、容器挂载、systemd 工作目录及 `/opt`、`/srv`、网站目录等常见位置查找安装。默认目录不是固定猜测值：找到一个实例时显示实际目录，回车采用；多个实例时先列出供选择；找不到时要求手动填写。手动改目录后，会重新识别该目录的配置和容器。

数据库类型以 `database.driver` 为准，兼容引号和行尾注释。PostgreSQL 容器根据当前项目或数据挂载关联，不会因另一站点存在 `dujiaonext-postgres` 就判断当前站点使用 PostgreSQL。容器改名、SQLite 数据库文件改名、上传目录使用其他宿主机挂载均可识别；保存后会保留路径，并在备份时复核容器挂载。

支持官方 `docker-compose.sqlite.yml` / `docker-compose.postgres.yml`、常规 `compose.yml` / `compose.yaml` / `docker-compose.yml` / `docker-compose.yaml`，以及 Compose 标签标明的单个自定义文件。二进制安装不要求 Docker、`.env` 或 Compose 文件。Docker 数据必须挂载到宿主机；使用多份 Compose 文件叠加的部署需先合并配置。PostgreSQL 备份目前仍需可运行的 Docker 数据库容器。

每份 `dujiao-next-YYYYMMDD-HHMMSS.tar` 包含：

```text
database.sqlite 或 database.dump
uploads.tar.gz
config.tar.gz
manifest.txt
SHA256SUMS
```

SQLite 使用 Online Backup；PostgreSQL 使用 custom-format `pg_dump` 并通过 `pg_restore --list` 校验。Redis 仅作为缓存和队列，不包含在业务备份中。

PostgreSQL 导出读取应用当前 `database.dsn` 的数据库名称，支持 libpq 连接串和 PostgreSQL URI；不会因为容器初始化时的 `POSTGRES_DB` 未更新而导出旧库。无法可靠解析库名时会拒绝导出。旧配置没有 DSN 时，仍兼容容器的默认库名。

`config.tar.gz` 始终包含实际使用的 `config.yml`（官方 Compose 保留 `config/config.yml` 路径）；`.env` 和 Compose 文件存在时一同归档。`uploads.tar.gz` 内统一为 `uploads/`，恢复到实际上传目录即可。配置中的 `app.secret_key` 会随对应数据库一起备份，详见[官方备份与恢复文档](https://dujiao-next.com/deploy/backup)。

每轮备份都会在上传和保留策略之前完整校验新归档；无效的新归档会删除并记录失败，已有备份会保留。历史归档在首次上传或补传之前也会校验。SFTP 校验失败会停止原子改名，保留原有远端文件；连接失败会明确返回失败。安装和在线升级先写入同目录临时脚本并检查语法，再原子替换入口，写入失败时保留原程序。

## Komari 探针备份

脚本自动扫描 Docker 容器和 systemd 服务：Docker 通过 Inspect 查找 `/app/data` 的唯一宿主机挂载，并在每次备份前复核；官方二进制安装从服务的 `WorkingDirectory/data` 查找 `komari.db`，兼容默认 `/opt/komari/data`。多个实例会列出供选择，识别值可确认或修改；手工二进制部署也可直接填写实际 data 目录，无需 Docker。

每份 `komari-YYYYMMDD-HHMMSS.tar` 包含：

```text
data.tar.gz
manifest.txt
SHA256SUMS
```

对于 WAL 模式 SQLite，脚本会：

1. 复制除 `komari.db` 及 `-wal`、`-shm`、`-journal` 外的普通文件
2. 使用 SQLite Online Backup 生成一致的 `komari.db`
3. 执行 `PRAGMA quick_check`
4. 重新打包完整 `data/` 目录

## 哪吒 Dashboard 备份

在任务类型中选择 **5) 哪吒**。依据[哪吒官方手动备份与迁移说明](https://nezha.wiki/guide/q5.html)，默认面板目录是 `/opt/nezha/dashboard`：

- Docker：识别官方哪吒镜像、容器 `/dashboard/data` 的宿主机挂载和 Compose 项目目录；容器改名也可识别。
- systemd：从哪吒 Dashboard 服务的 `WorkingDirectory` 识别面板目录。
- OpenRC：识别官方 `nezha-dashboard` 服务和默认目录，也可手动指定服务和目录。

多个实例会列出供选择；部署方式、容器/服务名和面板目录都可修改，保存前再次验证。不会把 Agent 服务当成 Dashboard。

每份 `nezha-YYYYMMDD-HHMMSS.tar` 包含：

```text
dashboard.tar.gz
manifest.txt
SHA256SUMS
```

`dashboard.tar.gz` 内统一为 `dashboard/`，备份范围为：

- `dashboard/data/sqlite.db`：SQLite 在线一致性快照，包含已提交的 WAL 数据。
- `dashboard/data/config.yaml`：面板配置。
- `dashboard/data/backup.yaml`：存在时保存内置备份设置。
- 面板目录内存在的 `.env`、`docker-compose.yaml/yml`、`compose.yaml/yml`。
- 独立安装的 `dashboard/backup-service.txt`：服务定义参考副本。

**Dashboard 和 Agent 在备份期间保持运行，脚本不调用面板启停命令。** SQLite Online Backup 把数据库单独写入临时快照，再校验并打包；运行中的数据库主文件、WAL、SHM 不会直接复制进归档。配置在快照前后比较，若发生变化会重试；持续变化或快照失败时不会发布无效归档。

**TSDB 历史文件不包含在新归档中**，不受 TSDB 目录名、外部挂载或环境变量设置路径的影响。备份数据库和配置可以恢复账号、服务器列表、告警、通知、任务等面板数据；TSDB 曲线历史需另行保存才能恢复。脚本也不修改现有 TSDB 配置或原文件。

当前支持标准 `data/config.yaml`、`data/sqlite.db` 布局。自定义 `-c/-db` 或单独覆盖核心文件的 Docker 挂载仍会拒绝，以避免备份到旧的默认文件。核心文件的符号链接与特殊文件拒绝；TSDB 等未归档目录不递归读取。反向代理、证书和程序运行环境请另行准备。

新哪吒归档使用 `backup_format=2`，`v1.4.0` 的 `backup_format=1` 完整目录归档仍可校验与恢复。Dashboard v2.8.0 及以上也可使用[官方内置加密备份](https://nezha.wiki/guide/backup.html)；本脚本使用 TAR 归档，按下面的手动流程恢复。

### 恢复哪吒备份

```bash
dujiao-backup verify /opt/dujiao-backup/backups/nezha-YYYYMMDD-HHMMSS.tar
mkdir -p /root/restore-nezha
tar -xf /opt/dujiao-backup/backups/nezha-YYYYMMDD-HHMMSS.tar -C /root/restore-nezha
tar -xzf /root/restore-nezha/dashboard.tar.gz -C /root/restore-nezha
```

恢复时仍需停止目标面板：先使用相同或兼容的 Dashboard 版本，保留旧数据，再将解出的 `dashboard/data/` 放到目标实际数据目录，保留权限和所有权。不要让旧的 `sqlite.db-wal`、`sqlite.db-shm`、`sqlite.db-journal` 留在恢复后的数据库旁，建议将旧 data 目录移到单独的保留位置后恢复。新归档不含 TSDB 历史，面板启动后会重新积累。Docker 可执行 `docker stop --time 60 <容器名>` / `docker start <容器名>`；独立安装使用 `systemctl stop/start nezha-dashboard` 或 `rc-service nezha-dashboard stop/start`。程序、Compose 和服务定义需按目标机器的架构、路径、镜像版本核对后使用。

恢复后直接启动，检查登录、Agent 重连、配置和历史数据。不要再次运行哪吒“安装面板/修改配置”，避免覆盖已恢复的配置；迁移和详细启停步骤请参照官方说明。

## 阿里云 OSS

配置项：

- AccessKey ID / Secret
- Region ID，例如 `cn-hangzhou`
- Endpoint，例如 `oss-cn-hangzhou.aliyuncs.com`
- Bucket
- Bucket 内保存目录
- Bucket 是否开启版本控制
- 超出保留数时是否永久删除对象全部历史版本

Region ID 使用[阿里云 OSS 官方地域列表](https://help.aliyun.com/zh/oss/user-guide/regions-and-endpoints)校验：香港填写 `cn-hongkong`，`oss-cn-hongkong` 属于 Endpoint 的前半段，输入后会被拒绝并要求重填。常规 OSS Endpoint 还会检查与 Region ID 是否一致；地域列表若日后新增地域，需要随脚本更新。

上传后脚本会核对：

- OSS 对象大小
- `X-Oss-Meta-Dujiao-Sha256` 元数据

AccessKey 不会进入 systemd 单元或宝塔命令。建议使用最小权限 RAM 用户。

如果 Bucket 启用版本控制但未选择“永久删除全部历史版本”，请在 OSS 控制台配置历史版本和 DeleteMarker 生命周期规则。

## SFTP / SSH

配置项：

- 主机名或 IP
- SSH/SFTP 端口
- 用户名
- 首次授权密码
- 远端专用保存目录

脚本会生成专用 Ed25519 密钥。密码只用于首次安装公钥，不保存；首次连接需确认主机指纹，后续固定使用 `known_hosts`。

上传流程使用：

1. `.partial` 临时文件
2. 远端直接计算 SHA256
3. 与本地 SHA256 比较
4. 原子改名为最终归档名

## 备份历史与任务展示

### 当前任务

```bash
dujiao-backup status
```

按区域显示：

- 任务类型和源数据详细信息
- 归档文件规则
- 本地、OSS、SFTP 目标状态和路径
- 保留数量与定时状态
- 当前类型归档数量和最新归档
- 最近一次成功或失败结果

### 执行与归档历史

```bash
dujiao-backup history
```

历史分为两部分：

1. **结构化执行记录**：开始/完成时间、耗时、任务类型、任务名称、归档、大小、目标和失败阶段
2. **本地归档历史**：五种任务的归档按时间倒序显示，并标明 OSS/SFTP 校验标记状态

历史记录文件：

```text
/opt/dujiao-backup/state/backup-history.tsv
```

最多保留 2000 条，超过后压缩为最近 1000 条。升级前已有归档即使没有结构化执行记录，也会出现在归档历史中。

## 保留、补传与失败恢复

- 保留数量按**当前任务类型**独立应用
- 标准归档名才允许自动清理
- 先确认启用的远端已经完成校验，再删除最旧本地归档
- 远端缺少本地保留归档时，下次执行会自动补传
- 上传失败时保留本地归档和失败历史，不会误报成功
- 切换任务类型不会删除其他类型历史

## 定时任务

### systemd

菜单支持按“天 + 小时 + 分钟”设置间隔，最短 1 分钟。服务使用互斥锁，重复触发不会并发执行。

```bash
systemctl status dujiao-backup.timer
systemctl list-timers dujiao-backup.timer
```

### 宝塔计划任务

任务类型选择“Shell 脚本”，用户使用 `root`：

```bash
/usr/local/bin/dujiao-backup backup --scheduled
```

使用宝塔计划任务时，应停用内置 systemd 定时，防止重复触发。

## 常用命令

```bash
dujiao-backup                   # 管理菜单
dujiao-backup backup            # 执行当前任务
dujiao-backup status            # 当前任务详情
dujiao-backup history           # 执行记录和本地归档历史
dujiao-backup configure         # 统一配置中心
dujiao-backup reset             # 删除旧配置或本管理器的计划任务
dujiao-backup test              # 测试已启用远端
dujiao-backup list-local        # 全部本地归档
dujiao-backup list-remote       # OSS/SFTP 远端归档
dujiao-backup verify            # 校验当前任务最新归档
dujiao-backup verify /path/a.tar
dujiao-backup logs
dujiao-backup update
dujiao-backup version
```

## 清除旧配置和计划任务

运行 `dujiao-backup reset`，或从主菜单 **13) 删除旧配置和备份计划任务** 进入。配置中心也提供此入口，定时任务菜单可单独删除计划。

可选择：

1. **仅删除计划任务**：停用并删除 `dujiao-backup.timer/service`、其标准 `.conf` 覆盖配置和 root crontab 中直接调用本管理器的备份命令，配置里的定时启用标记改为关闭。
2. **删除配置和计划任务**：完成上述清理后删除 `config.conf` 及未完成写入的临时配置，可使用 `dujiao-backup install` 从头配置。

清理需要输入 `DELETE-SCHEDULES` 或 `DELETE-CONFIG` 确认。已有备份、日志、运行历史和 SSH 密钥保留；不会操作哪吒或 Komari 的服务。备份正在执行时会拒绝清理。配置缺失或损坏也可直接使用 `reset` 清除残留。

root cron 清理只匹配直接执行 `dujiao-backup backup`、已安装脚本或命令入口的任务，保留其他任务、环境变量和注释。通过宝塔生成的包装脚本及面板内的计划任务记录，请在宝塔计划任务页面删除。

## 文件位置

```text
/opt/dujiao-backup/
├── dujiao-backup.sh
├── config.conf                 # root:root 0600
├── backups/
├── keys/
│   ├── sftp_ed25519
│   ├── sftp_ed25519.pub
│   └── known_hosts
├── logs/
│   └── dujiao-backup.log
├── state/
│   ├── backup-history.tsv
│   └── *.ok                    # 远端上传校验标记
└── tmp/
```

日志达到 10 MiB 自动轮转，保留 5 份历史日志。

## 安全设计

- 必须使用 root 运行
- 配置、日志、状态、密钥和本地归档默认权限 `0700/0600`
- 配置写入使用临时文件和原子替换
- AccessKey 和数据库密码不显示、不写命令行
- SFTP 密码不保存
- SSH 主机指纹固定
- 本地归档先写隐藏 `.partial`，校验后原子改名
- 外层和内层 TAR 都检查固定文件、成员类型、重复成员和路径穿越
- 所有归档包含 SHA256 清单
- OSS 和 SFTP 上传后都做远端校验
- `flock` 防止并发备份

## 升级兼容

```bash
dujiao-backup update
```

`v1.5.0` 保持 `CONFIG_VERSION=1`，旧配置可直接加载：

- 旧配置没有新增字段时自动使用安全默认值
- 原 `dujiao` / `komari` 任务不受影响
- 原归档名、OSS/SFTP 标记和保留策略继续兼容
- 进入配置中心后可切换到 `directory`、`mysql` 或 `nezha`；旧 Komari 配置默认继续使用 Docker
- 已把 `/opt/nezha` 配置成自定义目录的用户，升级后请进入配置中心，改选 **5) 哪吒**并确认识别的部署方式
- 已配置为哪吒的任务升级后自动使用不停机备份；新归档排除 TSDB，旧完整目录归档仍可校验

## 系统要求

- Debian / Ubuntu
- root
- Bash 4.4+
- `apt-get`
- Docker 部署需要 Docker；Komari 和 Dujiao 的二进制 SQLite 模式无需 Docker；哪吒独立安装需要可管理面板的 systemd/OpenRC
- MySQL 宿主机模式需要 `mysql`/`mariadb` 和 `mysqldump`/`mariadb-dump`；向导可自动安装
- OSS 模式支持 amd64 / arm64 的 `ossutil`

## 开发与测试

```bash
bash -n dujiao-backup.sh
shellcheck -S warning -x dujiao-backup.sh tests/*.sh
bash dujiao-backup.sh self-test
```

GitHub Actions 包含：

- Bash 与 ShellCheck 静态检查
- Debian bookworm / trixie 自检
- Dujiao SQLite / PostgreSQL 集成测试
- Komari WAL 一致性测试
- 哪吒 Docker/systemd/OpenRC 识别、在线 WAL 快照恢复、配置变更重试、TSDB 排除与旧归档兼容测试
- 删除配置、定时器及 root cron，取消确认、运行互斥、失败保护和无关任务保留测试
- Region ID 错误输入拦截、Endpoint 地域匹配、Komari 二进制 WAL 在线快照恢复测试
- 自定义目录备份、恢复、保留与恶意链接拒绝测试
- MySQL/MariaDB TCP 与 Docker 模式备份、校验和真实恢复测试
- OSS 上传、补传、校验与保留测试
- SFTP 上传、补传、校验与保留测试

## License

[MIT](LICENSE)
