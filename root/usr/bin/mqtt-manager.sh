#!/bin/sh
# ============================================================
#  MQTT Manager backend - Mosquitto broker management script
#  Target: OpenWrt / ImmortalWrt / PonWrt (apk package manager)
# ============================================================

ACTION="$1"
PASSWD_FILE="/etc/mosquitto/passwd"
CERT_DIR="/etc/mosquitto/cert"
CONF_FILE="/tmp/mosquitto.generated.conf"

# ---------- helper ----------
pm_installed() {
    # apk (Alpine/PonWrt) or opkg (OpenWrt) both supported
    if command -v apk >/dev/null 2>&1; then
        apk list --installed 2>/dev/null | grep -q "^$1-"
    elif command -v opkg >/dev/null 2>&1; then
        opkg list-installed 2>/dev/null | grep -q "^$1 "
    else
        return 1
    fi
}

pm_install() {
    cd / 2>/dev/null   # 避免 apk post-install 因 cwd 无效报 fchdir: Not a directory
    if command -v apk >/dev/null 2>&1; then
        mkdir -p /lib/apk/exec 2>/dev/null
        apk add "$1" >/dev/null 2>&1
    elif command -v opkg >/dev/null 2>&1; then
        opkg update >/dev/null 2>&1
        opkg install "$1" >/dev/null 2>&1
    fi
}

# ---------- 密码文件兜底 ----------
# 确保 password_file 指向的文件真实存在、属主 root:root、权限 644、目录 755，
# 并确认 mosquitto 用户可读。否则 mosquitto 启动即报
# "Error: Unable to open pwfile" 并进入 crash loop。
# 用法: ensure_pwfile  (无参数，自动从 UCI 读取 password_file 路径)
ensure_pwfile() {
    PF=$(uci -q get mosquitto.mosquitto.password_file 2>/dev/null)
    [ -z "$PF" ] && PF=$(uci -q get mosquitto.@mosquitto[0].password_file 2>/dev/null)
    [ -z "$PF" ] && PF="$PASSWD_FILE"
    # 断链符号链接会让 mosquitto 打不开，直接清掉
    [ -L "$PF" ] && rm -f "$PF" 2>/dev/null
    # 文件不存在 -> 自动创建空文件
    if [ ! -f "$PF" ]; then
        mkdir -p "$(dirname "$PF")" 2>/dev/null
        : > "$PF" 2>/dev/null
        echo ">>> 密码文件缺失，已创建空文件: $PF"
    fi
    # 目录权限（mosquitto 用户需可进入读取）
    DIR=$(dirname "$PF")
    chmod 755 "$DIR" 2>/dev/null
    # 文件属主/权限：root:root + 644（mosquitto 2.0.x 要求 mosquitto 用户可读）
    chown root:root "$PF" 2>/dev/null
    chmod 644 "$PF" 2>/dev/null
    # 校验 mosquitto 用户是否真的可读
    if command -v su >/dev/null 2>&1 && id mosquitto >/dev/null 2>&1; then
        if ! su -s /bin/sh mosquitto -c "test -r '$PF'" 2>/dev/null; then
            echo ">>> ⚠️ mosquitto 用户无法读取 $PF，已尝试修正权限"
            chmod 644 "$PF" 2>/dev/null
            chmod 755 "$DIR" 2>/dev/null
        fi
    fi
    # 空密码文件 + 禁止匿名 = 无任何客户端可连接，明确提示
    if [ ! -s "$PF" ] && [ "$(uci -q get mosquitto.mosquitto.allow_anonymous 2>/dev/null)" != "true" ]; then
        echo ">>> ⚠️ 密码文件为空且禁止匿名，当前无任何可用用户，请到「用户管理」添加账号"
    fi
    # 让 UCI 指向真实存在的路径（避免指向别处的陈旧值）
    CUR=$(uci -q get mosquitto.mosquitto.password_file 2>/dev/null)
    if [ "$CUR" != "$PF" ]; then
        uci -q set mosquitto.mosquitto.password_file="$PF" 2>/dev/null
        uci -q commit mosquitto 2>/dev/null
    fi
}

# ---------- 启动失败诊断 ----------
# 只从 logread 抓日志时，procd 的 "Instance mosquitto::instance1 s in a crash
# loop N crashes" 会把 mosquitto 自己的错误行全部挤出尾部，前端只看到 crash
# loop 却看不到原因。这里直接实测：二进制是否存在、动态库是否完整、端口是否
# 被占、配置能否被 mosquitto 接受，最后用前台试跑拿到真实报错。
mosquitto_diag() {
    CONF="$CONF_FILE"
    echo "--- 诊断 ---"

    # 1) 可执行文件（固件升级 / 包被移除后最常见）
    if ! command -v mosquitto >/dev/null 2>&1; then
        echo "[1] ❌ 未找到 mosquitto 可执行文件：服务端未安装，procd 反复拉起失败"
        echo "    → 到「组件管理」重新安装 mosquitto"
        return 0
    fi
    echo "[1] ✅ 可执行文件 $(command -v mosquitto)"

    # 2) 动态库缺失（快照固件 ABI 升级后最常见：动态链接器在 main() 之前就失败，
    #    所以 syslog 里没有一行 mosquitto，只有 procd 的 crash loop）
    MISSING=$(ldd "$(command -v mosquitto)" 2>&1 | grep -E "not found|No such file" | grep -oE 'lib[a-zA-Z0-9._+-]+\.so(\.[0-9]+)*' | sort -u | tr '\n' ' ')
    if [ -n "$MISSING" ]; then
        echo "[2] ❌ 缺少动态库: $MISSING"
        echo "    → 点「修复依赖」，或执行: apk update && apk add --force-overwrite --upgrade mosquitto"
    else
        echo "[2] ✅ 动态库完整"
    fi

    # 3) 配置文件
    if [ ! -f "$CONF" ]; then
        echo "[3] ❌ 未生成 $CONF（init 脚本未成功生成配置）"
    else
        echo "[3] ✅ 配置文件存在 ($(wc -c < "$CONF" 2>/dev/null) 字节)"
    fi

    # 4) 端口占用：取 conf 里第一个端口
    PORT=$(awk '/^port /{print $2; exit} /^listener /{print $2; exit}' "$CONF" 2>/dev/null)
    [ -z "$PORT" ] && PORT=1883
    HOLDER=$( (netstat -lnp 2>/dev/null || ss -lnp 2>/dev/null) | grep -E ":$PORT[[:space:]]" | grep -v mosquitto | head -1 )
    if [ -n "$HOLDER" ]; then
        echo "[4] ❌ 端口 $PORT 被其他进程占用: $HOLDER"
    else
        echo "[4] ✅ 端口 $PORT 未被占用"
    fi

    # 5) 前台试跑：唯一能拿到真实报错的手段（后台启动的 stderr 常被丢弃）
    if [ -f "$CONF" ]; then
        echo "[5] 前台试跑 mosquitto -c $CONF（3 秒）:"
        if command -v timeout >/dev/null 2>&1; then
            RUNOUT=$(timeout 3 mosquitto -c "$CONF" -v 2>&1 | head -20)
        else
            RUNOUT=$(mosquitto -c "$CONF" -v 2>&1 & sleep 3; kill $! 2>/dev/null)
        fi
        if [ -z "$RUNOUT" ]; then
            echo "    (无输出，可能已正常启动后被 timeout 结束)"
        else
            printf '%s\n' "$RUNOUT" | sed 's/^/    /'
        fi
    fi

    # 6) 密码文件可读性（上一版已知坑）
    PF=$(uci -q get mosquitto.mosquitto.password_file 2>/dev/null)
    [ -z "$PF" ] && PF="$PASSWD_FILE"
    if [ -f "$PF" ]; then
        echo "[6] 密码文件 $PF: $(ls -l "$PF" 2>/dev/null | awk '{print $1, $3":"$4, $5"字节"}')"
    else
        echo "[6] ❌ 密码文件不存在: $PF"
    fi
}

# procd 反复拉起失败时，绕过 init 脚本直接启动，先让服务可用
direct_start() {
    CONF="$CONF_FILE"
    [ -f "$CONF" ] || return 1
    command -v mosquitto >/dev/null 2>&1 || return 1
    mosquitto -c "$CONF" -d >/dev/null 2>&1
    sleep 2
    if pidof mosquitto >/dev/null 2>&1; then
        echo ">>> ✅ 已绕过 procd 直接启动 Mosquitto，服务当前可用"
        echo ">>> 注意：此方式不受 procd 看护，路由器重启后需再次点「启动」"
        return 0
    fi
    return 1
}

# 修复 mosquitto 动态库依赖缺失（典型：libwebsockets.so.21 找不到）
# 快照固件 r0-xxxx 会不定期重打包基础库，ABI 版本一变，mosquitto 就起不来，
# 而且因为失败发生在动态链接阶段，syslog 里没有任何 mosquitto 记录。
repair_mosquitto() {
    echo "--- 修复依赖 ---"
    BIN=$(command -v mosquitto 2>/dev/null)
    if [ -z "$BIN" ]; then
        echo ">>> 未安装 mosquitto，尝试安装"
    fi
    command -v apk >/dev/null 2>&1 || { echo ">>> 非 apk 系统，跳过自动修复"; return 1; }

    apk update >/dev/null 2>&1

    MISS=$(ldd "${BIN:-/usr/sbin/mosquitto}" 2>&1 | grep -E "not found|No such file" | grep -oE 'lib[a-zA-Z0-9._+-]+\.so(\.[0-9]+)*' | sort -u)
    PKGS=""
    for lib in $MISS; do
        case "$lib" in
            libwebsockets.so*)              PKGS="$PKGS libwebsockets-full libwebsockets" ;;
            libssl.so*|libcrypto.so*)       PKGS="$PKGS libopenssl3 libopenssl" ;;
            libcares.so*)                   PKGS="$PKGS libcares" ;;
            libcjson.so*)                   PKGS="$PKGS libcjson" ;;
            libuuid.so*)                    PKGS="$PKGS libuuid" ;;
            libmosquitto.so*)               PKGS="$PKGS libmosquitto" ;;
            *) ;;
        esac
    done
    if [ -n "$PKGS" ]; then
        echo ">>> 缺少: $(printf '%s' "$MISS" | tr '\n' ' ')"
        echo ">>> 尝试安装: $PKGS"
        apk add --force-overwrite $PKGS >/dev/null 2>&1
    fi

    # 兜底：按当前仓库版本整体重装 mosquitto，连带把 ABI 对齐的依赖拉齐
    echo ">>> 按仓库版本重装 mosquitto"
    apk add --force-overwrite --upgrade mosquitto >/dev/null 2>&1

    STILL=$(ldd "${BIN:-/usr/sbin/mosquitto}" 2>&1 | grep -E "not found|No such file")
    if [ -z "$STILL" ]; then
        echo ">>> ✅ 依赖已修复，现在可以启动 Mosquitto"
        return 0
    fi
    # ABI 版本漂移专用处置：二进制要 .so.N，磁盘上只有 .so.M。
    # 典型：mosquitto 要 libwebsockets.so.21，实际装的是 so.23 —— 快照仓库里
    # mosquitto 没跟着 libwebsockets 重建，apk --upgrade 又认为它已是最新。
    NEED=$(printf '%s\n' "$STILL" | grep -oE 'lib[a-zA-Z0-9._+-]+\.so\.[0-9]+' | sort -u | head -1)
    if [ -n "$NEED" ]; then
        NEED_BASE=$(basename "$NEED")
        LIB_BASE=$(printf '%s' "$NEED_BASE" | sed -E 's/\.so\.[0-9]+$//')
        HAVE=$(ls /usr/lib/${LIB_BASE}.so.* 2>/dev/null | head -1)
        if [ -n "$HAVE" ]; then
            echo ">>> 检测到 ABI 漂移：需要 $NEED_BASE，磁盘上只有 $(basename "$HAVE")"
            echo ">>> 原因：快照仓库中的 mosquitto 未随依赖库重建（仓库侧问题）"
            echo ">>> 处置方案(任选):"
            echo "    ① 换精简变体  apk del mosquitto && apk add mosquitto-nossl"
            echo "    ② 装正式版    wget <25.12仓库>/mosquitto-ssl-*.apk 后 apk add --allow-untrusted ./包名"
            echo "    ③ 临时软链    ln -sf $HAVE /usr/lib/$NEED_BASE"
            # 自动执行可逆的一步：软链兜底；链接后仍有缺库则回滚
            if ln -sf "$HAVE" "/usr/lib/$NEED_BASE" 2>/dev/null; then
                if ldd "${BIN:-/usr/sbin/mosquitto}" 2>&1 | grep -qE "not found|No such file"; then
                    echo ">>> 软链后仍缺库，已回滚软链"
                    rm -f "/usr/lib/$NEED_BASE"
                else
                    echo ">>> 已创建软链 $NEED_BASE -> $(basename "$HAVE")，依赖已满足"
                    return 0
                fi
            fi
            return 1
        fi
    fi

    echo ">>> ❌ 依赖仍未修复："
    printf '%s\n' "$STILL" | head -3 | sed 's/^/    /'
    echo ">>> 可尝试: apk del mosquitto && apk add mosquitto-nossl    # 精简版，无 websockets 依赖"
    return 1
}

# 启动前预检：二进制所需 .so 在本机不存在、但存在更高版本时，补一条软链。
# 场景：快照固件把 libwebsockets 升到 4.4(so.23)，而 mosquitto 二进制仍按
# 4.3(so.21) 编译 —— 链接阶段就失败，syslog 里没有一行 mosquitto。
ensure_mosquitto_runtime() {
    BIN=$(command -v mosquitto 2>/dev/null) || return 0
    NEED=$(ldd "$BIN" 2>&1 | grep -E "not found|No such file" | grep -oE 'lib[a-zA-Z0-9._+-]+\.so\.[0-9]+' | sort -u | head -1)
    [ -z "$NEED" ] && return 0
    BASE=$(basename "$NEED")
    LIBB=${BASE%%.so.*}
    HAVE=$(ls /usr/lib/${LIBB}.so.* 2>/dev/null | sort -V 2>/dev/null | tail -1)
    [ -z "$HAVE" ] && HAVE=$(ls /usr/lib/${LIBB}.so.* 2>/dev/null | tail -1)
    [ -z "$HAVE" ] && return 0
    if ln -sf "$HAVE" "/usr/lib/$BASE" 2>/dev/null; then
        echo ">>> 检测到 ABI 漂移，已补软链 $BASE -> $(basename "$HAVE")"
    fi
}

# ---------- status ----------
case "$ACTION" in
    status)
        if pidof mosquitto >/dev/null 2>&1; then
            echo "running"
        else
            echo "stopped"
        fi
        ;;

    restart)
        /etc/init.d/mosquitto stop >/dev/null 2>&1
        sleep 1
        pidof mosquitto >/dev/null 2>&1 && killall -9 mosquitto 2>/dev/null
        sleep 1
        # 兜底: 强制走 UCI 生成配置，并确保 password_file 指向的文件真实存在且可读
        uci set mosquitto.owrt.use_uci='1' 2>/dev/null
        ensure_pwfile
        uci commit mosquitto 2>/dev/null
        # 清理重复 listener
        MAIN_PORT=$(uci -q get mosquitto.@mosquitto[0].port 2>/dev/null)
        if [ -n "$MAIN_PORT" ]; then
            for sec in $(uci show mosquitto 2>/dev/null | grep -oE 'mosquitto\.[a-zA-Z0-9_]+=listener' | cut -d= -f1); do
                LP=$(uci -q get "$sec.port" 2>/dev/null)
                if [ "$LP" = "$MAIN_PORT" ]; then
                    echo ">>> 检测到重复 listener 段 ($sec port=$LP)，已删除"
                    uci delete "$sec"
                    uci commit mosquitto
                fi
            done
        fi
        rm -f /tmp/mosquitto.generated.conf
        ensure_mosquitto_runtime
        /etc/init.d/mosquitto start >/dev/null 2>&1
        sleep 2
        if pidof mosquitto >/dev/null 2>&1; then echo "Mosquitto 已重启"; else echo "重启失败"; mosquitto_diag; direct_start; echo "--- 系统日志 ---"; logread 2>/dev/null | grep -i mosquitto | grep -v "crash loop" | tail -5; fi
        ;;

    start)
        # 先清理残留进程，避免 Address in use
        pidof mosquitto >/dev/null 2>&1 && {
            echo ">>> 检测到残留 mosquitto 进程，正在清理..."
            /etc/init.d/mosquitto stop >/dev/null 2>&1
            sleep 1
            pidof mosquitto >/dev/null 2>&1 && killall -9 mosquitto 2>/dev/null
            sleep 1
        }
        # 兜底: 强制走 UCI 生成配置，并确保 password_file 指向的文件真实存在且可读
        uci set mosquitto.owrt.use_uci='1' 2>/dev/null
        ensure_pwfile
        uci commit mosquitto 2>/dev/null
        # 清理重复 listener 配置（Address in use 根因：生成conf里有两条 listener 1883）
        MAIN_PORT=$(uci -q get mosquitto.@mosquitto[0].port 2>/dev/null)
        if [ -n "$MAIN_PORT" ]; then
            # 主段有 port 设置，检查是否还有额外 listener 段监听同端口
            for sec in $(uci show mosquitto 2>/dev/null | grep -oE 'mosquitto\.[a-zA-Z0-9_]+=listener' | cut -d= -f1); do
                LP=$(uci -q get "$sec.port" 2>/dev/null)
                if [ "$LP" = "$MAIN_PORT" ]; then
                    echo ">>> 检测到重复 listener 段 ($sec port=$LP)，已删除以避免 Address in use"
                    uci delete "$sec"
                    uci commit mosquitto
                fi
            done
        fi
        # 删除旧生成配置，强制 init 脚本重新生成
        rm -f /tmp/mosquitto.generated.conf
        # 启动前补 ABI 漂移软链（缺库时 mosquitto 会在链接阶段直接死，无日志）
        ensure_mosquitto_runtime
        # 启动
        /etc/init.d/mosquitto start >/dev/null 2>&1
        sleep 2
        if pidof mosquitto >/dev/null 2>&1; then
            echo "Mosquitto 已启动"
        else
            echo "启动失败"
            mosquitto_diag
            # 依赖缺失（ABI 漂移）时自动修一次再试，避免用户反复点启动
            if ldd "$(command -v mosquitto 2>/dev/null || echo /usr/sbin/mosquitto)" 2>&1 | grep -qE "not found|No such file"; then
                repair_mosquitto
                rm -f "$CONF_FILE"
                /etc/init.d/mosquitto start >/dev/null 2>&1
                sleep 2
            fi
            direct_start
            echo "--- 系统日志 ---"
            logread 2>/dev/null | grep -i mosquitto | grep -v "crash loop" | tail -5
        fi
        ;;

    stop)
        /etc/init.d/mosquitto stop >/dev/null 2>&1
        sleep 1
        if pidof mosquitto >/dev/null 2>&1; then
            echo ">>> 常规停止无效，强制 kill..."
            killall -9 mosquitto 2>/dev/null
            sleep 1
        fi
        if pidof mosquitto >/dev/null 2>&1; then echo "停止失败"; else echo "Mosquitto 已停止"; fi
        ;;

    # 独立诊断入口：不启动服务，只输出启动失败的可能原因与前台试跑结果
    diag)
        mosquitto_diag
        ;;

    # 修复 mosquitto 动态库依赖（快照固件 ABI 漂移导致起不来时用）
    repair_deps)
        repair_mosquitto
        ;;

    # 诊断 + 修复 + 直接启动，一条命令救活服务
    rescue)
        mosquitto_diag
        repair_mosquitto || true
        rm -f "$CONF_FILE"
        /etc/init.d/mosquitto start >/dev/null 2>&1
        sleep 2
        if pidof mosquitto >/dev/null 2>&1; then
            echo ">>> ✅ Mosquitto 已启动"
        else
            direct_start || echo ">>> ❌ 仍未启动，请把以上诊断输出反馈"
        fi
        ;;

    # ---------- config ----------
    get_config)
        PORT=$(uci -q get mosquitto.@mosquitto[0].port 2>/dev/null || echo "1883")
        ANON=$(uci -q get mosquitto.@mosquitto[0].allow_anonymous 2>/dev/null || echo "0")
        SYSINT=$(uci -q get mosquitto.@mosquitto[0].sys_interval 2>/dev/null || echo "2")
        MAXCONN=$(uci -q get mosquitto.@mosquitto[0].max_connections 2>/dev/null || echo "500")
        echo "PORT=$PORT"
        echo "ANON=$ANON"
        echo "SYSINT=$SYSINT"
        echo "MAXCONN=$MAXCONN"
        ;;

    save_config)
        PORT="$2"; ANON="$3"; SYSINT="$4"; MAXCONN="$5"
        uci set mosquitto.@mosquitto[0].port="${PORT}"
        uci set mosquitto.@mosquitto[0].allow_anonymous="${ANON}"
        uci set mosquitto.@mosquitto[0].sys_interval="${SYSINT}"
        uci set mosquitto.@mosquitto[0].max_connections="${MAXCONN}"
        uci commit mosquitto
        /etc/init.d/mosquitto restart >/dev/null 2>&1
        echo "配置已保存并重启"
        ;;

    # ---------- users ----------
    list_users)
        [ -f "$PASSWD_FILE" ] && cut -d: -f1 "$PASSWD_FILE"
        ;;

    add_user)
        NEWUSER="$2"; NEWPASS="$3"
        [ -z "$NEWUSER" ] || [ -z "$NEWPASS" ] && { echo "错误: 用户名密码不能为空"; exit 1; }
        touch "$PASSWD_FILE"
        # mosquitto 2.0.x 要求 password_file 属主为 root:root，且 mosquitto 用户需可读
        chown root:root "$PASSWD_FILE" 2>/dev/null
        chmod 644 "$PASSWD_FILE"
        if ! command -v mosquitto_passwd >/dev/null 2>&1; then
            echo "错误: mosquitto_passwd 命令不存在，请先安装 mosquitto-ssl 组件"
            exit 1
        fi
        TMP=$(mktemp)
        mosquitto_passwd -b "$PASSWD_FILE" "$NEWUSER" "$NEWPASS" >"$TMP" 2>&1; RC=$?
        OUT=$(cat "$TMP"); rm -f "$TMP"
        if [ $RC -ne 0 ]; then
            echo "错误: 添加用户失败 (退出码 $RC)"
            [ -n "$OUT" ] && echo "$OUT"
            exit 1
        fi
        chown root:root "$PASSWD_FILE" 2>/dev/null
        chmod 644 "$PASSWD_FILE"
        echo "用户 $NEWUSER 添加成功"
        ;;

    del_user)
        DELUSER="$2"
        [ -z "$DELUSER" ] && exit 1
        sed -i "/^${DELUSER}:/d" "$PASSWD_FILE"
        echo "用户 $DELUSER 已删除"
        ;;

    # ---------- inspect ----------
    inspect)
        # $2=user $3=pass $4=域名 $5=端口 由前端传入；user/pass 未传则自动取 passwd 文件第一个用户
        INSPECT_USER="$2"
        INSPECT_PASS="$3"
        EXT_HOST="$4"     # 外网域名，用户自定义；留空则不测
        EXT_PORT="$5"     # 外网端口，默认 1883
        TIME=$(date "+%Y-%m-%d %H:%M:%S")
        if [ -z "$INSPECT_USER" ]; then
            INSPECT_USER=$(cut -d: -f1 "$PASSWD_FILE" 2>/dev/null | head -1)
        fi
        if [ -z "$INSPECT_PASS" ]; then
            INSPECT_PASS=$(uci -q get mqtt_manager.@general[0].password 2>/dev/null || echo "")
        fi
        LANIP=$(uci -q get network.lan.ipaddr 2>/dev/null || echo "")
        # 去掉 CIDR 后缀（如 192.168.2.1/24 → 192.168.2.1）
        LANIP=${LANIP%/*}
        # 外网端口默认 1883
        [ -z "$EXT_PORT" ] && EXT_PORT=1883

        echo "===== MQTT Manager 巡检报告 ====="
        echo "时间: $TIME"
        [ -n "$INSPECT_USER" ] && echo "测试用户: $INSPECT_USER"
        echo ""
        echo "[1] 服务状态:"
        if pidof mosquitto >/dev/null 2>&1; then
            echo " ✅ 服务运行中"
        else
            echo " ❌ 服务停止"
        fi
        echo ""
        echo "[2] 进程信息:"
        ps | grep mosquitto | grep -v grep
        echo ""
        echo "[3] 监听端口 (IPv4+IPv6):"
        netstat -tulnp 2>/dev/null | grep -E "1883|8883"
        echo ""
        echo "[4] 生效配置:"
        grep -E "allow_anonymous|password_file|listener" "$CONF_FILE" 2>/dev/null
        echo ""
        echo "[5] 密码文件权限:"
        ls -l "$PASSWD_FILE" 2>/dev/null
        echo ""
        echo "[6] 本地连通测试:"
        if command -v mosquitto_pub >/dev/null 2>&1 && [ -n "$INSPECT_USER" ] && [ -n "$INSPECT_PASS" ]; then
            mosquitto_pub -h 127.0.0.1 -p 1883 -u "$INSPECT_USER" -P "$INSPECT_PASS" -t /test/inspect -m "ok" >/dev/null 2>&1
            [ $? -eq 0 ] && echo " ✅ 本地MQTT发布成功 (user=$INSPECT_USER)" || echo " ❌ 本地MQTT发布失败 (user=$INSPECT_USER)"
        else
            echo " ⚠️ 缺少 mosquitto-clients 或未提供用户名密码"
        fi
        echo ""
        echo "[7] LAN连通测试:"
        if command -v mosquitto_pub >/dev/null 2>&1 && [ -n "$LANIP" ] && [ -n "$INSPECT_USER" ] && [ -n "$INSPECT_PASS" ]; then
            mosquitto_pub -h "$LANIP" -p 1883 -u "$INSPECT_USER" -P "$INSPECT_PASS" -t /test/inspect -m "ok" >/dev/null 2>&1
            [ $? -eq 0 ] && echo " ✅ LAN MQTT发布成功 ($LANIP)" || echo " ❌ LAN MQTT发布失败 ($LANIP)"
        else
            echo " ⚠️ LAN IP或用户名密码未配置"
        fi
        echo ""
        echo "[8] 外网域名连通测试:"
        if [ -n "$EXT_HOST" ]; then
            if command -v mosquitto_pub >/dev/null 2>&1 && [ -n "$INSPECT_USER" ] && [ -n "$INSPECT_PASS" ]; then
                mosquitto_pub -h "$EXT_HOST" -p "$EXT_PORT" -u "$INSPECT_USER" -P "$INSPECT_PASS" -t /test/inspect -m "ok" >/dev/null 2>&1
                [ $? -eq 0 ] && echo " ✅ 外网域名 MQTT 发布成功 ($EXT_HOST:$EXT_PORT)" || echo " ❌ 外网域名 MQTT 发布失败 ($EXT_HOST:$EXT_PORT)"
            else
                echo " ⚠️ 缺少 mosquitto-clients 或未提供用户名密码"
            fi
        else
            echo " ⚪ 未配置外网域名，跳过测试"
        fi
        echo ""
        echo "[9] 防火墙1883检测:"
        FW_V4=$(uci show firewall 2>/dev/null | grep -i "name='MQTT-1883'" | grep -v IPv6 | wc -l)
        FW_V6=$(uci show firewall 2>/dev/null | grep -i "name='MQTT-1883-IPv6'" | wc -l)
        [ "$FW_V4" -gt 0 ] && echo " ✅ IPv4防火墙已放行1883" || echo " ⚠️ IPv4防火墙未放行1883"
        [ "$FW_V6" -gt 0 ] && echo " ✅ IPv6防火墙已放行1883" || echo " ⚠️ IPv6防火墙未放行1883"
        echo ""
        echo "[10] TLS证书检测:"
        if [ -f "$CERT_DIR/cert.pem" ] && [ -f "$CERT_DIR/privkey.pem" ]; then
            if command -v openssl >/dev/null 2>&1; then
                CERT_EXP=$(openssl x509 -in "$CERT_DIR/cert.pem" -noout -enddate 2>/dev/null | cut -d= -f2)
                echo " ✅ TLS证书存在，到期: $CERT_EXP"
            else
                echo " ✅ TLS证书存在"
            fi
        else
            echo " ⚠️ TLS证书不存在，8883未启用"
        fi
        echo ""
        echo "[11] 在线客户端统计:"
        if command -v mosquitto_sub >/dev/null 2>&1 && [ -n "$INSPECT_USER" ] && [ -n "$INSPECT_PASS" ]; then
            ONLINE=$(mosquitto_sub -h 127.0.0.1 -p 1883 -u "$INSPECT_USER" -P "$INSPECT_PASS" -t '$SYS/broker/clients/connected' -C 1 -W 4 2>/dev/null)
            ONLINE=$(echo "$ONLINE" | awk '{print int($1)}')
            [ -n "$ONLINE" ] && [ "$ONLINE" -ge 0 ] && echo " ✅ 当前在线客户端: $ONLINE 台" || echo " ⚠️ 获取在线数量超时"
        else
            echo " ⚠️ 缺少 mosquitto-clients 或未提供用户名密码"
        fi
        echo ""
        echo "[12] 最近连接日志:"
        logread 2>/dev/null | grep -i mosquitto | grep -v "crash loop" | tail -10
        ;;

    # ---------- firewall ----------
    fw_list)
        # 遍历 firewall 规则段，找 name 含 MQTT 的，再取 dest_port
        uci show firewall 2>/dev/null | grep -oE 'firewall\.[a-zA-Z0-9_]+\.name=.MQTT[^.]*' | while read line; do
            sec=$(echo "$line" | cut -d. -f1-2)
            name=$(echo "$line" | grep -o "name='[^']*'" | cut -d"'" -f2)
            port=$(uci -q get "$sec.dest_port" 2>/dev/null)
            [ -n "$name" ] && [ -n "$port" ] && echo "$name|$port"
        done
        ;;

    fw_add)
        PORT="$2"; FAMILY="$3"
        NAME="MQTT-${PORT}"
        [ "$FAMILY" = "ipv6" ] && NAME="MQTT-${PORT}-IPv6"
        EXIST=$(uci show firewall 2>/dev/null | grep "name='${NAME}'" | wc -l)
        [ "$EXIST" -gt 0 ] && { echo "规则 $NAME 已存在"; exit 0; }
        uci add firewall rule >/dev/null
        uci set firewall.@rule[-1].name="${NAME}"
        uci set firewall.@rule[-1].src='wan'
        uci set firewall.@rule[-1].proto='tcp'
        uci set firewall.@rule[-1].dest_port="${PORT}"
        uci set firewall.@rule[-1].target='ACCEPT'
        uci set firewall.@rule[-1].family="${FAMILY}"
        uci commit firewall
        /etc/init.d/firewall reload >/dev/null 2>&1
        echo "规则 $NAME 添加成功"
        ;;

    # ---------- components ----------
    check_components)
        # 输出三段: pkg|status|version
        for pkg in mosquitto mosquitto-client mosquitto-ssl openssl-utils ca-bundle; do
            VER=""
            if command -v apk >/dev/null 2>&1; then
                if apk list --installed 2>/dev/null | grep -q "^$pkg-"; then
                    VER=$(apk list --installed 2>/dev/null | grep "^$pkg-" | head -1 | awk '{print $2}')
                    echo "$pkg|installed|$VER"
                else
                    echo "$pkg|not_installed|"
                fi
            elif command -v opkg >/dev/null 2>&1; then
                if opkg list-installed 2>/dev/null | grep -q "^$pkg "; then
                    VER=$(opkg list-installed 2>/dev/null | grep "^$pkg " | awk '{print $3}')
                    echo "$pkg|installed|$VER"
                else
                    echo "$pkg|not_installed|"
                fi
            else
                echo "$pkg|unknown|"
            fi
        done
        ;;

    install_component)
        PKG="$2"
        # apk 执行 post-install 脚本时会 fchdir 到自己的工作目录；LuCI 调起本脚本时
        # cwd 可能指向已被清理的临时目录，导致 "fchdir: Not a directory" + 脚本 exit 127。
        # 切到 / 并把 exec 目录准备好，可消除该报错。
        cd / 2>/dev/null
        mkdir -p /lib/apk/exec 2>/dev/null; chmod 755 /lib/apk/exec 2>/dev/null
        echo ">>> 开始安装 $PKG ..."
        TMP=$(mktemp)
        if command -v apk >/dev/null 2>&1; then
            apk add "$PKG" >"$TMP" 2>&1; RC=$?
        elif command -v opkg >/dev/null 2>&1; then
            ( cd / && opkg update >/dev/null 2>&1 )
            ( cd / && opkg install "$PKG" >"$TMP" 2>&1 ); RC=$?
        else
            echo ">>> 错误: 无 apk/opkg 包管理器"; rm -f "$TMP"; exit 1
        fi
        tail -8 "$TMP"
        # 如实统计 apk/opkg 报出的错误行（post-install 失败不能被吞掉
        ERRS=$(grep -cE 'ERROR|error 127|fchdir' "$TMP" 2>/dev/null)
        [ -z "$ERRS" ] && ERRS=0
        rm -f "$TMP"
        if pm_installed "$PKG"; then
            if [ "$ERRS" -gt 0 ]; then
                echo ">>> ⚠️ $PKG 主程序已安装，但安装脚本(post-install)报错 $ERRS 处（退出码 $RC）"
                echo ">>> 通常不影响命令行工具本身；若功能异常，请在 SSH 执行: cd / && apk add --force-overwrite $PKG"
            else
                echo ">>> ✅ $PKG 安装成功"
            fi
        else
            echo ">>> ❌ $PKG 安装失败 (退出码 $RC)"
            exit 1
        fi
        ;;

    uninstall_component)
        PKG="$2"
        cd / 2>/dev/null
        echo ">>> 开始卸载 $PKG ..."
        TMP=$(mktemp)
        if command -v apk >/dev/null 2>&1; then
            apk del "$PKG" >"$TMP" 2>&1; RC=$?
            # 如果因依赖关系没删掉，加 --force 重试
            if pm_installed "$PKG"; then
                echo ">>> 常规卸载未生效，使用 --force 重试..."
                apk del "$PKG" --force >"$TMP" 2>&1; RC=$?
            fi
        elif command -v opkg >/dev/null 2>&1; then
            opkg remove "$PKG" >"$TMP" 2>&1; RC=$?
        else
            echo ">>> 错误: 无 apk/opkg 包管理器"; rm -f "$TMP"; exit 1
        fi
        tail -8 "$TMP"; rm -f "$TMP"
        if pm_installed "$PKG"; then
            echo ">>> ❌ $PKG 卸载失败 (退出码 $RC)，包仍存在（可能被其他包依赖）"
            exit 1
        else
            echo ">>> ✅ $PKG 卸载成功"
        fi
        ;;

    # ---------- mosquitto 配置管理（双模式：UCI / 直接文件） ----------
    # 模式判定：/etc/config/mosquitto 的 owrt 段 use_uci=1 → UCI 模式；use_uci=0 → 直接读 mosquitto.conf
    get_conf_mode)
        MODE=$(uci -q get mosquitto.owrt.use_uci 2>/dev/null)
        if [ "$MODE" = "0" ]; then
            echo "MODE=file"
            echo "PATH=/etc/mosquitto/mosquitto.conf"
        else
            echo "MODE=uci"
            echo "PATH=/etc/config/mosquitto"
        fi
        ;;

    conf_read)
        MODE=$(uci -q get mosquitto.owrt.use_uci 2>/dev/null)
        if [ "$MODE" = "0" ]; then
            echo "MODE=file"
            echo "PATH=/etc/mosquitto/mosquitto.conf"
            echo "---"
            echo "PORT=$(grep -E '^[[:space:]]*listener' /etc/mosquitto/mosquitto.conf 2>/dev/null | head -1 | awk '{print $2}')"
            echo "ANON=$(grep -E '^[[:space:]]*allow_anonymous' /etc/mosquitto/mosquitto.conf 2>/dev/null | head -1 | awk '{print $2}')"
            echo "PASSFILE=$(grep -E '^[[:space:]]*password_file' /etc/mosquitto/mosquitto.conf 2>/dev/null | head -1 | awk '{print $2}')"
            echo "PERSIST=$(grep -E '^[[:space:]]*persistence ' /etc/mosquitto/mosquitto.conf 2>/dev/null | head -1 | awk '{print $2}')"
            echo "LOGDEST=$(grep -E '^[[:space:]]*log_dest' /etc/mosquitto/mosquitto.conf 2>/dev/null | head -1 | awk '{print $2, $3}')"
            echo "---"
            echo "RAW:"
            cat /etc/mosquitto/mosquitto.conf 2>/dev/null || echo "(配置文件不存在)"
        else
            # UCI 模式：从 /etc/config/mosquitto 读取
            echo "MODE=uci"
            echo "PATH=/etc/config/mosquitto"
            echo "---"
            echo "PORT=$(uci -q get mosquitto.@mosquitto[0].port 2>/dev/null || echo 1883)"
            echo "ANON=$(uci -q get mosquitto.@mosquitto[0].allow_anonymous 2>/dev/null || echo 0)"
            echo "PASSFILE=$(uci -q get mosquitto.@mosquitto[0].password_file 2>/dev/null)"
            echo "PERSIST=$(uci -q get mosquitto.@persistence[0].persistence 2>/dev/null)"
            echo "LOGDEST=$(uci -q get mosquitto.@mosquitto[0].log_dest 2>/dev/null)"
            echo "---"
            echo "RAW:"
            cat /etc/config/mosquitto 2>/dev/null || echo "(UCI 配置不存在)"
        fi
        ;;

    conf_set)
        # 双模式写入：conf_set <key> <value>
        # 若当前 UCI 模式，写入 UCI；否则写入 mosquitto.conf 文件
        KEY="$2"; VAL="$3"
        MODE=$(uci -q get mosquitto.owrt.use_uci 2>/dev/null)
        if [ "$MODE" = "0" ]; then
            # 文件模式
            CONF="/etc/mosquitto/mosquitto.conf"
            [ -f "$CONF" ] || { echo "错误: $CONF 不存在"; exit 1; }
            if grep -qE "^[[:space:]]*${KEY}([[:space:]]|$)" "$CONF"; then
                sed -i "s/^\([[:space:]]*${KEY}[[:space:]]*\).*/\1${VAL}/" "$CONF"
            else
                echo "${KEY} ${VAL}" >> "$CONF"
            fi
            echo "$KEY = $VAL 已写入 $CONF"
        else
            # UCI 模式
            # 转换 mosquitto 用词：persistence 在 persistence 段
            case "$KEY" in
                listener) uci set mosquitto.@mosquitto[0].port="${VAL}";;
                allow_anonymous) uci set mosquitto.@mosquitto[0].allow_anonymous="${VAL}";;
                password_file) uci set mosquitto.@mosquitto[0].password_file="${VAL}";;
                persistence) uci set mosquitto.@persistence[0].persistence="${VAL}";;
                log_dest) uci set mosquitto.@mosquitto[0].log_dest="${VAL}";;
                autosave_interval) uci set mosquitto.@persistence[0].autosave_interval="${VAL}";;
                max_connections) uci set mosquitto.@listener[0].max_connections="${VAL}";;
                *) echo "不支持通过 UCI 设置 $KEY"; exit 1;;
            esac
            uci commit mosquitto
            echo "$KEY = $VAL 已写入 UCI (mosquitto)"
        fi
        ;;

    conf_switch)
        # 切换模式：conf_switch uci|file
        TARGET="$2"
        if [ "$TARGET" = "uci" ]; then
            uci set mosquitto.owrt.use_uci=1
            uci commit mosquitto
            echo "已切换到 UCI 模式（配置存 /etc/config/mosquitto）"
        elif [ "$TARGET" = "file" ]; then
            # 文件模式必须确保 conf 文件存在
            [ -f /etc/mosquitto/mosquitto.conf ] || touch /etc/mosquitto/mosquitto.conf
            uci set mosquitto.owrt.use_uci=0
            uci commit mosquitto
            echo "已切换到文件模式（直接管理 /etc/mosquitto/mosquitto.conf）"
        else
            echo "用法: conf_switch uci|file"
        fi
        ;;

    conf_apply)
        # 应用并重启 mosquitto
        /etc/init.d/mosquitto restart >/dev/null 2>&1
        echo "Mosquitto 已重启（按当前模式加载配置）"
        ;;

    conf_check)
        # 配置完整性检测与修复：conf_check [fix]
        # fix 参数存在时自动修复所有问题；否则只报告
        DO_FIX="$2"
        PASSWD_FILE="/etc/mosquitto/passwd"

        echo "===== Mosquitto 配置完整性检查 ====="
        echo "时间: $(date "+%Y-%m-%d %H:%M:%S")"

        # --- 1. use_uci 模式 ---
        MODE=$(uci -q get mosquitto.owrt.use_uci 2>/dev/null)
        if [ "$MODE" = "0" ]; then
            echo "[1] 配置模式: ❌ use_uci=0 (文件模式，易出问题)"
            echo "    - 当前读 /etc/mosquitto/mosquitto.conf，不受 UCI 管控"
            if [ "$DO_FIX" = "fix" ]; then
                uci set mosquitto.owrt.use_uci=1; uci commit mosquitto
                echo "    - ✅ 已修复: 强制 use_uci=1 (切回 UCI 模式)"
            fi
        else
            echo "[1] 配置模式: ✅ use_uci=1 (UCI 模式)"
        fi

        # --- 2. mosquitto 主段 ---
        if uci -q get mosquitto.@mosquitto[0].port >/dev/null 2>&1; then
            PORT=$(uci -q get mosquitto.@mosquitto[0].port 2>/dev/null)
            echo "[2] 监听端口: ✅ $PORT"
        else
            echo "[2] 监听端口: ❌ mosquitto 主段缺失或未设置 port"
            if [ "$DO_FIX" = "fix" ]; then
                uci set mosquitto.@mosquitto[0].port=1883 2>/dev/null
                uci set mosquitto.@mosquitto[0].allow_anonymous=0 2>/dev/null
                uci commit mosquitto 2>/dev/null
                echo "    - ✅ 已修复: 设置默认 port=1883, allow_anonymous=0"
            fi
        fi

        # --- 3. password_file ---
        PF=$(uci -q get mosquitto.mosquitto.password_file 2>/dev/null)
        [ -z "$PF" ] && PF=$(uci -q get mosquitto.@mosquitto[0].password_file 2>/dev/null)
        if [ -n "$PF" ]; then
            echo "[3] password_file: ✅ $PF"
        else
            echo "[3] password_file: ❌ 未设置 (所有用户将认证失败)"
            PF="$PASSWD_FILE"
            if [ "$DO_FIX" = "fix" ]; then
                uci set mosquitto.mosquitto.password_file="$PASSWD_FILE" 2>/dev/null || uci set mosquitto.@mosquitto[0].password_file="$PASSWD_FILE"
                uci commit mosquitto
                echo "    - ✅ 已修复: password_file=$PASSWD_FILE"
            fi
        fi

        # --- 4. passwd 文件本身（存在性 / 属主 / 权限 / mosquitto 用户可读）---
        if [ -f "$PF" ]; then
            OWNER=$(stat -c '%U:%G' "$PF" 2>/dev/null || ls -l "$PF" | awk '{print $3":"$4}')
            PERM=$(stat -c '%a' "$PF" 2>/dev/null)
            echo "[4] 密码文件: ✅ 存在 ($PF, 属主 $OWNER, 权限 $PERM)"
            if [ "$OWNER" != "root:root" ]; then
                echo "    - ⚠️ 属主应为 root:root (mosquitto 2.0.x 要求)"
                [ "$DO_FIX" = "fix" ] && { chown root:root "$PF"; chmod 644 "$PF"; echo "    - ✅ 已修复属主/权限"; }
            elif [ "$PERM" != "644" ]; then
                echo "    - ⚠️ 权限应为 644 (mosquitto 用户需可读)"
                [ "$DO_FIX" = "fix" ] && { chmod 644 "$PF"; echo "    - ✅ 已修复权限 644"; }
            fi
            # 以 mosquitto 用户实测可读性（这是 "Unable to open pwfile" 的真实判据）
            if command -v su >/dev/null 2>&1 && id mosquitto >/dev/null 2>&1; then
                if su -s /bin/sh mosquitto -c "test -r '$PF'" 2>/dev/null; then
                    echo "    - ✅ mosquitto 用户可读"
                else
                    echo "    - ❌ mosquitto 用户【不可读】(启动会报 Unable to open pwfile)"
                    [ "$DO_FIX" = "fix" ] && { chmod 755 "$(dirname "$PF")"; chown root:root "$PF"; chmod 644 "$PF"; echo "    - ✅ 已修复目录/文件权限"; }
                fi
            fi
            if [ ! -s "$PF" ] && [ "$(uci -q get mosquitto.mosquitto.allow_anonymous 2>/dev/null)" != "true" ]; then
                echo "    - ⚠️ 密码文件为空且禁止匿名：当前无任何可用用户，请到「用户管理」添加账号"
            fi
        else
            echo "[4] 密码文件: ❌ $PF 不存在"
            if [ "$DO_FIX" = "fix" ]; then
                mkdir -p "$(dirname "$PF")"; touch "$PF"; chown root:root "$PF"; chmod 644 "$PF"; chmod 755 "$(dirname "$PF")"
                echo "    - ✅ 已创建空密码文件 (root:root, 644)"
            fi
        fi

        # --- 5. 重复 listener 段 (Address in use 根因) ---
        MAIN_PORT=$(uci -q get mosquitto.@mosquitto[0].port 2>/dev/null)
        DUP=0
        if [ -n "$MAIN_PORT" ]; then
            for sec in $(uci show mosquitto 2>/dev/null | grep -oE 'mosquitto\.[a-zA-Z0-9_]+=listener' | cut -d= -f1); do
                LP=$(uci -q get "$sec.port" 2>/dev/null)
                if [ "$LP" = "$MAIN_PORT" ]; then
                    echo "[5] 重复 listener: ❌ $sec 监听 $LP 与主段重复 (将导致 Address in use)"
                    DUP=1
                    [ "$DO_FIX" = "fix" ] && { uci delete "$sec"; uci commit mosquitto; echo "    - ✅ 已删除多余 listener 段 $sec"; }
                fi
            done
        fi
        [ "$DUP" = "0" ] && echo "[5] 重复 listener: ✅ 无重复段"

        # --- 6. 服务运行状态 ---
        if pidof mosquitto >/dev/null 2>&1; then
            echo "[6] 服务状态: ✅ 运行中 (PID $(pidof mosquitto))"
        else
            echo "[6] 服务状态: ❌ 未运行"
        fi

        echo ""
        echo "===== 检查完成 ====="
        ;;

    # ---------- password ----------
    save_password)
        PASS="$2"
        # 确保配置文件和 general 段存在（幂等）
        [ -f /etc/config/mqtt_manager ] || touch /etc/config/mqtt_manager
        if ! uci -q get mqtt_manager.@general[0] >/dev/null 2>&1; then
            uci -q add mqtt_manager general >/dev/null 2>&1
            uci -q commit mqtt_manager >/dev/null 2>&1
        fi
        uci -q set mqtt_manager.@general[0].password="${PASS}" 2>/dev/null
        uci -q commit mqtt_manager >/dev/null 2>&1
        echo "密码已保存"
        ;;

    get_password)
        uci -q get mqtt_manager.@general[0].password 2>/dev/null || echo ""
        ;;

    save_inspect)
        # 保存巡检自定义信息: save_inspect <user> <pass> <host> <port>
        IUSER="$2"; IPASS="$3"; IHOST="$4"; IPORT="$5"
        # 确保配置文件和 general 段存在（幂等）
        [ -f /etc/config/mqtt_manager ] || touch /etc/config/mqtt_manager
        if ! uci -q get mqtt_manager.@general[0] >/dev/null 2>&1; then
            uci -q add mqtt_manager general >/dev/null 2>&1
            uci -q commit mqtt_manager >/dev/null 2>&1
        fi
        [ -n "$IUSER" ] && uci -q set mqtt_manager.@general[0].user="${IUSER}" 2>/dev/null
        [ -n "$IPASS" ] && uci -q set mqtt_manager.@general[0].password="${IPASS}" 2>/dev/null
        [ -n "$IHOST" ] && uci -q set mqtt_manager.@general[0].host="${IHOST}" 2>/dev/null
        [ -n "$IPORT" ] && uci -q set mqtt_manager.@general[0].port="${IPORT}" 2>/dev/null
        uci -q commit mqtt_manager >/dev/null 2>&1
        # 回读校验，确认真正写入
        CHK=$(uci -q get mqtt_manager.@general[0].user 2>/dev/null)
        if [ -n "$CHK" ]; then
            echo "巡检信息已保存"
        else
            echo "巡检信息保存失败，请检查 /etc/config/mqtt_manager 写入权限"
        fi
        ;;

    get_inspect)
        # 输出 user pass host port 一行一个
        echo "USER=$(uci -q get mqtt_manager.@general[0].user 2>/dev/null)"
        echo "PASS=$(uci -q get mqtt_manager.@general[0].password 2>/dev/null)"
        echo "HOST=$(uci -q get mqtt_manager.@general[0].host 2>/dev/null)"
        echo "PORT=$(uci -q get mqtt_manager.@general[0].port 2>/dev/null)"
        ;;

    # ---------- TLS 证书 ----------
    tls_status)
        mkdir -p "$CERT_DIR"
        if [ -f "$CERT_DIR/cert.pem" ] && [ -f "$CERT_DIR/privkey.pem" ]; then
            EXP=""
            command -v openssl >/dev/null 2>&1 && EXP=$(openssl x509 -in "$CERT_DIR/cert.pem" -noout -enddate 2>/dev/null | cut -d= -f2)
            echo "CERT=present"
            [ -n "$EXP" ] && echo "EXPIRE=$EXP"
            echo "CERTSIZE=$(wc -c < $CERT_DIR/cert.pem 2>/dev/null || echo 0)"
        else
            echo "CERT=missing"
        fi
        ;;

    tls_save)
        # tls_save <filename>  —— 从 stdin 读 PEM 内容写到 $CERT_DIR/<filename>
        FN="$2"
        case "$FN" in
            cert.pem|privkey.pem) ;;
            *) echo "错误: 文件名必须是 cert.pem 或 privkey.pem"; exit 1;;
        esac
        mkdir -p "$CERT_DIR"
        cat > "$CERT_DIR/$FN"
        chmod 600 "$CERT_DIR/$FN"
        chown mosquitto:mosquitto "$CERT_DIR/$FN" 2>/dev/null
        echo "已写入 $CERT_DIR/$FN ($(wc -c < $CERT_DIR/$FN) 字节)"
        ;;

    # ---------- raw 完整配置保存 ----------
    conf_raw_save)
        # $2 = raw 内容（通过参数传入，由 lua 处理）
        MODE=$(uci -q get mosquitto.owrt.use_uci 2>/dev/null)
        RAW="$2"
        if [ -z "$RAW" ]; then echo "错误: 内容为空"; exit 1; fi
        if [ "$MODE" = "0" ]; then
            echo "$RAW" > /etc/mosquitto/mosquitto.conf
            echo "已保存到 /etc/mosquitto/mosquitto.conf"
        else
            echo "$RAW" > /etc/config/mosquitto
            uci commit mosquitto >/dev/null 2>&1
            echo "已保存到 /etc/config/mosquitto"
        fi
        ;;

    # ---------- 配置备份/恢复 ----------
    backup)
        # 导出全部配置为 tar.gz 到 stdout（二进制，前端应下载保存）
        # 内容: mosquitto UCI / mqtt_manager UCI / passwd / TLS 证书
        BK="/tmp/mqtt_manager_backup.$$"
        mkdir -p "$BK/etc/config" "$BK/etc/mosquitto"
        # 1. UCI 配置
        uci -q show mosquitto > "$BK/etc/config/mosquitto" 2>/dev/null || true
        uci -q show mqtt_manager > "$BK/etc/config/mqtt_manager" 2>/dev/null || true
        # 2. passwd 密码文件
        [ -f "$PASSWD_FILE" ] && cp "$PASSWD_FILE" "$BK/etc/mosquitto/passwd"
        # 3. TLS 证书
        [ -d "$CERT_DIR" ] && cp -r "$CERT_DIR" "$BK/etc/mosquitto/cert" 2>/dev/null
        # 打 tar.gz 输出到 stdout
        tar czf - -C "$BK" etc 2>/dev/null
        rm -rf "$BK"
        ;;

    restore)
        # 从 stdin 读取 tar.gz 并恢复配置: restore
        # 用法: cat backup.tar.gz | mqtt-manager.sh restore
        BK="/tmp/mqtt_manager_restore.$$"
        mkdir -p "$BK"
        cat > "$BK/backup.tar.gz" 2>/dev/null
        if [ ! -s "$BK/backup.tar.gz" ]; then
            echo "错误: 未收到备份数据"
            rm -rf "$BK"
            exit 1
        fi
        # 解包
        tar xzf "$BK/backup.tar.gz" -C "$BK" 2>/dev/null
        if [ ! -f "$BK/etc/config/mosquitto" ]; then
            echo "错误: 备份包中缺少 mosquitto 配置"
            rm -rf "$BK"
            exit 1
        fi
        # 停止服务避免写入冲突
        /etc/init.d/mosquitto stop >/dev/null 2>&1
        # 恢复 UCI 配置
        if [ -s "$BK/etc/config/mosquitto" ]; then
            cp "$BK/etc/config/mosquitto" /etc/config/mosquitto
            uci commit mosquitto >/dev/null 2>&1
        fi
        if [ -s "$BK/etc/config/mqtt_manager" ]; then
            cp "$BK/etc/config/mqtt_manager" /etc/config/mqtt_manager 2>/dev/null
            uci commit mqtt_manager >/dev/null 2>&1
        fi
        # 恢复 passwd
        if [ -f "$BK/etc/mosquitto/passwd" ]; then
            cp "$BK/etc/mosquitto/passwd" "$PASSWD_FILE"
            chown root:root "$PASSWD_FILE"; chmod 644 "$PASSWD_FILE"
        fi
        # 恢复 TLS 证书
        if [ -d "$BK/etc/mosquitto/cert" ]; then
            mkdir -p "$CERT_DIR"
            cp -r "$BK/etc/mosquitto/cert/." "$CERT_DIR/" 2>/dev/null
            chmod 600 "$CERT_DIR/"*.pem 2>/dev/null
        fi
        rm -rf "$BK"
        # 恢复后兜底：确保密码文件真实存在且可读，避免 "Unable to open pwfile"
        uci set mosquitto.owrt.use_uci='1' 2>/dev/null
        ensure_pwfile
        uci commit mosquitto 2>/dev/null
        # 重建并重启
        rm -f /tmp/mosquitto.generated.conf
        /etc/init.d/mosquitto start >/dev/null 2>&1
        sleep 1
        if pidof mosquitto >/dev/null 2>&1; then
            echo "配置恢复成功，服务已重启 (PID $(pidof mosquitto))"
        else
            echo "配置已恢复，但服务启动失败，请查看日志"
        fi
        ;;

    *)
        echo "用法: $0 {status|start|stop|restart|get_conf_mode|conf_read|conf_set|conf_switch|conf_apply|conf_check [fix]|conf_raw_save|get_config|save_config|list_users|add_user|del_user|inspect [user pass host port]|save_inspect [user pass host port]|get_inspect|fw_list|fw_add|check_components|install_component|uninstall_component|tls_status|tls_save|save_password|get_password|backup|restore}"
        ;;
esac
