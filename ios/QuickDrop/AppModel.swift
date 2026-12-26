import Foundation
import SwiftUI
import UIKit

struct Peer: Identifiable {
    let id: String
    var name: String
    var host: String
    var port: Int
    var resolved: Bool
}

struct RecvFile: Identifiable {
    let id: String
    let url: URL
    let size: Int64
    let date: Date
}

final class AppModel: NSObject, ObservableObject {

    @Published var peers: [Peer] = []
    @Published var files: [RecvFile] = []
    @Published var status: String = "接收已开启"
    @Published var myIP: String = ""
    @Published var progress: Double = 0
    @Published var sending: Bool = false
    @Published var deviceName: String = ""
    @Published var serverReady: Bool = false

    let server: TransferServer
    private var broadcaster: NetService?
    private var browser: NetServiceBrowser?
    private var services: [String: NetService] = [:]
    private var uploader: Uploader?
    private var started = false

    override init() {
        let docs = FileManager.default.urls(for: .documentDirectory, in: .userDomainMask)[0]
        let dir = docs.appendingPathComponent("received", isDirectory: true)
        let saved = UserDefaults.standard.string(forKey: "quickdrop.name")
        let name = (saved?.isEmpty == false) ? saved! : UIDevice.current.name
        server = TransferServer(storeDir: dir, deviceName: name)
        super.init()
        deviceName = name
        server.onReceive = { [weak self] fileName, size in
            DispatchQueue.main.async {
                self?.status = "收到：\(fileName)（\(QD.sizeText(size))）"
                self?.refreshFiles()
            }
        }
        server.onLog = { [weak self] msg in
            DispatchQueue.main.async { self?.status = msg }
        }
    }

    func start() {
        if started { return }
        started = true
        server.start()
        refreshIP()
        publishService()
        startBrowse()
        refreshFiles()
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.0) { [weak self] in
            self?.serverReady = self?.server.isRunning ?? false
        }
    }

    func refreshIP() {
        myIP = QD.localIPv4() ?? "没连 Wi-Fi"
    }

    func rename(_ newName: String) {
        let trimmed = newName.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty { return }
        deviceName = trimmed
        server.deviceName = trimmed
        UserDefaults.standard.set(trimmed, forKey: "quickdrop.name")
        publishService()
    }

    // MARK: - 广播自己

    private func publishService() {
        broadcaster?.stop()
        let svc = NetService(domain: "local.",
                               type: "_quickdrop._tcp.",
                               name: "QD-" + deviceName,
                               port: Int32(TransferServer.port))
        svc.delegate = self
        svc.publish()
        broadcaster = svc
    }

    // MARK: - 搜索别人

    private func startBrowse() {
        if browser != nil { return }
        let b = NetServiceBrowser()
        b.delegate = self
        b.searchForServices(ofType: "_quickdrop._tcp.", inDomain: "local.")
        browser = b
    }

    // MARK: - 文件列表

    func refreshFiles() {
        let list = server.fileList().map {
            RecvFile(id: $0.name,
                     url: server.storeDir.appendingPathComponent($0.name),
                     size: $0.size,
                     date: $0.date)
        }
        files = list
    }

    func delete(_ file: RecvFile) {
        try? FileManager.default.removeItem(at: file.url)
        refreshFiles()
    }

    // MARK: - 发送

    func send(urls: [URL], host: String, port: Int) {
        if urls.isEmpty { return }
        sending = true
        progress = 0
        status = "正在发送 \(urls.count) 个文件…"

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self = self else { return }
            var ok = 0
            var fail = 0
            for (index, url) in urls.enumerated() {
                let accessed = url.startAccessingSecurityScopedResource()
                let tmp = FileManager.default.temporaryDirectory
                    .appendingPathComponent("qd-\(UUID().uuidString)-\(url.lastPathComponent)")
                let copied = (try? FileManager.default.copyItem(at: url, to: tmp)) != nil
                if accessed { url.stopAccessingSecurityScopedResource() }

                if !copied {
                    fail += 1
                    continue
                }

                let sem = DispatchSemaphore(value: 0)
                let sentName = url.lastPathComponent
                DispatchQueue.main.async {
                    self.status = "正在发送 \(index + 1)/\(urls.count)：\(sentName)"
                }
                let up = Uploader()
                self.uploader = up
                var failure: String? = "没有回应"
                up.send(fileURL: tmp, name: sentName, host: host, port: UInt16(port), progress: { value in
                    DispatchQueue.main.async { self.progress = value }
                }, completion: { err in
                    failure = err
                    sem.signal()
                })
                _ = sem.wait(timeout: .now() + 600)
                try? FileManager.default.removeItem(at: tmp)
                if failure == nil { ok += 1 } else { fail += 1 }
                self.uploader = nil
            }

            DispatchQueue.main.async {
                self.sending = false
                self.progress = 0
                if fail == 0 {
                    self.status = "发送完成，成功 \(ok) 个文件"
                } else {
                    self.status = "完成：成功 \(ok) 个，失败 \(fail) 个（检查是不是同一个 Wi-Fi）"
                }
            }
        }
    }
}

extension AppModel: NetServiceDelegate {

    func netServiceDidPublish(_ sender: NetService) {
        if sender === broadcaster {
            DispatchQueue.main.async { self.status = "接收已开启，等别的设备发东西过来" }
        }
    }

    func netService(_ sender: NetService, didNotPublish errorDict: [String: NSNumber]) {
        if sender === broadcaster {
            DispatchQueue.main.async { self.status = "广播自己失败，可以手动输入 IP 让对方连" }
        }
    }

    func netServiceDidResolveAddress(_ sender: NetService) {
        if sender === broadcaster { return }
        var host = QD.firstIPv4(sender.addresses) ?? sender.hostName ?? ""
        if host.hasSuffix(".") { host = String(host.dropLast()) }
        if host.isEmpty { return }
        let display = sender.name.hasPrefix("QD-") ? String(sender.name.dropFirst(3)) : sender.name
        let peer = Peer(id: sender.name, name: display, host: host, port: sender.port, resolved: true)
        DispatchQueue.main.async {
            if let index = self.peers.firstIndex(where: { $0.id == peer.id }) {
                self.peers[index] = peer
            } else {
                self.peers.append(peer)
            }
        }
    }

    func netService(_ sender: NetService, didNotResolve errorDict: [String: NSNumber]) {
        if sender === broadcaster { return }
        let name = sender.name
        DispatchQueue.main.async {
            self.peers.removeAll { $0.id == name }
        }
    }
}

extension AppModel: NetServiceBrowserDelegate {

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        if service.name == "QD-" + deviceName { return }
        services[service.name] = service
        service.delegate = self
        service.resolve(withTimeout: 5)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        services.removeValue(forKey: service.name)
        let name = service.name
        DispatchQueue.main.async {
            self.peers.removeAll { $0.id == name }
        }
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        DispatchQueue.main.async {
            self.status = "搜索不到设备，可以用手动 IP"
        }
    }
}
