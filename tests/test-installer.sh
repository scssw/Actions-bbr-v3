#!/usr/bin/env bash
set -euo pipefail

# 加载真实函数，避免执行菜单、安装依赖或修改宿主机。
ROOT_DIR=$(cd "$(dirname "$0")/.." && pwd)
eval "$(awk '/^gh_api_get\(\)/ {capture=1} /^# --- 主要执行流程 ---/ {exit} capture' "$ROOT_DIR/install.sh")"
TEST_DIR=$(mktemp -d)
trap 'rm -rf "$TEST_DIR"' EXIT
fail() { echo "失败：$*" >&2; return 1; }
expect_failure() { if "$@"; then fail "预期被拒绝，但执行成功：$*"; fi; }

# 只模拟外部系统命令，安装、包校验、回退和 IPv6 管理均执行真实函数。
setup_fixture() {
    CASE_DIR=$(mktemp -d "$TEST_DIR/case.XXXXXX")
    BOOT_DIR="$CASE_DIR/boot"
    BOOT_BACKUP_DIR="$CASE_DIR/backups"
    DKMS_STATE_DIR="$CASE_DIR/dkms"
    IPV6_CONF="$CASE_DIR/99-joeyblog-ipv6.conf"
    IPV6_PROC_DIR="$CASE_DIR/proc-ipv6"
    IPV6_STATE_FILE="$CASE_DIR/state/ipv6-before-disable"
    SYSCTL_CONF="$CASE_DIR/sysctl.d/99-joeyblog.conf"
    SYSCTL_D_DIR="$CASE_DIR/sysctl.d"
    MODULES_CONF="$CASE_DIR/joeyblog-qdisc.conf"
    MODULES_NET_CONF="$CASE_DIR/99-joeyblog-net.conf"
    MODPROBE_CONNTRACK_CONF="$CASE_DIR/99-joeyblog-conntrack.conf"
    ETC_SYSCTL_CONF="$CASE_DIR/etc-sysctl.conf"
    HOSTS_FILE="$CASE_DIR/etc-hosts"
    mkdir -p "$SYSCTL_D_DIR"
    GRUB_DEFAULT_FILE="$CASE_DIR/etc-default-grub"
    GRUB_CFG_FILE=""
    PROC_MEMINFO_FILE="$CASE_DIR/meminfo"
    PROC_SNMP_FILE="$CASE_DIR/snmp"
    PROC_CONNTRACK_COUNT_FILE="$CASE_DIR/ct_count"
    PROC_CONNTRACK_MAX_FILE="$CASE_DIR/ct_max"
    SYS_CONNTRACK_HASHSIZE_FILE="$CASE_DIR/ct_hashsize"
    PACKAGE_DIR="$CASE_DIR/packages"
    COMMAND_LOG="$CASE_DIR/commands"
    RELEASE='7.3.1-joeyblog-bbrv3'
    MOCK_DPKG_FAILURE=0
    MOCK_AUDIT=''
    MOCK_HYPERV=0
    MOCK_PACKAGE_ARCH='amd64'
    MOCK_PACKAGE_STATUS='install ok installed'
    MOCK_GRUB_FAILURE=0
    MOCK_MISSING_INITRD=0
    MOCK_DKMS_STATUS=''
    MOCK_DKMS_FAILURE=0
    MOCK_RESTORE_FAILURE=0
    MOCK_IPV4_ROUTE='default via 192.0.2.1 dev eth0'
    SSH_CONNECTION=''
    SSH_CLIENT=''
    mkdir -p "$BOOT_DIR/grub" "$PACKAGE_DIR" "$DKMS_STATE_DIR" "$CASE_DIR/payload/boot"
    echo original-grub > "$BOOT_DIR/grub/grub.cfg"
    echo original-env > "$BOOT_DIR/grub/grubenv"
    echo old-kernel > "$BOOT_DIR/vmlinuz-old"
    : > "$COMMAND_LOG"
    : > "$CASE_DIR/modules"
    touch "$PACKAGE_DIR/linux-image-$RELEASE.deb" "$PACKAGE_DIR/linux-headers-$RELEASE.deb"
    printf '%s\n' 'CONFIG_HYPERV=y' 'CONFIG_HYPERV_VMBUS=y' 'CONFIG_HYPERV_STORAGE=y' \
        'CONFIG_HYPERV_NET=y' 'CONFIG_PCI_HYPERV=y' 'CONFIG_BLK_DEV_SD=y' > "$CASE_DIR/payload/boot/config-$RELEASE"
    tar -cf "$CASE_DIR/payload.tar" -C "$CASE_DIR/payload" .
    local iface
    for iface in all default a0 eth0; do
        mkdir -p "$IPV6_PROC_DIR/$iface"
        echo 0 > "$IPV6_PROC_DIR/$iface/disable_ipv6"
    done
    echo 1 > "$IPV6_PROC_DIR/a0/disable_ipv6"
    sudo() {
        if [[ "$1" == tee && "${2:-}" == "$IPV6_PROC_DIR/a0/disable_ipv6" && "$MOCK_RESTORE_FAILURE" == 1 ]]; then
            return 1
        fi
        if [[ "$1" == tee && "${2:-}" == "$IPV6_PROC_DIR/all/disable_ipv6" ]]; then
            local value switch_file
            value=$(cat)
            for switch_file in "$IPV6_PROC_DIR"/*/disable_ipv6; do
                [[ "$switch_file" == "$IPV6_PROC_DIR/default/disable_ipv6" ]] && continue
                printf '%s\n' "$value" > "$switch_file"
            done
            printf '%s\n' "$value"
        else
            "$@"
        fi
    }
    apt-get() { printf 'apt-get %s\n' "$*" >> "$COMMAND_LOG"; return 1; }
    dkms() { printf '%s\n' "$MOCK_DKMS_STATUS"; [[ "$MOCK_DKMS_FAILURE" == 0 ]]; }
    dpkg() {
        case "$1" in
            --print-architecture) echo amd64 ;;
            --audit) printf '%s' "$MOCK_AUDIT" ;;
            -i)
                printf 'dpkg %s\n' "$*" >> "$COMMAND_LOG"
                # postinst 即使报错，也可能已经重写引导配置。
                echo new-grub > "$BOOT_DIR/grub/grub.cfg"
                echo new-env > "$BOOT_DIR/grub/grubenv"
                echo new-kernel > "$BOOT_DIR/vmlinuz-$RELEASE"
                if [[ "$MOCK_MISSING_INITRD" == 0 ]]; then echo initrd > "$BOOT_DIR/initrd.img-$RELEASE"; fi
                [[ "$MOCK_DPKG_FAILURE" == 0 ]]
                ;;
            *) fail "未预期的 dpkg 操作：$*" ;;
        esac
    }
    dpkg-deb() {
        case "$1" in
            -I) return 0 ;;
            -f)
                case "$3" in
                    Package) local filename="${2##*/}"; echo "${filename%.deb}" ;;
                    Architecture) echo "$MOCK_PACKAGE_ARCH" ;;
                    *) return 1 ;;
                esac
                ;;
            --fsys-tarfile) cat "$CASE_DIR/payload.tar" ;;
            *) return 1 ;;
        esac
    }
    dpkg-query() { printf '%s' "$MOCK_PACKAGE_STATUS"; }
    update-grub() {
        echo update-grub >> "$COMMAND_LOG"
        echo updated-grub > "$BOOT_DIR/grub/grub.cfg"
        [[ "$MOCK_GRUB_FAILURE" == 0 ]]
    }
    reboot() { echo reboot >> "$COMMAND_LOG"; }
    is_hyperv_system() { [[ "$MOCK_HYPERV" == 1 ]]; }
    lsinitramfs() { cat "$CASE_DIR/modules"; }
    ip() { printf '%s\n' "$MOCK_IPV4_ROUTE"; }
    sysctl() {
        printf 'sysctl %s\n' "$*" >> "$COMMAND_LOG"
        case "$1" in
            -n) local key="${2#net.ipv6.conf.}"; cat "$IPV6_PROC_DIR/${key%.disable_ipv6}/disable_ipv6" ;;
            -p) local switch_file; for switch_file in "$IPV6_PROC_DIR"/*/disable_ipv6; do echo 1 > "$switch_file"; done ;;
            --system) return 0 ;;
        esac
    }
}

assert_original_boot() {
    [[ "$(cat "$BOOT_DIR/grub/grub.cfg")" == original-grub ]] || fail '未恢复原有 GRUB 配置'
    [[ "$(cat "$BOOT_DIR/grub/grubenv")" == original-env ]] || fail '未恢复原有 GRUB 环境'
    [[ "$(cat "$BOOT_DIR/vmlinuz-old")" == old-kernel ]] || fail '旧内核丢失'
    ! grep -q 'reboot\|apt-get' "$COMMAND_LOG" || fail '失败后重启或删除了旧内核'
}

test_failed_install_preserves_old_kernel() (
    setup_fixture
    MOCK_DPKG_FAILURE=1
    expect_failure install_packages "$PACKAGE_DIR" > "$CASE_DIR/output"
    grep -q '^dpkg -i ' "$COMMAND_LOG" || fail '没有执行到真实安装路径'
    ! grep -q update-grub "$COMMAND_LOG" || fail 'dpkg 失败后仍更新引导'
    assert_original_boot
)

test_missing_initramfs_and_grub_failure() (
    setup_fixture
    MOCK_MISSING_INITRD=1
    expect_failure install_packages "$PACKAGE_DIR" > "$CASE_DIR/output"
    assert_original_boot
    MOCK_MISSING_INITRD=0
    MOCK_GRUB_FAILURE=1
    expect_failure install_packages "$PACKAGE_DIR" > "$CASE_DIR/output"
    assert_original_boot
)

test_preflight_rejects_incompatible_system() (
    setup_fixture
    MOCK_DKMS_STATUS='mimic/0.7.1, 6.17.0-oracle, aarch64: installed'
    expect_failure install_packages "$PACKAGE_DIR" > "$CASE_DIR/output"
    [[ ! -s "$COMMAND_LOG" ]] || fail 'mimic 预检失败仍执行了安装'
    MOCK_DKMS_STATUS=''
    mkdir -p "$DKMS_STATE_DIR/mimic/0.7.1"
    assert_compatible_dkms
    rmdir "$DKMS_STATE_DIR/mimic/0.7.1"
    MOCK_DKMS_FAILURE=1
    expect_failure assert_compatible_dkms > "$CASE_DIR/output"
    MOCK_DKMS_FAILURE=0
    MOCK_AUDIT='linux-image is half-configured'
    expect_failure install_packages "$PACKAGE_DIR" > "$CASE_DIR/output"
    MOCK_AUDIT=''
    MOCK_PACKAGE_ARCH='arm64'
    expect_failure install_packages "$PACKAGE_DIR" > "$CASE_DIR/output"
    [[ ! -s "$COMMAND_LOG" ]] || fail '包/系统预检失败仍执行了安装'
)

test_azure_requires_drivers_before_install() (
    setup_fixture
    MOCK_HYPERV=1
    printf 'CONFIG_BLK_DEV_SD=y\n' > "$CASE_DIR/payload/boot/config-$RELEASE"
    tar -cf "$CASE_DIR/payload.tar" -C "$CASE_DIR/payload" .
    expect_failure install_packages "$PACKAGE_DIR" > "$CASE_DIR/output"
    [[ ! -s "$COMMAND_LOG" ]] || fail 'Azure 缺驱动仍执行了安装'
)

test_azure_vmbus_config_versions() (
    setup_fixture
    MOCK_HYPERV=1
    KERNEL_PACKAGE_RELEASE='7.2.10-joeyblog-bbrv3'
    sed '/CONFIG_HYPERV_VMBUS=/d' "$CASE_DIR/payload/boot/config-$RELEASE" > "$CASE_DIR/no-vmbus.config"
    cat "$CASE_DIR/no-vmbus.config" > "$CASE_DIR/disabled-vmbus.config"
    echo '# CONFIG_HYPERV_VMBUS is not set' >> "$CASE_DIR/disabled-vmbus.config"
    expect_failure assert_cloud_kernel_config "$CASE_DIR/disabled-vmbus.config" > "$CASE_DIR/output"
    KERNEL_PACKAGE_RELEASE='6.1.0-joeyblog-bbrv3'
    assert_cloud_kernel_config "$CASE_DIR/no-vmbus.config"
)

test_package_pair_must_be_complete_and_match() (
    setup_fixture
    rm "$PACKAGE_DIR/linux-headers-$RELEASE.deb"
    expect_failure install_packages "$PACKAGE_DIR" > "$CASE_DIR/output"
    touch "$PACKAGE_DIR/linux-headers-7.2.8-joeyblog-bbrv3.deb"
    expect_failure install_packages "$PACKAGE_DIR" > "$CASE_DIR/output"
    [[ ! -s "$COMMAND_LOG" ]] || fail '缺 headers 或版本错配仍执行了安装'
)

test_azure_checks_modular_drivers_in_initramfs() (
    setup_fixture
    MOCK_HYPERV=1
    printf '%s\n' 'CONFIG_HYPERV=m' 'CONFIG_HYPERV_VMBUS=m' 'CONFIG_HYPERV_STORAGE=m' \
        'CONFIG_HYPERV_NET=m' 'CONFIG_PCI_HYPERV=m' 'CONFIG_BLK_DEV_SD=y' > "$CASE_DIR/payload/boot/config-$RELEASE"
    tar -cf "$CASE_DIR/payload.tar" -C "$CASE_DIR/payload" .
    expect_failure install_packages "$PACKAGE_DIR" > "$CASE_DIR/output"
    assert_original_boot
    printf '%s\n' 'usr/lib/modules/kernel/hv_vmbus.ko.zst' 'usr/lib/modules/kernel/hv_storvsc.ko.xz' \
        'usr/lib/modules/kernel/hv_netvsc.ko' 'usr/lib/modules/kernel/pci-hyperv.ko.gz' > "$CASE_DIR/modules"
    install_packages "$PACKAGE_DIR" <<< n > "$CASE_DIR/output"
    [[ "$(cat "$BOOT_DIR/grub/grub.cfg")" == updated-grub ]] || fail '安全安装后未更新 GRUB'
    ! grep -q reboot "$COMMAND_LOG" || fail '拒绝重启后仍执行了重启'
)

test_success_preserves_old_kernel_and_requires_reboot() (
    setup_fixture
    install_packages "$PACKAGE_DIR" <<< n > "$CASE_DIR/output"
    [[ -s "$BOOT_DIR/vmlinuz-old" ]] || fail '成功安装删除了旧内核'
    grep -q '当前仍在运行' "$CASE_DIR/output" || fail '未区分安装成功与实际运行'
    ! grep -q 'reboot\|apt-get' "$COMMAND_LOG" || fail '未授权重启或删除了旧内核'
)

test_ipv6_connection_protection() (
    setup_fixture
    SSH_CONNECTION='2001:db8::1 12345 2001:db8::2 22'
    expect_failure disable_ipv6 > "$CASE_DIR/output"
    [[ ! -f "$IPV6_CONF" && ! -s "$COMMAND_LOG" ]] || fail 'IPv6 SSH 被修改'
    SSH_CONNECTION=''
    SSH_CLIENT='2001:db8::1 12345 22'
    expect_failure disable_ipv6 > "$CASE_DIR/output"
    SSH_CLIENT=''
    MOCK_IPV4_ROUTE=''
    expect_failure disable_ipv6 > "$CASE_DIR/output"
    [[ ! -f "$IPV6_CONF" && ! -s "$COMMAND_LOG" ]] || fail '无 IPv4 出口仍禁用了 IPv6'
)

test_ipv6_disable_and_restore_own_config() (
    setup_fixture
    echo 'net.ipv6.bindv6only = 1' > "$CASE_DIR/admin.conf"
    disable_ipv6 <<< n > "$CASE_DIR/output"
    [[ ! -f "$IPV6_CONF" ]] || fail '取消后仍写了 IPv6 配置'
    disable_ipv6 <<< y > "$CASE_DIR/output"
    grep -q 'net.ipv6.conf.all.disable_ipv6 = 1' "$IPV6_CONF" || fail '未持久禁用 IPv6'
    [[ "$(cat "$IPV6_PROC_DIR/all/disable_ipv6")" == 1 ]] || fail 'IPv6 未即时禁用'
    cp "$IPV6_STATE_FILE" "$CASE_DIR/initial-snapshot"
    disable_ipv6 <<< y > "$CASE_DIR/output"
    cmp "$IPV6_STATE_FILE" "$CASE_DIR/initial-snapshot" || fail '重复禁用覆盖原始状态'
    mkdir -p "$IPV6_PROC_DIR/new0"
    echo 1 > "$IPV6_PROC_DIR/new0/disable_ipv6"
    rm -r "$IPV6_PROC_DIR/eth0"
    MOCK_RESTORE_FAILURE=1
    expect_failure restore_ipv6 > "$CASE_DIR/output"
    [[ -f "$IPV6_STATE_FILE" ]] || fail '恢复失败丢失重试快照'
    MOCK_RESTORE_FAILURE=0
    restore_ipv6 > "$CASE_DIR/output"
    [[ ! -f "$IPV6_CONF" && ! -f "$IPV6_STATE_FILE" && "$(cat "$IPV6_PROC_DIR/all/disable_ipv6")" == 0 ]] || fail 'IPv6 未恢复'
    [[ "$(cat "$IPV6_PROC_DIR/a0/disable_ipv6")" == 1 ]] || fail '管理员原有接口禁用状态丢失'
    [[ "$(cat "$IPV6_PROC_DIR/new0/disable_ipv6")" == 0 ]] || fail '新接口未沿用原 default'
    grep -q 'a0' "$CASE_DIR/output" || fail '未提示仍禁用的接口'
    [[ "$(cat "$CASE_DIR/admin.conf")" == 'net.ipv6.bindv6only = 1' ]] || fail '修改了管理员的 IPv6 配置'
)

test_real_deb_package_metadata() (
    if ! command -v dpkg-deb >/dev/null 2>&1; then
        echo '跳过：宿主机没有 dpkg-deb；Linux CI 执行真实 deb 校验。'
        return 0
    fi
    local fixture_dir release host_arch package_name root_dir
    fixture_dir=$(mktemp -d "$TEST_DIR/real-deb.XXXXXX")
    release='7.3.1-joeyblog-bbrv3'
    host_arch=$(dpkg --print-architecture)
    mkdir -p "$fixture_dir/packages"
    for package_name in "linux-image-$release" "linux-headers-$release"; do
        root_dir="$fixture_dir/$package_name"
        mkdir -p "$root_dir/DEBIAN" "$root_dir/boot" "$root_dir/usr/share/test-payload"
        printf 'Package: %s\nVersion: 7.3.1-1\nArchitecture: %s\nMaintainer: 测试 <test@example.invalid>\nDescription: 安装脚本回归测试\n' \
            "$package_name" "$host_arch" > "$root_dir/DEBIAN/control"
        echo CONFIG_HYPERV=y > "$root_dir/boot/config-$release"
        # 配置后还有大量载荷，确保 tar 消费完整流，不产生 SIGPIPE 假失败。
        dd if=/dev/zero of="$root_dir/usr/share/test-payload/trailing-data" bs=1024 count=2048 2>/dev/null
        dpkg-deb --build "$root_dir" "$fixture_dir/packages/$package_name.deb" >/dev/null
    done
    is_hyperv_system() { return 1; }
    validate_kernel_packages "$fixture_dir/packages"
    [[ "$KERNEL_PACKAGE_RELEASE" == "$release" ]] || fail '真实 deb 版本解析错误'
    [[ "${#KERNEL_DEB_FILES[@]}" == 2 ]] || fail '真实 deb 配对失败'
    grep -qx CONFIG_HYPERV=y "$fixture_dir/packages/kernel.config" || fail '真实 deb 配置提取失败'
)

test_old_x86_boot_guard() (
    CPUINFO_FILE="$TEST_DIR/cpuinfo"
    printf 'flags\t: sse4_2 avx avx2 bmi1\n' > "$CPUINFO_FILE"
    for tag in x86_64-7.3.4 x86_64-7.3.9-max x86_64-7.3.10; do
        expect_failure download_and_install_release '[]' "$tag" > "$TEST_DIR/reject.log"
        grep -q 'BMI' "$TEST_DIR/reject.log" || fail "未在下载前拦住 $tag"
    done
    printf 'flags\t: sse4_2 avx bmi2\n' > "$CPUINFO_FILE"
    expect_failure assert_release_cpu x86_64-7.3.6-max > /dev/null
    for tag in arm64-7.3.4 x86_64-7.3.3 x86_64-7.4.0-max; do
        assert_release_cpu "$tag"
    done
    printf 'flags\t: sse4_2 avx bmi1 avx2 bmi2\n' > "$CPUINFO_FILE"
    assert_release_cpu x86_64-7.3.10-max
)

test_download_filters_and_isolates_packages() (
    if ! command -v jq >/dev/null 2>&1; then
        echo '跳过：宿主机没有 jq。'
        return 0
    fi
    local download_log fixture_dir release_json
    fixture_dir=$(mktemp -d "$TEST_DIR/download.XXXXXX")
    download_log="$fixture_dir/downloads"
    : > "$download_log"
    release_json='[{"tag_name":"x86_64-7.3.1","assets":[
      {"name":"linux-image-7.3.1-joeyblog-bbrv3_7.3.1-1_amd64.deb","browser_download_url":"https://example.invalid/linux-image-7.3.1-joeyblog-bbrv3_7.3.1-1_amd64.deb"},
      {"name":"linux-headers-7.3.1-joeyblog-bbrv3_7.3.1-1_amd64.deb","browser_download_url":"https://example.invalid/linux-headers-7.3.1-joeyblog-bbrv3_7.3.1-1_amd64.deb"},
      {"name":"linux-image-7.3.1-joeyblog-bbrv3-dbg_7.3.1-1_amd64.deb","browser_download_url":"https://example.invalid/debug.deb"},
      {"name":"linux-libc-dev_7.3.1-1_amd64.deb","browser_download_url":"https://example.invalid/libc.deb"},
      {"name":"x86_64-7.3.1.config","browser_download_url":"https://example.invalid/kernel.config"}]}]'
    wget() { printf '%s\n' "$3" >> "$download_log"; [[ "$4" == -O ]] || return 1; touch "$5"; }
    install_packages() {
        [[ "$1" == */bbrv3.* ]] || fail '未使用独立临时目录'
        [[ "$(find "$1" -name '*.deb' | wc -l | tr -d ' ')" == 2 ]] || fail '下载了非内核包'
        printf '%s\n' "$1" > "$fixture_dir/package-dir"
    }
    download_and_install_release "$release_json" x86_64-7.3.1 >/dev/null
    [[ "$(wc -l < "$download_log" | tr -d ' ')" == 2 ]] || fail '下载筛选错误'
    ! grep -q 'libc\|debug\|config' "$download_log" || fail '下载了无关文件'
    [[ ! -e "$(cat "$fixture_dir/package-dir")" ]] || fail '下载目录未清理'
)

test_detect_bbr_version_variants() (
    setup_fixture
    local mock_uname='7.2.8-joeyblog-bbrv3' mock_algo='bbr' mock_avail='reno cubic bbr' mock_modinfo='version:        3'
    uname() { echo "$mock_uname"; }
    modinfo() { printf '%s\n' "$mock_modinfo"; }
    ss() { return 0; }
    sysctl() {
        if [[ "$1" == -n && "$2" == net.ipv4.tcp_congestion_control ]]; then echo "$mock_algo"
        elif [[ "$1" == -n && "$2" == net.ipv4.tcp_available_congestion_control ]]; then echo "$mock_avail"
        fi
    }

    detect_bbr_version
    [[ "$DETECTED_BBR_MAJOR" == "3" ]] || fail "未能识别 BBR v3 (got $DETECTED_BBR_MAJOR)"

    mock_modinfo='version:        2'
    mock_uname='6.6.0-custom'
    detect_bbr_version
    [[ "$DETECTED_BBR_MAJOR" == "2" ]] || fail "未能识别 BBR v2 (got $DETECTED_BBR_MAJOR)"

    mock_modinfo=''
    mock_uname='6.1.0-31-amd64'
    mock_algo='bbr2'
    mock_avail='reno cubic bbr2'
    detect_bbr_version
    [[ "$DETECTED_BBR_MAJOR" == "2" ]] || fail "未能通过 bbr2 算法识别 BBR v2 (got $DETECTED_BBR_MAJOR)"

    mock_algo='bbr'
    mock_avail='reno cubic bbr'
    detect_bbr_version
    [[ "$DETECTED_BBR_MAJOR" == "1" ]] || fail "未能识别原生 BBR v1 (got $DETECTED_BBR_MAJOR)"

    mock_uname='7.2.8-joeyblog-bbrv3'
    detect_bbr_version
    [[ "$DETECTED_BBR_MAJOR" == "3" ]] || fail "未能在无 modinfo 时通过内核名识别 BBR v3 (got $DETECTED_BBR_MAJOR)"

    mock_uname='5.15.0-bbrplus'
    detect_bbr_version
    [[ "$DETECTED_BBR_MAJOR" == "bbrplus" ]] || fail "未能识别 BBRplus (got $DETECTED_BBR_MAJOR)"
)

test_bbr1_switch_selects_stock_kernel_and_rolls_back() (
    setup_fixture
    echo kernel-v3 > "$BOOT_DIR/vmlinuz-7.2.8-joeyblog-bbrv3"
    echo initrd-v3 > "$BOOT_DIR/initrd.img-7.2.8-joeyblog-bbrv3"
    echo kernel-61 > "$BOOT_DIR/vmlinuz-6.1.0-31-amd64"
    echo initrd-61 > "$BOOT_DIR/initrd.img-6.1.0-31-amd64"
    echo kernel-510 > "$BOOT_DIR/vmlinuz-5.10.0-20-amd64"
    echo initrd-510 > "$BOOT_DIR/initrd.img-5.10.0-20-amd64"
    cat > "$GRUB_DEFAULT_FILE" <<'EOF'
GRUB_DEFAULT=0
GRUB_TIMEOUT=2
EOF
    cat > "$BOOT_DIR/grub/grub.cfg" <<'EOF'
menuentry 'Debian GNU/Linux' $menuentry_id_option 'gnulinux-simple-uuid1' {
}
submenu 'Advanced options for Debian GNU/Linux' $menuentry_id_option 'gnulinux-advanced-uuid1' {
	menuentry 'Debian GNU/Linux, with Linux 7.2.8-joeyblog-bbrv3' $menuentry_id_option 'gnulinux-7.2.8-joeyblog-bbrv3-advanced-uuid1' {
	}
	menuentry 'Debian GNU/Linux, with Linux 6.1.0-31-amd64' $menuentry_id_option 'gnulinux-6.1.0-31-amd64-advanced-uuid1' {
	}
	menuentry 'Debian GNU/Linux, with Linux 6.1.0-31-amd64 (recovery mode)' $menuentry_id_option 'gnulinux-6.1.0-31-amd64-recovery-uuid1' {
	}
}
EOF
    local found_kernels entry_id
    found_kernels=$(find_stock_bbr1_kernels)
    [[ "$(printf '%s\n' "$found_kernels" | head -n 1)" == "6.1.0-31-amd64" ]] || fail "未按最新版本优先选出原版内核：$found_kernels"
    ! printf '%s\n' "$found_kernels" | grep -q joeyblog || fail '不应把 joeyblog 内核当作 BBR v1 原版内核'

    entry_id=$(find_grub_entry_id_for_kernel '6.1.0-31-amd64')
    [[ "$entry_id" == 'gnulinux-advanced-uuid1>gnulinux-6.1.0-31-amd64-advanced-uuid1' ]] || fail "GRUB submenu ID 解析错误：$entry_id"

    # 测试 update-grub 失败时自动回滚 GRUB_DEFAULT
    MOCK_GRUB_FAILURE=1
    expect_failure switch_grub_to_kernel '6.1.0-31-amd64' > "$CASE_DIR/grub-fail.out"
    grep -qx 'GRUB_DEFAULT=0' "$GRUB_DEFAULT_FILE" || fail 'update-grub 失败后未回滚 GRUB_DEFAULT'

    # 正常切换流程（菜单 15）
    MOCK_GRUB_FAILURE=0
    uname() { echo '7.2.8-joeyblog-bbrv3'; }
    modinfo() { echo 'version:        3'; }
    sysctl() {
        case "$2" in
            net.ipv4.tcp_congestion_control) echo bbr ;;
            net.core.default_qdisc) echo fq ;;
            net.ipv4.tcp_available_congestion_control) echo 'reno cubic bbr' ;;
        esac
    }
    install_or_switch_bbr1 <<< $'1\nn\n' > "$CASE_DIR/bbr1.out"
    grep -Fq 'GRUB_DEFAULT="gnulinux-advanced-uuid1>gnulinux-6.1.0-31-amd64-advanced-uuid1"' "$GRUB_DEFAULT_FILE" || fail '未写入目标 BBR v1 内核的 GRUB_DEFAULT'
    grep -q 'tcp_bbr' "$MODULES_NET_CONF" || fail '未写入开机加载 tcp_bbr'
    grep -q 'net.ipv4.tcp_congestion_control = bbr' "$SYSCTL_CONF" || fail '未持久化 bbr 配置'
    [[ -s "$BOOT_DIR/vmlinuz-7.2.8-joeyblog-bbrv3" ]] || fail '切换 BBR v1 时不应删除原 BBR v3 内核'
    ! grep -q '^reboot$' "$COMMAND_LOG" || fail '用户拒绝重启后仍调用了 reboot'
)

test_host_network_health_audit_recommendations() (
    setup_fixture
    printf 'MemTotal:         465920 kB\nMemAvailable:      61440 kB\nSwapTotal:       2097152 kB\n' > "$PROC_MEMINFO_FILE"
    printf 'Tcp: RtoAlgorithm RtoMin RtoMax MaxConn ActiveOpens PassiveOpens AttemptFails EstabResets CurrEstab InSegs OutSegs RetransSegs\nTcp: 1 200 120000 -1 10 20 0 0 100 10000 10000 800\n' > "$PROC_SNMP_FILE"
    echo 3900 > "$PROC_CONNTRACK_COUNT_FILE"
    echo 4096 > "$PROC_CONNTRACK_MAX_FILE"
    echo 4096 > "$SYS_CONNTRACK_HASHSIZE_FILE"
    printf 'net.core.rmem_max = 212992\n' > "$ETC_SYSCTL_CONF"

    uname() { echo '7.2.8-joeyblog-bbrv3'; }
    modinfo() { echo 'version:        3'; }
    dmesg() { printf '[1234.5] nf_conntrack: table full, dropping packet\n[1235.0] Out of memory: Killed process 999 (app)\n'; }
    tc() { echo 'qdisc fq 0: dev eth0 root'; }
    sysctl() {
        case "$2" in
            net.ipv4.tcp_congestion_control) echo bbr ;;
            net.ipv4.tcp_available_congestion_control) echo 'reno cubic bbr' ;;
            net.core.default_qdisc) echo fq ;;
            net.core.rmem_default|net.core.wmem_default|net.core.rmem_max|net.core.wmem_max) echo 212992 ;;
            net.ipv4.tcp_rmem) echo '4096 131072 6291456' ;;
            net.ipv4.tcp_wmem) echo '4096 16384 4194304' ;;
            net.ipv4.tcp_notsent_lowat) echo 4294967295 ;;
            net.ipv4.tcp_slow_start_after_idle) echo 1 ;;
            net.ipv4.tcp_mtu_probing) echo 0 ;;
            net.ipv4.tcp_syn_retries|net.ipv4.tcp_synack_retries) echo 2 ;;
            net.core.somaxconn) echo 4096 ;;
            net.core.netdev_max_backlog) echo 1000 ;;
            net.netfilter.nf_conntrack_tcp_timeout_established) echo 432000 ;;
            net.netfilter.nf_conntrack_tcp_timeout_time_wait) echo 120 ;;
        esac
    }

    check_host_network_health > "$CASE_DIR/health.out"
    grep -q 'table full' "$CASE_DIR/health.out" || fail '未检测到 conntrack 溢满丢包建议'
    grep -q 'rmem_max / wmem_max' "$CASE_DIR/health.out" || fail '未检测到 rmem/wmem 过小建议'
    grep -q 'OOM' "$CASE_DIR/health.out" || fail '未检测到 OOM 告警建议'
    grep -q '菜单 15' "$CASE_DIR/health.out" || fail '高重传 + BBR v3 时未建议切换 BBR v1'
    grep -q 'tcp_syn_retries' "$CASE_DIR/health.out" || fail '未检测到 syn_retries 过低建议'
    grep -q '覆盖' "$CASE_DIR/health.out" || fail '未检测到 /etc/sysctl.conf 覆盖冲突'
    [[ ! -f "$SYSCTL_CONF" ]] || fail '只读体检不应写入 sysctl 配置文件'
)

test_high_loss_tuning_adapts_to_ram_and_clears() (
    setup_fixture
    printf 'MemTotal:         465920 kB\n' > "$PROC_MEMINFO_FILE"
    echo 4096 > "$PROC_CONNTRACK_MAX_FILE"
    echo 4096 > "$SYS_CONNTRACK_HASHSIZE_FILE"
    printf 'net.core.rmem_max = 134217728\nnet.core.somaxconn = 65535fs.file-max = 512000\n' > "$ETC_SYSCTL_CONF"
    printf 'net.ipv4.tcp_syn_retries = 2\nnet.ipv4.tcp_synack_retries = 2\n' > "$SYSCTL_D_DIR/99-ssr-tuning.conf"
    printf '127.0.0.1 localhost\n' > "$HOSTS_FILE"
    hostname() { echo 'sunworking.alice.ws'; }
    ensure_hosts_hostname
    grep -qx '127.0.1.1 sunworking.alice.ws sunworking' "$HOSTS_FILE" || fail '未自动补全 /etc/hosts 主机名映射'
    ensure_hosts_hostname
    [[ "$(grep -c 'sunworking.alice.ws' "$HOSTS_FILE")" == "1" ]] || fail 'ensure_hosts_hostname 不应重复追加'

    uname() { echo '6.1.0-31-amd64'; }
    modinfo() { return 0; }
    modprobe() { return 0; }
    lsmod() { echo 'sch_fq 16384 0'; }
    tc() {
        if [[ "$1" == qdisc && "$2" == show ]]; then
            echo 'qdisc htb 1: dev eth0 root'
        elif [[ "$1" == qdisc && "$2" == replace ]]; then
            echo 'tc-replace-called' >> "$COMMAND_LOG"
        fi
    }
    sysctl() {
        case "$1" in
            -w|-p|--system) return 0 ;;
            -n)
                case "$2" in
                    net.core.default_qdisc) echo fq ;;
                    net.ipv4.tcp_congestion_control) echo bbr ;;
                    net.ipv4.tcp_available_congestion_control) echo 'reno cubic bbr' ;;
                    net.ipv4.tcp_rmem) echo '4096 262144 16777216' ;;
                    net.ipv4.tcp_wmem) echo '4096 131072 16777216' ;;
                    net.ipv4.tcp_syn_retries|net.ipv4.tcp_synack_retries) echo 5 ;;
                    net.ipv4.tcp_notsent_lowat) echo 16384 ;;
                    net.netfilter.nf_conntrack_max) echo 65536 ;;
                esac
                ;;
        esac
    }

    apply_high_loss_tuning <<< y > "$CASE_DIR/hl512.out"
    grep -qx 'net.core.rmem_max = 16777216' "$SYSCTL_CONF" || fail '512MB 档位未使用 16MB 缓冲上限'
    grep -qx 'net.netfilter.nf_conntrack_max = 65536' "$SYSCTL_CONF" || fail '未写入 conntrack_max = 65536'
    grep -qx 'net.ipv4.tcp_syn_retries = 5' "$SYSCTL_CONF" || fail '未恢复 tcp_syn_retries = 5'
    grep -qx 'net.ipv4.tcp_notsent_lowat = 16384' "$SYSCTL_CONF" || fail '未写入 tcp_notsent_lowat = 16384'
    grep -qx 'options nf_conntrack hashsize=16384' "$MODPROBE_CONNTRACK_CONF" || fail '未持久化 conntrack hashsize'
    [[ "$(cat "$SYS_CONNTRACK_HASHSIZE_FILE")" == "16384" ]] || fail '未立即写入运行态 hashsize'
    grep -q 'nf_conntrack' "$MODULES_NET_CONF" || fail '未写入开机加载 nf_conntrack'
    ! grep -q 'tc-replace-called' "$COMMAND_LOG" || fail '网卡运行 HTB 限速队列时不应强行覆盖为 fq'
    grep -q '^# \[commented by Actions-bbr-v3\] net\.core\.rmem_max' "$ETC_SYSCTL_CONF" || fail '未注释 /etc/sysctl.conf 冲突行'
    grep -q '^# \[commented by Actions-bbr-v3\] net\.ipv4\.tcp_syn_retries' "$SYSCTL_D_DIR/99-ssr-tuning.conf" || fail '未注释晚于 99-joeyblog.conf 的 sysctl.d 冲突文件'

    # 测试 2GB+ 档位
    get_high_loss_profile_params 4096
    [[ "$HL_BUF_MAX_MB" == "64" && "$HL_CONNTRACK_MAX" == "131072" && "$HL_CONNTRACK_HASHSIZE" == "32768" ]] || fail '2GB+ 档位参数计算异常'

    # 测试菜单 11 清空能够一并清理菜单 17 的所有文件与键
    clear_network_optimizations > "$CASE_DIR/clear.out"
    ! grep -q 'nf_conntrack_max\|rmem_max\|tcp_syn_retries' "$SYSCTL_CONF" || fail '清空优化未移除高丢包调优键'
    [[ ! -f "$MODULES_NET_CONF" && ! -f "$MODPROBE_CONNTRACK_CONF" ]] || fail '清空优化未删除模块/conntrack 持久化文件'
)

test_historical_dmesg_no_false_positive_and_auto_fix_18() (
    setup_fixture
    printf 'MemTotal:         950000 kB\nMemAvailable:     440000 kB\nSwapTotal:             0 kB\n' > "$PROC_MEMINFO_FILE"
    printf 'Tcp: RtoAlgorithm RtoMin RtoMax MaxConn ActiveOpens PassiveOpens AttemptFails EstabResets CurrEstab InSegs OutSegs RetransSegs\nTcp: 1 200 120000 -1 10 20 0 0 100 10000 10000 200\n' > "$PROC_SNMP_FILE"
    echo 275 > "$PROC_CONNTRACK_COUNT_FILE"
    echo 65536 > "$PROC_CONNTRACK_MAX_FILE"
    echo 16384 > "$SYS_CONNTRACK_HASHSIZE_FILE"

    local mock_syn=2
    printf 'net.ipv4.tcp_syn_retries = 2\n' > "$SYSCTL_D_DIR/99-ssr-tuning.conf"
    uname() { echo '6.12.38+deb13-amd64'; }
    modinfo() { return 0; }
    modprobe() { return 0; }
    dmesg() { printf '[100.0] nf_conntrack: nf_conntrack: table full, dropping packet\n'; }
    tc() { echo 'qdisc fq 0: dev eth0 root'; }
    sysctl() {
        case "$1" in
            -w)
                if [[ "$2" == net.ipv4.tcp_syn_retries=* ]]; then mock_syn="${2#*=}"; fi
                return 0
                ;;
            -p|--system) return 0 ;;
            -n)
                case "$2" in
                    net.ipv4.tcp_congestion_control) echo bbr ;;
                    net.ipv4.tcp_available_congestion_control) echo 'reno cubic bbr' ;;
                    net.core.default_qdisc) echo fq ;;
                    net.core.rmem_default|net.core.wmem_default) echo 262144 ;;
                    net.core.rmem_max|net.core.wmem_max) echo 33554432 ;;
                    net.ipv4.tcp_rmem) echo '4096 262144 33554432' ;;
                    net.ipv4.tcp_wmem) echo '4096 131072 33554432' ;;
                    net.ipv4.tcp_notsent_lowat) echo 16384 ;;
                    net.ipv4.tcp_slow_start_after_idle) echo 0 ;;
                    net.ipv4.tcp_mtu_probing) echo 1 ;;
                    net.ipv4.tcp_syn_retries|net.ipv4.tcp_synack_retries) echo "$mock_syn" ;;
                    net.core.somaxconn) echo 32768 ;;
                    net.core.netdev_max_backlog) echo 32768 ;;
                    net.netfilter.nf_conntrack_tcp_timeout_established) echo 7200 ;;
                    net.netfilter.nf_conntrack_tcp_timeout_time_wait) echo 30 ;;
                esac
                ;;
        esac
    }

    # 1. conntrack 已为 65536 且占用 0% 时，历史 dmesg 溢满日志不应误报 [严重] 建议
    check_host_network_health > "$CASE_DIR/hist.out"
    ! grep -q '\[严重\].*连接追踪' "$CASE_DIR/hist.out" || fail '已扩容至 65536 后仍误报历史 dmesg 溢满'
    grep -q 'tcp_syn_retries' "$CASE_DIR/hist.out" || fail '未检出待修复的 syn_retries=2'

    # 2. 运行菜单 18 按体检建议精准自动修复，修复后复检应为健康状态
    auto_fix_by_health_audit > "$CASE_DIR/autofix.out"
    grep -qx 'net.ipv4.tcp_syn_retries = 5' "$SYSCTL_CONF" || fail '菜单 18 未修复 tcp_syn_retries'
    grep -q '^# \[commented by Actions-bbr-v3\] net\.ipv4\.tcp_syn_retries' "$SYSCTL_D_DIR/99-ssr-tuning.conf" || fail '菜单 18 未注释冲突文件'
    grep -q '当前主机网络参数健康' "$CASE_DIR/autofix.out" || fail '菜单 18 修复后复检未进入健康状态'
)

for test_name in \
    test_failed_install_preserves_old_kernel \
    test_missing_initramfs_and_grub_failure \
    test_preflight_rejects_incompatible_system \
    test_azure_requires_drivers_before_install \
    test_azure_vmbus_config_versions \
    test_package_pair_must_be_complete_and_match \
    test_azure_checks_modular_drivers_in_initramfs \
    test_success_preserves_old_kernel_and_requires_reboot \
    test_ipv6_connection_protection \
    test_ipv6_disable_and_restore_own_config \
    test_real_deb_package_metadata \
    test_old_x86_boot_guard \
    test_download_filters_and_isolates_packages \
    test_detect_bbr_version_variants \
    test_bbr1_switch_selects_stock_kernel_and_rolls_back \
    test_host_network_health_audit_recommendations \
    test_high_loss_tuning_adapts_to_ram_and_clears \
    test_historical_dmesg_no_false_positive_and_auto_fix_18; do
    "$test_name"
    echo "通过：$test_name"
done
