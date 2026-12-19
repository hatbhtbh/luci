local fs = require "nixio.fs"
local http = require "luci.http"
local sys = require "luci.sys"
local uci = require "luci.model.uci".cursor()

local m, s, o

local function escape_attr(str)
	return tostring(str or ""):gsub("&", "&amp;"):gsub('"', "&quot;"):gsub("<", "&lt;"):gsub(">", "&gt;")
end

local function is_valid_port(port_str)
	local p = tonumber(port_str)
	return p ~= nil and math.floor(p) == p and p >= 1 and p <= 65535
end

local function is_valid_host(host_str)
	local h = tostring(host_str or ""):match("^%s*(.-)%s*$")
	if h == "" or h:find("%s") then
		return false
	end
	if h == "*" then
		return true
	end
	-- IPv4 点分十进制校验
	local a, b, c, d = h:match("^(%d+)%.(%d+)%.(%d+)%.(%d+)$")
	if a then
		for _, octet in ipairs({a, b, c, d}) do
			local n = tonumber(octet)
			if not n or n < 0 or n > 255 then
				return false
			end
		end
		return true
	end
	-- 主机名 / 域名合法字符校验
	if #h <= 253 and h:match("^[%w%-%.]+$") then
		if h:sub(1, 1) == "-" or h:sub(-1, -1) == "-" then
			return false
		end
		return true
	end
	return false
end

local function validate_listen_addr(raw_val)
	local v = tostring(raw_val or ""):match("^%s*(.-)%s*$")
	if v == "" then
		return nil, translate("Listen address cannot be empty.")
	end

	-- 1. 纯端口: 1~65535
	if v:match("^%d+$") then
		if is_valid_port(v) then
			return v
		end
		return nil, translate("Listen port must be between 1 and 65535.")
	end

	-- 2. Unix socket 绝对路径: /path/to/socket.sock
	if v:sub(1, 1) == "/" then
		if #v > 1 and not v:find("[%s%c]") then
			return v
		end
		return nil, translate("Invalid Unix socket path.")
	end

	-- 3. [IPv6]:端口
	local ipv6_addr, ipv6_port = v:match("^%[([^%[%]]+)%]:(%d+)$")
	if ipv6_addr and ipv6_port then
		if ipv6_addr:find(":") and ipv6_addr:match("^[%x:]+$") and is_valid_port(ipv6_port) then
			return v
		end
		return nil, translate("Invalid [IPv6]:port listen address.")
	end

	-- 4. host/IPv4/*:端口
	local host_part, port_part = v:match("^([^:%s]+):(%d+)$")
	if host_part and port_part then
		if is_valid_host(host_part) and is_valid_port(port_part) then
			return v
		end
		return nil, translate("Invalid host:port listen address.")
	end

	return nil, translate("Invalid listen format. Use port (5140), host:port, [IPv6]:port, or /unix/socket.")
end

local function has_m3u_configured(section_id)
	local use_conf = uci:get("rtp2httpd", section_id, "use_config_file")
	if use_conf == "1" then
		local content = fs.readfile("/etc/rtp2httpd.conf") or ""
		local m3u_val = content:match("\n%s*external%-m3u%s*=?%s*([^\r\n#;]+)")
			or content:match("^%s*external%-m3u%s*=?%s*([^\r\n#;]+)")
		if m3u_val and m3u_val:match("^%s*(.-)%s*$") ~= "" then
			return true
		end
		return false
	end

	local ext_m3u = uci:get("rtp2httpd", section_id, "external_m3u")
	if type(ext_m3u) == "table" then
		for _, item in ipairs(ext_m3u) do
			if tostring(item or ""):match("%S") then
				return true
			end
		end
		return false
	end

	return tostring(ext_m3u or ""):match("%S") ~= nil
end

local function build_target_url(section_id, page_type)
	local default_path = (page_type == "status") and "/status" or "/player"
	local conf_key = (page_type == "status") and "status%-page%-path" or "player%-page%-path"
	local uci_path_key = (page_type == "status") and "status_page_path" or "player_page_path"

	local port = "5140"
	local token = nil
	local page_path = default_path
	local app_prefix = ""
	local hostname = nil
	local use_conf = uci:get("rtp2httpd", section_id, "use_config_file")

	if use_conf == "1" then
		local content = fs.readfile("/etc/rtp2httpd.conf") or ""
		local p_match = content:match("\n%s*%*%s+(%d+)%s*\r?\n") or content:match("^%s*%*%s+(%d+)%s*\r?\n")
		if not p_match then
			p_match = content:match("\n%s*[^%s#;]+%s+(%d+)%s*\r?\n") or content:match("^%s*[^%s#;]+%s+(%d+)%s*\r?\n")
		end
		if p_match then port = p_match end

		local h_match = content:match("\n%s*hostname%s*=?%s*([^\r\n#;]+)") or content:match("^%s*hostname%s*=?%s*([^\r\n#;]+)")
		if h_match then hostname = h_match:match("^%s*(.-)%s*$") end

		local t_match = content:match("\n%s*r2h%-token%s*=?%s*([^\r\n#;]+)") or content:match("^%s*r2h%-token%s*=?%s*([^\r\n#;]+)")
		if t_match then token = t_match:match("^%s*(.-)%s*$") end

		local path_match = content:match("\n%s*" .. conf_key .. "%s*=?%s*([^\r\n#;]+)") or content:match("^%s*" .. conf_key .. "%s*=?%s*([^\r\n#;]+)")
		if path_match then page_path = path_match:match("^%s*(.-)%s*$") end

		local pref_match = content:match("\n%s*app%-path%-prefix%s*=?%s*([^\r\n#;]+)") or content:match("^%s*app%-path%-prefix%s*=?%s*([^\r\n#;]+)")
		if pref_match then app_prefix = pref_match:match("^%s*(.-)%s*$") end
	else
		local listen_val = uci:get("rtp2httpd", section_id, "listen")
		if type(listen_val) == "table" then
			for _, item in ipairs(listen_val) do
				local s_item = tostring(item or ""):match("^%s*(.-)%s*$")
				local p = s_item:match("^%d+$") or s_item:match(":(%d+)$")
				if p then
					port = p
					break
				end
			end
		elseif type(listen_val) == "string" then
			local s_item = listen_val:match("^%s*(.-)%s*$")
			local p = s_item:match("^%d+$") or s_item:match(":(%d+)$")
			if p then port = p end
		end

		token = uci:get("rtp2httpd", section_id, "r2h_token")
		hostname = uci:get("rtp2httpd", section_id, "hostname")
		page_path = uci:get("rtp2httpd", section_id, uci_path_key)
		if not page_path or page_path == "" then
			page_path = default_path
		end
		app_prefix = uci:get("rtp2httpd", section_id, "app_path_prefix") or ""
	end

	if page_path:sub(1, 1) ~= "/" then
		page_path = "/" .. page_path
	end

	app_prefix = tostring(app_prefix or ""):gsub("^/+", ""):gsub("/+$", "")
	if app_prefix ~= "" then
		app_prefix = "/" .. app_prefix
	end

	local host_ip = http.getenv("SERVER_NAME") or "192.168.1.1"
	if hostname and hostname ~= "" then
		if hostname:match("^https?://") then
			local url = hostname:gsub("/+$", "") .. app_prefix .. page_path
			if token and token ~= "" then
				url = url .. "?r2h-token=" .. http.urlencode(token)
			end
			return url
		end
		host_ip = hostname
	end

	if host_ip:find(":") and host_ip:sub(1, 1) ~= "[" then
		host_ip = "[" .. host_ip .. "]"
	end

	local url = "http://" .. host_ip .. ":" .. port .. app_prefix .. page_path
	if token and token ~= "" then
		url = url .. "?r2h-token=" .. http.urlencode(token)
	end
	return url
end

m = Map(
	"rtp2httpd",
	translate("rtp2httpd"),
	translate("rtp2httpd converts RTP/UDP/RTSP media into http stream. Here you can configure the settings.")
)

s = m:section(TypedSection, "rtp2httpd")
s.anonymous = true
s.addremove = true

-- 4 个标签页
s:tab("basic", translate("Basic Settings"))
s:tab("network", translate("Network & Performance"))
s:tab("player", translate("Player & M3U"))
s:tab("advanced", translate("Monitoring & Advanced"))

-- ===== TAB 1: Basic Settings =====
o = s:taboption("basic", Flag, "disabled", translate("Enabled"))
o.enabled = "0"
o.disabled = "1"
o.default = o.enabled
o.rmempty = false

o = s:taboption(
	"basic",
	Flag,
	"respawn",
	translate("Respawn"),
	translate("Auto restart after crash")
)
o.default = "1"

o = s:taboption(
	"basic",
	Flag,
	"use_config_file",
	translate("Use Config File"),
	translate("Use config file instead of individual options")
)
o.default = "0"

o = s:taboption(
	"basic",
	TextValue,
	"_config_file_content",
	translate("Config File Content"),
	translate("Edit the content of /etc/rtp2httpd.conf")
)
o.rows = 15
o.wrap = "off"
o:depends("use_config_file", "1")
function o.cfgvalue()
	return fs.readfile("/etc/rtp2httpd.conf") or ""
end
function o.write(self, section, value)
	if value then
		fs.writefile("/etc/rtp2httpd.conf", value:gsub("\r\n", "\n"))
		uci:set("rtp2httpd", section, "config_update_time", tostring(os.time()))
		uci:save("rtp2httpd")
	end
end

o = s:taboption(
	"basic",
	DynamicList,
	"listen",
	translate("Listen Addresses"),
	translate("HTTP listen addresses. Use a bare port for all addresses (e.g., 5140), address:port for IPv4/hostnames, [IPv6]:port, or an absolute Unix socket path.")
)
o.placeholder = "5140"
o.rmempty = true
function o.validate(self, value)
	if value == nil then
		return nil
	end
	if type(value) == "table" then
		local cleaned = {}
		for _, item in ipairs(value) do
			if tostring(item or ""):match("%S") then
				local ok_val, err_msg = validate_listen_addr(item)
				if not ok_val then
					return nil, err_msg
				end
				table.insert(cleaned, ok_val)
			end
		end
		return cleaned
	end
	if tostring(value):match("^%s*$") then
		return nil
	end
	return validate_listen_addr(value)
end

o = s:taboption("basic", ListValue, "verbose", translate("Logging level"))
o:value("0", "Fatal")
o:value("1", "Error")
o:value("2", "Warn")
o:value("3", "Info")
o:value("4", "Debug")
o.default = "1"

-- ===== TAB 2: Network & Performance =====
o = s:taboption(
	"network",
	Flag,
	"advanced_interface_settings",
	translate("Advanced Interface Settings"),
	translate("Configure separate interfaces for multicast, FCC and RTSP")
)
o.default = "0"

o = s:taboption(
	"network",
	Value,
	"upstream_interface",
	translate("Upstream Interface"),
	translate("Default interface for all upstream traffic (multicast, FCC and RTSP). Leave empty to use routing table.")
)

o = s:taboption(
	"network",
	Value,
	"upstream_interface_multicast",
	translate("Upstream Multicast Interface"),
	translate("Interface to use for multicast (RTP/UDP) upstream media stream (default: use routing table)")
)

o = s:taboption(
	"network",
	Value,
	"upstream_interface_fcc",
	translate("Upstream FCC Interface"),
	translate("Interface to use for FCC unicast upstream media stream (default: use routing table)")
)

o = s:taboption(
	"network",
	Value,
	"upstream_interface_rtsp",
	translate("Upstream RTSP Interface"),
	translate("Interface to use for RTSP unicast upstream media stream (default: use routing table)")
)

o = s:taboption(
	"network",
	Value,
	"upstream_interface_http",
	translate("Upstream HTTP Proxy Interface"),
	translate("Interface to use for HTTP proxy upstream requests (default: use routing table)")
)

o = s:taboption("network", Value, "maxclients", translate("Max clients allowed"))
o.datatype = "range(1, 5000)"
o.placeholder = "5"

o = s:taboption(
	"network",
	Value,
	"workers",
	translate("Workers"),
	translate("Number of worker processes. Set to 1 for resource-constrained devices, or CPU cores for best performance.")
)
o.datatype = "range(1, 64)"
o.placeholder = "1"

o = s:taboption(
	"network",
	Value,
	"buffer_pool_max_size",
	translate("Buffer Pool Max Size"),
	translate("Maximum number of buffers in buffer pool. Each buffer is 1536 bytes. Default is 16384 (~24MB). Increase to improve throughput for multi-client concurrency.")
)
o.datatype = "range(1024, 1048576)"
o.placeholder = "16384"

o = s:taboption(
	"network",
	Value,
	"udp_rcvbuf_size",
	translate("UDP Receive Buffer Size"),
	translate("UDP socket receive buffer size in bytes. Applies to multicast, FCC, and RTSP sockets. Default is 524288 (512KB). For 4K IPTV streams at ~30 Mbps, 512KB provides ~140ms of buffering. Increase to reduce packet loss. Note: actual size may be limited by kernel parameter net.core.rmem_max.")
)
o.datatype = "range(65536, 16777216)"
o.placeholder = "524288"

o = s:taboption(
	"network",
	Value,
	"mcast_rejoin_interval",
	translate("Multicast Rejoin Interval"),
	translate("Periodic multicast rejoin interval in seconds (0=disabled, default 0). Enable this (e.g., 30-120 seconds) if your network switches timeout multicast memberships due to missing IGMP Query messages. Only use when experiencing multicast stream interruptions.")
)
o.datatype = "range(0, 86400)"
o.placeholder = "0"

o = s:taboption(
	"network",
	Value,
	"fcc_listen_port_range",
	translate("FCC Listen Port Range"),
	translate("Local UDP port range for FCC client sockets (format: start-end, e.g., 40000-40100). Leave empty to use random ports.")
)
o.placeholder = "begin-end"

o = s:taboption(
	"network",
	Value,
	"rtsp_stun_server",
	translate("RTSP STUN Server"),
	translate("When RTSP server only supports UDP transport and client is behind NAT, try using STUN for NAT traversal (may not always succeed). Format: host:port or host (default port 3478). Example: stun.miwifi.com")
)
o.placeholder = "stun.miwifi.com"

-- ===== TAB 3: Player & M3U =====
o = s:taboption("player", DummyValue, "_m3u_warning", translate("M3U Notice"))
o.rawhtml = true
function o.cfgvalue(self, section)
	local val = tostring(self.map:get(section, "external_m3u") or "")
	val = val:match("^%s*(.-)%s*$")
	if val == "" then
		return '<div style="padding:10px 14px;border-left:4px solid #d97706;background:#fffbeb;color:#92400e;border-radius:3px;">'
			.. escape_attr(translate("Warning: External M3U is not configured. Player playlist features may be empty until External M3U is set."))
			.. '</div>'
	end
	return '<span style="color:#15803d;">'
		.. escape_attr(translate("External M3U is configured."))
		.. '</span>'
end

o = s:taboption(
	"player",
	Value,
	"external_m3u",
	translate("External M3U"),
	translate("Fetch M3U playlist from a URL (file://, http://, https:// supported). Example: https://example.com/playlist.m3u or file:///path/to/playlist.m3u")
)
o.placeholder = "file:///www/iptv/iptv.m3u"

o = s:taboption(
	"player",
	Value,
	"external_m3u_update_interval",
	translate("External M3U Update Interval"),
	translate("External M3U automatic update interval in seconds (default: 7200 = 2 hours). Set to 0 to disable automatic updates.")
)
o.datatype = "uinteger"
o.placeholder = "7200"

o = s:taboption(
	"player",
	Value,
	"player_page_path",
	translate("Player Page Path"),
	translate("URL path for the player page (default: /player)")
)
o.placeholder = "/player"

o = s:taboption("player", DummyValue, "_player_page_link", translate("Player Page"))
o.rawhtml = true
function o.cfgvalue(self, section)
	local url = build_target_url(section, "player")
	return string.format(
		'<a class="btn cbi-button cbi-button-apply" href="%s" target="_blank" rel="noopener noreferrer">%s</a>',
		escape_attr(url),
		translate("Open Player Page")
	)
end

o = s:taboption(
	"player",
	Button,
	"_reload_rtp2httpd",
	translate("重载播放列表 / 重启服务"),
	translate("重新加载外部 M3U 播放列表并立即重启 rtp2httpd 服务")
)
o.inputtitle = translate("立即重载")
o.inputstyle = "apply"
function o.write(self, section)
	sys.call("/etc/init.d/rtp2httpd restart >/dev/null 2>&1 &")
end
-- ===== TAB 4: Monitoring & Advanced =====
o = s:taboption("advanced", DummyValue, "_status_dashboard_link", translate("Status Dashboard"))
o.rawhtml = true
function o.cfgvalue(self, section)
	local url = build_target_url(section, "status")
	return string.format(
		'<a class="btn cbi-button cbi-button-apply" href="%s" target="_blank" rel="noopener noreferrer">%s</a>',
		escape_attr(url),
		translate("Open Status Dashboard")
	)
end

o = s:taboption(
	"advanced",
	Value,
	"status_page_path",
	translate("Status Page Path"),
	translate("URL path for the status page (default: /status)")
)
o.placeholder = "/status"

o = s:taboption(
	"advanced",
	Value,
	"app_path_prefix",
	translate("App Path Prefix"),
	translate("Public mount path prefix for all rtp2httpd HTTP resources, for example /app/rtp2httpd.")
)
o.placeholder = "/app/rtp2httpd"

o = s:taboption(
	"advanced",
	Flag,
	"use_relative_path_in_m3u",
	translate("Use Relative Paths in M3U"),
	translate("When enabled, generated and rewritten M3U playlists omit the http://host prefix and use root-relative paths.")
)
o.default = "0"

o = s:taboption(
	"advanced",
	Value,
	"hostname",
	translate("Hostname"),
	translate("When configured, HTTP Host header will be checked and must match this value to allow access.")
)

o = s:taboption(
	"advanced",
	Value,
	"r2h_token",
	translate("R2H Token"),
	translate("If set, all HTTP requests must include r2h-token query parameter with matching value (e.g., http://server:port/rtp/ip:port?fcc=ip:port&r2h-token=your-token)")
)

o = s:taboption(
	"advanced",
	Value,
	"cors_allow_origin",
	translate("CORS Allow Origin"),
	translate("Set Access-Control-Allow-Origin header to enable CORS. Use * to allow all origins, or specify a domain (e.g., https://example.com). Leave empty to disable CORS.")
)

o = s:taboption(
	"advanced",
	Flag,
	"xff",
	translate("X-Forwarded-For"),
	translate("When enabled, uses HTTP X-Forwarded-For header as client address for status page display. Also accepts X-Forwarded-Host / X-Forwarded-Proto headers as the base URL for M3U playlist conversion. Only enable when running behind a reverse proxy.")
)
o.default = "0"

o = s:taboption(
	"advanced",
	Value,
	"access_log",
	translate("Access Log Path"),
	translate("Write one access log line for each media request. Leave empty to disable access logging.")
)
o.placeholder = "/tmp/rtp2httpd-access.log"

o = s:taboption(
	"advanced",
	Value,
	"log_format",
	translate("Access Log Format"),
	translate("Nginx-style access log format. Empty uses the default format. Supported variables include $client_addr, $time_iso8601, $service_url, $service_type and $upstream_url.")
)
o.placeholder = '$client_addr [$time_iso8601] "$service_url" $service_type "$upstream_url"'

o = s:taboption(
	"advanced",
	Value,
	"http_proxy_user_agent",
	translate("HTTP Proxy User-Agent"),
	translate("Override the User-Agent header sent to upstream HTTP proxy requests. Leave empty to forward the client User-Agent as-is.")
)

o = s:taboption(
	"advanced",
	Value,
	"rtsp_user_agent",
	translate("RTSP User-Agent"),
	translate("User-Agent header used for upstream RTSP requests. Leave empty to use the default rtp2httpd/{version}.")
)

o = s:taboption(
	"advanced",
	Flag,
	"video_snapshot",
	translate("Video Snapshot"),
	translate("Enable video snapshot feature. When enabled, clients can request snapshots with snapshot=1 query parameter")
)
o.default = "0"

o = s:taboption(
	"advanced",
	Value,
	"ffmpeg_args",
	translate("FFmpeg Arguments"),
	translate("Additional FFmpeg arguments for snapshot generation. Common options: -hwaccel none, -hwaccel auto, -hwaccel vaapi (for Intel GPU)")
)
o.placeholder = "-hwaccel none"

function m.on_after_save(self)
	sys.call("/etc/init.d/rtp2httpd restart >/dev/null 2>&1 &")
end

return m
