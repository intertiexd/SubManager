import Foundation

enum SSHError: LocalizedError {
    case invalidAddress
    case commandFailed(String)
    case decodeFailed(String)

    var errorDescription: String? {
        switch self {
        case .invalidAddress:
            return "Please enter a valid server address (e.g. my-vps or root@203.0.113.10)."
        case .commandFailed(let msg):
            return msg.isEmpty ? "SSH command failed." : msg
        case .decodeFailed(let msg):
            return "Failed to parse server response: \(msg)"
        }
    }
}

struct SSHConnectionParams {
    var address: String
    var authMode: AuthMode
    var keyPath: String
    var password: String
}

final class SSHService: Sendable {
    static let shared = SSHService()

    // Parse "my-vps", "203.0.113.10", "root@203.0.113.10", "root@203.0.113.10:2222"
    private func buildSSHArgs(params: SSHConnectionParams) throws -> (args: [String], tempAskpass: URL?) {
        let trimmed = params.address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { throw SSHError.invalidAddress }

        var hostTarget = trimmed
        var port: String? = nil

        // Extract optional :port (ignore IPv6 brackets for now)
        if let colonIdx = trimmed.lastIndex(of: ":"), !trimmed.contains("]") {
            let possiblePort = String(trimmed[trimmed.index(after: colonIdx)...])
            if Int(possiblePort) != nil {
                port = possiblePort
                hostTarget = String(trimmed[..<colonIdx])
            }
        }

        // If raw IP/domain with no '@' and not a simple alias (contains '.'), default to root@
        if !hostTarget.contains("@") && hostTarget.contains(".") {
            hostTarget = "root@\(hostTarget)"
        }

        var args: [String] = [
            "-o", "ConnectTimeout=10",
            "-o", "StrictHostKeyChecking=accept-new",
            "-o", "ServerAliveInterval=10"
        ]

        if let p = port {
            args += ["-p", p]
        }

        var tempAskpass: URL? = nil

        switch params.authMode {
        case .sshKey:
            args += ["-o", "BatchMode=yes"]
            let expanded = (params.keyPath as NSString).expandingTildeInPath
            if !expanded.isEmpty && FileManager.default.fileExists(atPath: expanded) {
                args += ["-i", expanded, "-o", "IdentitiesOnly=yes"]
            }
        case .password:
            args += ["-o", "PubkeyAuthentication=no", "-o", "PreferredAuthentications=password,keyboard-interactive"]
            let tmp = FileManager.default.temporaryDirectory
                .appendingPathComponent("submgr_askpass_\(UUID().uuidString).sh")
            let escaped = params.password.replacingOccurrences(of: "'", with: "'\\''")
            let script = "#!/bin/sh\nprintf '%s\\n' '\(escaped)'\n"
            try script.write(to: tmp, atomically: true, encoding: .utf8)
            try FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: tmp.path)
            tempAskpass = tmp
        }

        args.append(hostTarget)
        return (args, tempAskpass)
    }

    private func runSSH(params: SSHConnectionParams, remoteCommand: String, stdinData: Data? = nil) async throws -> String {
        let (baseArgs, askpassURL) = try buildSSHArgs(params: params)

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                defer {
                    if let url = askpassURL {
                        try? FileManager.default.removeItem(at: url)
                    }
                }

                let proc = Process()
                proc.executableURL = URL(fileURLWithPath: "/usr/bin/ssh")
                proc.arguments = baseArgs + [remoteCommand]

                var env = ProcessInfo.processInfo.environment
                if let url = askpassURL {
                    env["SSH_ASKPASS"] = url.path
                    env["SSH_ASKPASS_REQUIRE"] = "force"
                    env["DISPLAY"] = ":0"
                }
                proc.environment = env

                let outPipe = Pipe()
                let errPipe = Pipe()
                proc.standardOutput = outPipe
                proc.standardError = errPipe

                if let data = stdinData {
                    let inPipe = Pipe()
                    proc.standardInput = inPipe
                    do {
                        try proc.run()
                        inPipe.fileHandleForWriting.write(data)
                        inPipe.fileHandleForWriting.closeFile()
                    } catch {
                        continuation.resume(throwing: SSHError.commandFailed(error.localizedDescription))
                        return
                    }
                } else {
                    do {
                        try proc.run()
                    } catch {
                        continuation.resume(throwing: SSHError.commandFailed(error.localizedDescription))
                        return
                    }
                }

                let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
                let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                proc.waitUntilExit()

                let stdout = String(data: outData, encoding: .utf8) ?? ""
                let stderr = String(data: errData, encoding: .utf8) ?? ""

                if proc.terminationStatus != 0 {
                    let cleanErr = stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    continuation.resume(throwing: SSHError.commandFailed(cleanErr.isEmpty ? "SSH exited with code \(proc.terminationStatus)" : cleanErr))
                } else {
                    continuation.resume(returning: stdout)
                }
            }
        }
    }

    func fetchServerAndNodes(params: SSHConnectionParams, resolver: DNSResolver) async throws -> RemoteFetchPayload {
        let pyScript = """
import json, os, re, glob, base64, socket, struct, subprocess, urllib.request, urllib.parse

def dns_ptr(ip, dns_server):
    try:
        parts = ip.strip().split(".")
        if len(parts) != 4:
            return "(IPv6 PTR unsupported)"
        qname = ".".join(reversed(parts)) + ".in-addr.arpa"
        tid = 0x1234
        header = struct.pack(">HHHHHH", tid, 0x0100, 1, 0, 0, 0)
        q = b"".join(bytes([len(p)]) + p.encode() for p in qname.split(".")) + b"\\x00"
        question = q + struct.pack(">HH", 12, 1)  # PTR, IN
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.settimeout(3)
        sock.sendto(header + question, (dns_server, 53))
        data, _ = sock.recvfrom(1024)
        sock.close()
        ancount = struct.unpack(">H", data[6:8])[0]
        if ancount == 0:
            return "(no PTR record)"
        def read_name(buf, offset):
            labels = []
            jumped = False
            orig = offset
            for _ in range(30):
                length = buf[offset]
                if length == 0:
                    offset += 1
                    break
                if (length & 0xC0) == 0xC0:
                    ptr = struct.unpack(">H", buf[offset:offset+2])[0] & 0x3FFF
                    if not jumped:
                        orig = offset + 2
                        jumped = True
                    offset = ptr
                else:
                    offset += 1
                    labels.append(buf[offset:offset+length].decode(errors="ignore"))
                    offset += length
            return ".".join(labels), (orig if jumped else offset)
        off = 12
        _, off = read_name(data, off)
        off += 4  # qtype, qclass
        for _ in range(ancount):
            _, off = read_name(data, off)
            rtype, rclass, ttl, rdlen = struct.unpack(">HHIH", data[off:off+10])
            off += 10
            if rtype == 12:
                name, _ = read_name(data, off)
                return name
            off += rdlen
        return "(no PTR record)"
    except Exception as e:
        return f"(lookup failed: {e})"

def ip_lookup(ip):
    info = {"ip": ip, "isp": "Unknown", "ipType": "Unknown", "location": "Unknown"}
    if not ip:
        return info
    try:
        url = f"http://ip-api.com/json/{ip}?fields=status,country,regionName,city,isp,org,as,hosting,proxy,mobile"
        req = urllib.request.Request(url, headers={"User-Agent": "SubManager/1.0"})
        d = json.loads(urllib.request.urlopen(req, timeout=5).read().decode())
        if d.get("status") == "success":
            asn = d.get("as", "")
            isp = d.get("isp") or d.get("org") or "Unknown"
            info["isp"] = f"{isp} ({asn.split()[0]})" if asn else isp
            if d.get("hosting"):
                info["ipType"] = "Hosting / IDC"
            elif d.get("mobile"):
                info["ipType"] = "Mobile / Cellular"
            elif d.get("proxy"):
                info["ipType"] = "ISP / Proxy"
            else:
                info["ipType"] = "Residential / ISP"
            loc_parts = [x for x in [d.get("city"), d.get("regionName"), d.get("country")] if x]
            # Deduplicate consecutive identical names (e.g. Tokyo, Tokyo, Japan)
            dedup = []
            for p in loc_parts:
                if not dedup or dedup[-1] != p:
                    dedup.append(p)
            info["location"] = ", ".join(dedup) if dedup else "Unknown"
    except Exception:
        pass
    return info

# 1. Server public IP
server_ip = ""
try:
    server_ip = urllib.request.urlopen("https://api.ipify.org", timeout=4).read().decode().strip()
except Exception:
    try:
        out = subprocess.check_output(["hostname", "-I"], text=True).strip().split()
        if out:
            server_ip = out[0]
    except Exception:
        pass

srv_meta = ip_lookup(server_ip)
srv_ptr = dns_ptr(server_ip, "\(resolver.rawValue)") if server_ip else ""

# 2. Sub file & quota from sub-server.py / vnstat
sub_file = ""
total_gib = 800.0
up_gib = 0.0
down_gib = 0.0

if os.path.exists("/usr/local/bin/sub-server.py"):
    txt = open("/usr/local/bin/sub-server.py", "r", errors="ignore").read()
    m = re.search(r'SUB_FILE\\s*=\\s*["\\']([^"\\']+)["\\']', txt)
    if m:
        sub_file = m.group(1)
    m_tot = re.search(r'TOTAL_BYTES\\s*=\\s*([0-9\\s\\*]+)', txt)
    if m_tot:
        try:
            total_gib = float(eval(m_tot.group(1))) / (1024**3)
        except Exception:
            pass

if not sub_file:
    cands = sorted(glob.glob("/var/www/sub/*.txt"))
    if cands:
        sub_file = cands[0]

# Query local sub-server.py Subscription-Userinfo header first (most accurate, includes any offset)
got_quota = False
if sub_file:
    try:
        fname = os.path.basename(sub_file)
        req = urllib.request.Request(f"http://127.0.0.1:18443/sub/{fname}", method="HEAD")
        with urllib.request.urlopen(req, timeout=3) as resp:
            ui = resp.headers.get("Subscription-Userinfo", "")
            mu = re.search(r'upload=(\\d+)', ui)
            md = re.search(r'download=(\\d+)', ui)
            mt = re.search(r'total=(\\d+)', ui)
            if mu and md:
                up_gib = int(mu.group(1)) / (1024**3)
                down_gib = int(md.group(1)) / (1024**3)
                if mt:
                    total_gib = int(mt.group(1)) / (1024**3)
                got_quota = True
    except Exception:
        pass

if not got_quota:
    try:
        vj = json.loads(subprocess.check_output(["vnstat", "--json"], text=True, stderr=subprocess.DEVNULL))
        ifaces = vj.get("interfaces", [])
        if ifaces:
            months = ifaces[0].get("traffic", {}).get("month", [])
            if months:
                cur = months[-1]
                up_gib = cur.get("tx", 0) / (1024**3)
                down_gib = cur.get("rx", 0) / (1024**3)
    except Exception:
        pass

# 3. Parse Xray config to map user/email -> outbound target host
tag_to_target = {}
uuid_to_tag = {}
xray_path = "/usr/local/etc/xray/config.json"
if os.path.exists(xray_path):
    try:
        xc = json.load(open(xray_path))
        outbound_host = {}
        for ob in xc.get("outbounds", []):
            tag = ob.get("tag", "")
            servers = ob.get("settings", {}).get("servers", [])
            if servers and "address" in servers[0]:
                outbound_host[tag] = servers[0]["address"]
        for ib in xc.get("inbounds", []):
            for cl in ib.get("settings", {}).get("clients", []):
                if "id" in cl and "email" in cl:
                    uuid_to_tag[cl["id"]] = cl["email"]
        for rule in xc.get("routing", {}).get("rules", []):
            ob_tag = rule.get("outboundTag", "")
            if ob_tag in outbound_host:
                for u in rule.get("user", []):
                    tag_to_target[u] = outbound_host[ob_tag]
                for itag in rule.get("inboundTag", []):
                    for suffix in [itag.replace("hy2-socks-", "")]:
                        if suffix != itag:
                            tag_to_target[suffix] = outbound_host[ob_tag]
    except Exception:
        pass

# 4. Parse subscription file
entries = []
if sub_file and os.path.exists(sub_file):
    raw_bytes = open(sub_file, "rb").read().strip()
    try:
        decoded = base64.b64decode(raw_bytes).decode("utf-8")
    except Exception:
        decoded = raw_bytes.decode("utf-8", errors="ignore")
    for idx, line in enumerate(decoded.splitlines()):
        line = line.strip()
        if not line or "#" not in line:
            continue
        base_uri, frag = line.split("#", 1)
        name = urllib.parse.unquote(frag)
        proto = "hysteria2" if base_uri.startswith("hysteria2://") else ("vless" if base_uri.startswith("vless://") else "other")
        tag = "unknown"
        if proto == "hysteria2":
            m = re.match(r'^hysteria2://([^:@/]+)', base_uri)
            if m:
                tag = m.group(1)
        elif proto == "vless":
            m = re.match(r'^vless://([^@/]+)@', base_uri)
            if m:
                tag = uuid_to_tag.get(m.group(1), m.group(1)[:8])
        entries.append({
            "id": idx,
            "proto": proto,
            "tag": tag,
            "baseURI": base_uri,
            "displayName": name
        })

# 5. Group entries into one card per target IP address
groups = []
group_map = {}
resolved_cache = {}
meta_cache = {}

for e in entries:
    tag = e["tag"]
    target_host = tag_to_target.get(tag, server_ip)
    if target_host not in resolved_cache:
        try:
            resolved_cache[target_host] = socket.gethostbyname(target_host)
        except Exception:
            resolved_cache[target_host] = target_host
    resolved_ip = resolved_cache[target_host]
    gkey = resolved_ip or tag
    if gkey not in group_map:
        if resolved_ip not in meta_cache:
            meta_cache[resolved_ip] = ip_lookup(resolved_ip)
        m = meta_cache[resolved_ip]
        node_obj = {
            "id": gkey,
            "index": len(groups) + 1,
            "targetHost": target_host,
            "ip": resolved_ip,
            "isp": m["isp"],
            "ipType": m["ipType"],
            "location": m["location"],
            "hasHysteria2": False,
            "hasVless": False,
            "entries": []
        }
        group_map[gkey] = node_obj
        groups.append(node_obj)
    g = group_map[gkey]
    if e["proto"] == "hysteria2":
        g["hasHysteria2"] = True
    elif e["proto"] == "vless":
        g["hasVless"] = True
    g["entries"].append(e)

payload = {
    "server": {
        "ip": server_ip,
        "isp": srv_meta["isp"],
        "ipType": srv_meta["ipType"],
        "location": srv_meta["location"],
        "ptr": srv_ptr,
        "vnstatUpGiB": round(up_gib, 2),
        "vnstatDownGiB": round(down_gib, 2),
        "vnstatTotalGiB": round(total_gib, 2),
        "subFilePath": sub_file
    },
    "nodes": groups,
    "totalLines": len(entries)
}
print(json.dumps(payload, ensure_ascii=False))
"""
        let output = try await runSSH(params: params, remoteCommand: "python3 -", stdinData: Data(pyScript.utf8))
        guard let data = output.data(using: .utf8) else {
            throw SSHError.decodeFailed("Empty output")
        }
        do {
            return try JSONDecoder().decode(RemoteFetchPayload.self, from: data)
        } catch {
            throw SSHError.decodeFailed("\(error.localizedDescription)\nRaw: \(output.prefix(300))")
        }
    }

    func lookupPTR(params: SSHConnectionParams, ip: String, resolver: DNSResolver) async throws -> String {
        let pyScript = """
import socket, struct
ip = \(String(reflecting: ip))
dns_server = \(String(reflecting: resolver.rawValue))
try:
    parts = ip.strip().split(".")
    if len(parts) != 4:
        print("(IPv6 PTR unsupported)")
    else:
        qname = ".".join(reversed(parts)) + ".in-addr.arpa"
        header = struct.pack(">HHHHHH", 0x1235, 0x0100, 1, 0, 0, 0)
        q = b"".join(bytes([len(p)]) + p.encode() for p in qname.split(".")) + b"\\x00"
        sock = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
        sock.settimeout(3)
        sock.sendto(header + q + struct.pack(">HH", 12, 1), (dns_server, 53))
        data, _ = sock.recvfrom(1024)
        sock.close()
        ancount = struct.unpack(">H", data[6:8])[0]
        if ancount == 0:
            print("(no PTR record)")
        else:
            def read_name(buf, offset):
                labels, jumped, orig = [], False, offset
                for _ in range(30):
                    length = buf[offset]
                    if length == 0:
                        offset += 1; break
                    if (length & 0xC0) == 0xC0:
                        ptr = struct.unpack(">H", buf[offset:offset+2])[0] & 0x3FFF
                        if not jumped:
                            orig = offset + 2; jumped = True
                        offset = ptr
                    else:
                        offset += 1
                        labels.append(buf[offset:offset+length].decode(errors="ignore"))
                        offset += length
                return ".".join(labels), (orig if jumped else offset)
            off = 12
            _, off = read_name(data, off)
            off += 4
            found = "(no PTR record)"
            for _ in range(ancount):
                _, off = read_name(data, off)
                rtype, _, _, rdlen = struct.unpack(">HHIH", data[off:off+10])
                off += 10
                if rtype == 12:
                    found, _ = read_name(data, off)
                    break
                off += rdlen
            print(found)
except Exception as e:
    print(f"(lookup failed: {e})")
"""
        let out = try await runSSH(params: params, remoteCommand: "python3 -", stdinData: Data(pyScript.utf8))
        return out.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func applySubscription(params: SSHConnectionParams, subFilePath: String, nodes: [TargetNode]) async throws {
        guard !subFilePath.isEmpty else {
            throw SSHError.commandFailed("No subscription file path detected on server.")
        }

        // Flatten all entries back into their original line order
        let allEntries = nodes.flatMap { $0.entries }.sorted { $0.id < $1.id }
        let lines: [String] = allEntries.map { entry in
            let encodedName = entry.displayName.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed)?
                .replacingOccurrences(of: "#", with: "%23") ?? entry.displayName
            return "\(entry.baseURI)#\(encodedName)"
        }
        let plainText = lines.joined(separator: "\n") + "\n"
        let b64 = Data(plainText.utf8).base64EncodedString() + "\n"

        let pyApply = """
import os, shutil, base64

target = \(String(reflecting: subFilePath))
payload = \(String(reflecting: b64))

# Sanity check base64 decodes cleanly
decoded = base64.b64decode(payload.strip()).decode("utf-8")
assert len(decoded.strip().splitlines()) > 0, "Empty subscription"

if os.path.exists(target):
    shutil.copy2(target, target + ".bak")

tmp = target + ".tmp"
with open(tmp, "w", encoding="utf-8") as f:
    f.write(payload)
os.replace(tmp, target)
print("OK")
"""
        let out = try await runSSH(params: params, remoteCommand: "python3 -", stdinData: Data(pyApply.utf8))
        if !out.contains("OK") {
            throw SSHError.commandFailed("Unexpected server response: \(out)")
        }
    }
}
