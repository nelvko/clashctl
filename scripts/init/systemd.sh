[Unit]
Description=placeholder_kernel_desc
Wants=network-online.target
After=network-online.target NetworkManager.service systemd-networkd.service iwd.service

[Service]
Type=simple
LimitNPROC=500
LimitNOFILE=1000000
CapabilityBoundingSet=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_SYS_TIME CAP_SYS_PTRACE CAP_DAC_READ_SEARCH CAP_DAC_OVERRIDE
AmbientCapabilities=CAP_NET_ADMIN CAP_NET_RAW CAP_NET_BIND_SERVICE CAP_SYS_TIME CAP_SYS_PTRACE CAP_DAC_READ_SEARCH CAP_DAC_OVERRIDE
Restart=always
RuntimeDirectory=clashctl-%N
RuntimeDirectoryMode=0700
EnvironmentFile=-/run/clashctl-%N/tun.env
# DHCPv6 可能晚于服务启动。只在系统允许新网卡使用 IPv6 时跳过 Mihomo 的地址探测。
ExecStartPre=/bin/sh -c 'if [ "$$1" = mihomo ] && grep -qsx 0 /proc/sys/net/ipv6/conf/default/disable_ipv6 && "$$2" -e ".tun.enable == true and .ipv6 != false" "$$3" >/dev/null; then echo SKIP_SYSTEM_IPV6_CHECK=true; fi > /run/clashctl-%N/tun.env' _ placeholder_kernel_name "placeholder_yq_path" "placeholder_config_path"
ExecStartPre=/usr/bin/sleep 1s
ExecStart=placeholder_cmd_full
ExecReload=/bin/kill -HUP $MAINPID

[Install]
WantedBy=multi-user.target
