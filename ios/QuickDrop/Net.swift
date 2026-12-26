import Foundation
import Network

// MARK: - 通用小工具

enum QD {

    static func safeName(_ raw: String) -> String {
        var s = raw
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "\\", with: "_")
            .replacingOccurrences(of: ":", with: "_")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if s.isEmpty { s = "未命名文件" }
        if s.count > 120 { s = String(s.prefix(120)) }
        return s
    }

    static func uniqueName(_ name: String, in dir: URL) -> String {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dir.appendingPathComponent(name).path) { return name }
        let url = URL(fileURLWithPath: name)
        let base = url.deletingPathExtension().lastPathComponent
        let ext = url.pathExtension
        for i in 1..<10000 {
            let candidate = ext.isEmpty ? "\(base)(\(i))" : "\(base)(\(i)).\(ext)"
            if !fm.fileExists(atPath: dir.appendingPathComponent(candidate).path) { return candidate }
        }
        let stamp = Int(Date().timeIntervalSince1970)
        return ext.isEmpty ? "\(base)-\(stamp)" : "\(base)-\(stamp).\(ext)"
    }

    static func sizeText(_ bytes: Int64) -> String {
        if bytes < 1024 { return "\(bytes) B" }
        if bytes < 1024 * 1024 { return String(format: "%.1f KB", Double(bytes) / 1024.0) }
        if bytes < 1024 * 1024 * 1024 { return String(format: "%.1f MB", Double(bytes) / 1048576.0) }
        return String(format: "%.2f GB", Double(bytes) / 1073741824.0)
    }

    static func timeText(_ date: Date) -> String {
        let f = DateFormatter()
        f.dateFormat = "MM-dd HH:mm"
        return f.string(from: date)
    }

    static func jsonEscape(_ s: String) -> String {
        var out = ""
        for ch in s {
            if ch == "\"" || ch == "\\" {
                out.append("\\")
                out.append(ch)
            } else if ch.asciiValue != nil && ch.asciiValue! < 0x20 {
                out.append(" ")
            } else {
                out.append(ch)
            }
        }
        return out
    }

    static func urlEncode(_ s: String) -> String {
        return s.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? s
    }

    /// 从 NetService 解析出来的地址里挑第一个能用的 IPv4
    static func firstIPv4(_ addresses: [Data]?) -> String? {
        guard let addresses = addresses else { return nil }
        for data in addresses {
            let ip = data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) -> String? in
                guard let base = raw.baseAddress else { return nil }
                let sa = base.assumingMemoryBound(to: sockaddr.self)
                if sa.pointee.sa_family != UInt8(AF_INET) { return nil }
                let addr = base.assumingMemoryBound(to: sockaddr_in.self)
                var host = addr.pointee.sin_addr
                var buf = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &host, &buf, socklen_t(INET_ADDRSTRLEN)) != nil {
                    return String(cString: buf)
                }
                return nil
            }
            if let ip = ip, !ip.hasPrefix("127.") { return ip }
        }
        return nil
    }

    /// 取本机的 Wi-Fi 地址（en0 优先）
    static func localIPv4() -> String? {
        var candidates: [String] = []
        var ifaddr: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&ifaddr) == 0, let first = ifaddr else { return nil }
        defer { freeifaddrs(ifaddr) }
        var ptr = first
        while true {
            let flags = Int32(ptr.pointee.ifa_flags)
            if let sa = ptr.pointee.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                if (flags & IFF_UP) == IFF_UP && (flags & IFF_LOOPBACK) == 0 {
                    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                    if getnameinfo(sa, socklen_t(sa.pointee.sa_len),
                                   &host, socklen_t(host.count),
                                   nil, 0, NI_NUMERICHOST) == 0 {
                        let ip = String(cString: host)
                        if !ip.hasPrefix("127.") && !ip.hasPrefix("169.254.") {
                            let name = String(cString: ptr.pointee.ifa_name)
                            candidates.append((name == "en0" ? "0-" : "1-") + ip)
                        }
                    }
                }
            }
            guard let next = ptr.pointee.ifa_next else { break }
            ptr = next
        }
        candidates.sort()
        guard let best = candidates.first else { return nil }
        return String(best.dropFirst(2))
    }
}

// MARK: - 收文件的 HTTP 服务

final class TransferServer {

    static let port: UInt16 = 8964

    private var listener: NWListener?
    private let queue = DispatchQueue(label: "quickdrop.server")
    let storeDir: URL
    var deviceName: String
    var onReceive: ((String, Int64) -> Void)?
    var onLog: ((String) -> Void)?

    private(set) var isRunning = false

    init(storeDir: URL, deviceName: String) {
        self.storeDir = storeDir
        self.deviceName = deviceName
        if !FileManager.default.fileExists(atPath: storeDir.path) {
            try? FileManager.default.createDirectory(at: storeDir, withIntermediateDirectories: true)
        }
    }

    func start() {
        if isRunning { return }
        do {
            let params = NWParameters.tcp
            params.allowLocalEndpointReuse = true
            guard let port = NWEndpoint.Port(rawValue: TransferServer.port) else { return }
            let l = try NWListener(using: params, on: port)
            l.newConnectionHandler = { [weak self] connection in
                guard let self = self else { return }
                let handler = HTTPConn(connection: connection, server: self)
                handler.start()
            }
            l.stateUpdateHandler = { [weak self] state in
                guard let self = self else { return }
                switch state {
                case .ready:
                    self.isRunning = true
                case .failed(let error):
                    self.isRunning = false
                    self.onLog?("接收服务挂了：\(error.localizedDescription)")
                default:
                    break
                }
            }
            l.start(queue: queue)
            listener = l
        } catch {
            onLog?("接收服务启动失败：\(error.localizedDescription)")
        }
    }

    func stop() {
        listener?.cancel()
        listener = nil
        isRunning = false
    }

    func fileList() -> [(name: String, size: Int64, date: Date)] {
        let fm = FileManager.default
        let items = (try? fm.contentsOfDirectory(at: storeDir,
                                                 includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
                                                 options: [.skipsHiddenFiles])) ?? []
        var result: [(String, Int64, Date)] = []
        for url in items {
            if url.pathExtension == "part" { continue }
            let values = try? url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let size = Int64(values?.fileSize ?? 0)
            let date = values?.contentModificationDate ?? Date()
            result.append((url.lastPathComponent, size, date))
        }
        result.sort { $0.2 > $1.2 }
        return result.map { (name: $0.0, size: $0.1, date: $0.2) }
    }

    var html: String {
        return """
        <!doctype html>
        <html lang="zh-CN"><head><meta charset="utf-8">
        <meta name="viewport" content="width=device-width,initial-scale=1">
        <title>快传 · 网页中转</title>
        <style>
        body{margin:0;padding:24px 18px 48px;font-family:-apple-system,"PingFang SC",sans-serif;background:#101014;color:#fff}
        h1{font-size:22px;margin:0 0 6px}p{color:#8c9099;font-size:13px;line-height:1.6}
        .drop{border:1.5px dashed #3a3f4a;border-radius:16px;padding:28px 18px;text-align:center;background:#1b1d23}
        .pick{display:inline-block;margin-top:14px;padding:11px 22px;background:#2f6fed;border-radius:999px;font-size:14px}
        input[type=file]{display:none}
        .item{display:flex;gap:10px;align-items:center;background:#1b1d23;border-radius:12px;padding:12px 14px;margin-bottom:8px;color:#fff;text-decoration:none}
        .item .name{flex:1;font-size:14px;word-break:break-all}.item .size{color:#8c9099;font-size:11px}
        #log{color:#8c9099;font-size:12px;margin-top:12px;min-height:18px}
        </style></head><body>
        <h1>快传 · 网页中转</h1>
        <p>这台 iPhone 开的小网页，同一 Wi-Fi 下的电脑或别的手机用浏览器打开就能传文件。</p>
        <div class="drop"><b>选文件上传</b><br>
        <span class="pick" id="pick">选择文件</span><div id="log"></div></div>
        <input type="file" id="file" multiple>
        <h2 style="font-size:15px;margin:26px 0 10px">这台手机上的文件</h2>
        <div id="list"></div>
        <script>
        var input=document.getElementById('file'),log=document.getElementById('log'),list=document.getElementById('list');
        document.getElementById('pick').onclick=function(){input.click()};
        function sizeText(n){if(n<1024)return n+' B';if(n<1048576)return (n/1024).toFixed(1)+' KB';if(n<1073741824)return (n/1048576).toFixed(1)+' MB';return (n/1073741824).toFixed(2)+' GB'}
        function load(){fetch('/files.json',{cache:'no-store'}).then(function(r){return r.json()}).then(function(a){
          if(!a.length){list.innerHTML='<p>还没有收到文件</p>';return}
          list.innerHTML='';a.forEach(function(f){var d=document.createElement('a');d.className='item';d.href='/download?name='+encodeURIComponent(f.name);
          d.innerHTML='<span class="name"></span><span class="size"></span>';d.querySelector('.name').textContent=f.name;d.querySelector('.size').textContent=sizeText(f.size);list.appendChild(d)})})}
        function upload(fs){var arr=Array.prototype.slice.call(fs),i=0;
          function next(){if(i>=arr.length){log.textContent='传完了';load();return}
            var f=arr[i];log.textContent='正在传 '+f.name;
            var x=new XMLHttpRequest();x.open('POST','/upload?name='+encodeURIComponent(f.name));
            x.onload=function(){i++;next()};x.onerror=function(){log.textContent='断了'};x.send(f)}
          next()}
        input.onchange=function(){upload(input.files);input.value=''};
        load();setInterval(load,4000);
        </script></body></html>
        """
    }
}

// MARK: - 单条连接

final class HTTPConn {

    private let connection: NWConnection
    private unowned let server: TransferServer

    private var buffer = Data()
    private var headerDone = false
    private var isUpload = false
    private var path = ""
    private var query: [String: String] = [:]
    private var remaining: Int64 = 0
    private var total: Int64 = 0
    private var handle: FileHandle?
    private var tempURL: URL?
    private var finalURL: URL?
    private var closed = false
    private var responded = false

    init(connection: NWConnection, server: TransferServer) {
        self.connection = connection
        self.server = server
    }

    func start() {
        connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .ready:
                self?.pump()
            case .failed, .cancelled:
                self?.finish()
            default:
                break
            }
        }
        connection.start(queue: DispatchQueue.global(qos: .utility))
    }

    private func pump() {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 262144) { [weak self] data, _, isComplete, error in
            guard let self = self else { return }
            if let data = data, !data.isEmpty {
                self.buffer.append(data)
                self.process()
            }
            if error != nil || isComplete {
                self.finish()
                return
            }
            if !self.closed && !self.responded {
                self.pump()
            }
        }
    }

    private func process() {
        if closed || responded { return }

        if !headerDone {
            guard let range = buffer.range(of: Data("\r\n\r\n".utf8)) else { return }
            let headData = buffer.subdata(in: 0..<range.lowerBound)
            buffer.removeSubrange(0..<range.upperBound)
            guard let headText = String(data: headData, encoding: .utf8) else {
                respondText(400, "请求看不懂", closeAfter: true)
                return
            }
            let lines = headText.components(separatedBy: "\r\n")
            guard let firstLine = lines.first else {
                respondText(400, "请求看不懂", closeAfter: true)
                return
            }
            let parts = firstLine.components(separatedBy: " ")
            guard parts.count >= 2 else {
                respondText(400, "请求看不懂", closeAfter: true)
                return
            }
            var target = parts[1]
            if let qIndex = target.firstIndex(of: "?") {
                let qs = String(target[target.index(after: qIndex)...])
                target = String(target[..<qIndex])
                query = HTTPConn.parseQuery(qs)
            }
            path = target

            var contentLength: Int64 = -1
            for line in lines.dropFirst() {
                let kv = line.components(separatedBy: ":")
                if kv.count >= 2 && kv[0].lowercased() == "content-length" {
                    contentLength = Int64(kv[1].trimmingCharacters(in: .whitespaces)) ?? -1
                }
            }

            headerDone = true

            if path == "/upload" {
                guard contentLength >= 0 else {
                    respondText(411, "需要长度", closeAfter: true)
                    return
                }
                isUpload = true
                remaining = contentLength
                let rawName = query["name"] ?? "未命名文件"
                let name = QD.uniqueName(QD.safeName(rawName), in: server.storeDir)
                let temp = server.storeDir.appendingPathComponent(name + ".part")
                let final = server.storeDir.appendingPathComponent(name)
                FileManager.default.createFile(atPath: temp.path, contents: nil)
                handle = try? FileHandle(forWritingTo: temp)
                tempURL = temp
                finalURL = final
                if remaining == 0 {
                    finishUpload()
                    return
                }
            } else {
                handleRequest()
                return
            }
        }

        if isUpload {
            if !buffer.isEmpty && remaining > 0 {
                let n = Int(min(Int64(buffer.count), remaining))
                let chunk = buffer.prefix(n)
                handle?.write(Data(chunk))
                buffer.removeSubrange(0..<n)
                remaining -= Int64(n)
                total += Int64(n)
            }
            if remaining <= 0 {
                finishUpload()
            }
        }
    }

    private func finishUpload() {
        guard !responded else { return }
        responded = true
        try? handle?.close()
        handle = nil
        var saved = "文件"
        if let temp = tempURL, let final = finalURL {
            try? FileManager.default.removeItem(at: final)
            do {
                try FileManager.default.moveItem(at: temp, to: final)
                saved = final.lastPathComponent
            } catch {
                saved = "文件保存失败"
            }
        }
        let body = "{\"ok\":true,\"name\":\"\(QD.jsonEscape(saved))\",\"size\":\(total)}"
        respond(raw: "HTTP/1.1 200 OK\r\nContent-Type: application/json; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n" + body, closeAfter: true)
        server.onReceive?(saved, total)
    }

    private func handleRequest() {
        if path == "/" || path == "/index.html" {
            respondText(200, server.html, contentType: "text/html; charset=utf-8", closeAfter: true)
        } else if path == "/ping" {
            let body = "{\"app\":\"quickdrop\",\"name\":\"\(QD.jsonEscape(server.deviceName))\",\"port\":\(TransferServer.port)}"
            respondText(200, body, contentType: "application/json; charset=utf-8", closeAfter: true)
        } else if path == "/files.json" {
            var items: [String] = []
            for f in server.fileList() {
                items.append("{\"name\":\"\(QD.jsonEscape(f.name))\",\"size\":\(f.size),\"time\":\(Int(f.date.timeIntervalSince1970 * 1000))}")
            }
            respondText(200, "[" + items.joined(separator: ",") + "]", contentType: "application/json; charset=utf-8", closeAfter: true)
        } else if path == "/download" {
            let name = query["name"] ?? ""
            let url = server.storeDir.appendingPathComponent((name as NSString).lastPathComponent)
            guard FileManager.default.fileExists(atPath: url.path) else {
                respondText(404, "文件不存在", closeAfter: true)
                return
            }
            sendFile(url)
        } else {
            respondText(404, "没有这个页面", closeAfter: true)
        }
    }

    private func sendFile(_ url: URL) {
        responded = true
        let attrs = try? FileManager.default.attributesOfItem(atPath: url.path)
        let size: Int64 = (attrs?[.size] as? NSNumber)?.int64Value ?? 0
        guard let fh = try? FileHandle(forReadingFrom: url) else {
            respondText(500, "读不到这个文件", closeAfter: true)
            return
        }
        let head = "HTTP/1.1 200 OK\r\nContent-Type: application/octet-stream\r\nContent-Length: \(size)\r\n"
            + "Content-Disposition: attachment; filename*=UTF-8''\(QD.urlEncode(url.lastPathComponent))\r\n"
            + "Connection: close\r\n\r\n"
        connection.send(content: Data(head.utf8), completion: .contentProcessed { [weak self] error in
            if error != nil {
                try? fh.close()
                self?.finish()
                return
            }
            self?.sendChunks(fh)
        })
    }

    private func sendChunks(_ fh: FileHandle) {
        let data = fh.readData(ofLength: 65536)
        if data.isEmpty {
            try? fh.close()
            finish()
            return
        }
        connection.send(content: data, completion: .contentProcessed { [weak self] error in
            if error != nil {
                try? fh.close()
                self?.finish()
                return
            }
            self?.sendChunks(fh)
        })
    }

    private func respondText(_ code: Int, _ text: String, contentType: String = "text/plain; charset=utf-8", closeAfter: Bool) {
        let body = Data(text.utf8)
        let reason = code == 200 ? "OK" : (code == 404 ? "Not Found" : "Error")
        let head = "HTTP/1.1 \(code) \(reason)\r\nContent-Type: \(contentType)\r\nContent-Length: \(body.count)\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
        responded = true
        var payload = Data(head.utf8)
        payload.append(body)
        respond(raw: nil, data: payload, closeAfter: closeAfter)
    }

    private func respond(raw: String?, data: Data? = nil, closeAfter: Bool) {
        var payload = data ?? Data()
        if let raw = raw { payload = Data(raw.utf8) }
        connection.send(content: payload, completion: .contentProcessed { [weak self] _ in
            if closeAfter { self?.finish() }
        })
    }

    private func finish() {
        if closed { return }
        closed = true
        try? handle?.close()
        handle = nil
        connection.cancel()
    }

    private static func parseQuery(_ qs: String) -> [String: String] {
        var result: [String: String] = [:]
        for pair in qs.components(separatedBy: "&") {
            if pair.isEmpty { continue }
            let kv = pair.components(separatedBy: "=")
            let key = kv[0].removingPercentEncoding ?? kv[0]
            let value = kv.count > 1 ? (kv[1].replacingOccurrences(of: "+", with: " ").removingPercentEncoding ?? kv[1]) : ""
            result[key] = value
        }
        return result
    }
}

// MARK: - 发文件

final class Uploader: NSObject, URLSessionTaskDelegate {

    private var session: URLSession!
    private var task: URLSessionUploadTask?
    private var progressHandler: ((Double) -> Void)?
    private var completion: ((String?) -> Void)?
    private var url: URL?

    override init() {
        super.init()
        session = URLSession(configuration: .default, delegate: self, delegateQueue: nil)
    }

    func send(fileURL: URL, name: String, host: String, port: UInt16,
              progress: @escaping (Double) -> Void,
              completion: @escaping (String?) -> Void) {
        guard let encoded = name.addingPercentEncoding(withAllowedCharacters: .alphanumerics),
              let target = URL(string: "http://\(host):\(port)/upload?name=\(encoded)") else {
            completion("地址不对")
            return
        }
        var request = URLRequest(url: target)
        request.httpMethod = "POST"
        request.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        request.timeoutInterval = 300
        self.url = fileURL
        self.progressHandler = progress
        self.completion = completion
        let t = session.uploadTask(with: request, fromFile: fileURL)
        task = t
        t.resume()
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didSendBodyData bytesSent: Int64,
                    totalBytesSent: Int64, totalBytesExpectedToSend: Int64) {
        if totalBytesExpectedToSend > 0 {
            progressHandler?(Double(totalBytesSent) / Double(totalBytesExpectedToSend))
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        if let error = error {
            completion?("失败：" + error.localizedDescription)
            return
        }
        if let http = task.response as? HTTPURLResponse, http.statusCode == 200 {
            completion?(nil)
        } else {
            let code = (task.response as? HTTPURLResponse)?.statusCode ?? -1
            completion?("对方回了个 \(code)")
        }
        session.finishTasksAndInvalidate()
    }
}
