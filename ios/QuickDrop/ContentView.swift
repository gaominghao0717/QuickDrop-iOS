import SwiftUI
import UIKit
import UniformTypeIdentifiers

struct ContentView: View {

    @StateObject private var model = AppModel()

    @State private var showImporter = false
    @State private var pendingHost = ""
    @State private var pendingPort = 8964

    @State private var showManual = false
    @State private var manualText = ""

    @State private var showRename = false
    @State private var renameText = ""

    @State private var shareItems: [Any] = []
    @State private var showShare = false

    private let cardColor = Color(white: 0.11)
    private let bgColor = Color(red: 0.06, green: 0.06, blue: 0.08)
    private let linkColor = Color(red: 0.43, green: 0.66, blue: 1.0)

    var body: some View {
        NavigationView {
            ScrollView {
                VStack(alignment: .leading, spacing: 16) {
                    selfCard
                    peersSection
                    filesSection
                    hintText
                }
                .padding(18)
            }
            .background(bgColor.ignoresSafeArea())
            .navigationTitle("快传")
            .navigationBarTitleDisplayMode(.inline)
        }
        .navigationViewStyle(.stack)
        .preferredColorScheme(.dark)
        .onAppear { model.start() }
        .fileImporter(isPresented: $showImporter,
                      allowedContentTypes: [.item],
                      allowsMultipleSelection: true) { result in
            switch result {
            case .success(let urls):
                model.send(urls: urls, host: pendingHost, port: pendingPort)
            case .failure:
                model.status = "没有选到文件"
            }
        }
        .sheet(isPresented: $showManual) {
            ManualIPSheet(text: $manualText) { value in
                var host = value.trimmingCharacters(in: .whitespacesAndNewlines)
                var port = 8964
                if let colon = host.lastIndex(of: ":") {
                    if let parsed = Int(host[host.index(after: colon)...]) {
                        port = parsed
                        host = String(host[..<colon])
                    }
                }
                if host.isEmpty { return }
                pendingHost = host
                pendingPort = port
                // 等小弹窗收起来再打开文件选择器，不然会被系统忽略
                DispatchQueue.main.asyncAfter(deadline: .now() + 0.45) {
                    showImporter = true
                }
            }
        }
        .sheet(isPresented: $showRename) {
            RenameSheet(text: $renameText) { value in
                model.rename(value)
            }
        }
        .sheet(isPresented: $showShare) {
            ShareSheet(items: shareItems)
        }
    }

    // MARK: - 本机卡片

    private var selfCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Text("我这台：\(model.deviceName)")
                    .font(.headline)
                Spacer()
                Button("改名") {
                    renameText = model.deviceName
                    showRename = true
                }
                .font(.subheadline)
            }
            Text("我的地址：\(model.myIP):8964")
                .font(.subheadline)
                .foregroundColor(linkColor)
            Text(model.status)
                .font(.footnote)
                .foregroundColor(.gray)
            if model.sending {
                ProgressView(value: model.progress)
                    .progressViewStyle(.linear)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(RoundedRectangle(cornerRadius: 16).fill(cardColor))
    }

    // MARK: - 附近设备

    private var peersSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("附近的设备").font(.headline)

            if model.peers.isEmpty {
                Text("正在搜索… 一直搜不到就用下面的手动 IP")
                    .font(.footnote)
                    .foregroundColor(.gray)
            }

            ForEach(model.peers) { peer in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(peer.name).font(.body)
                        Text("\(peer.host):\(peer.port)")
                            .font(.caption)
                            .foregroundColor(.gray)
                    }
                    Spacer()
                    Button("选文件发送") {
                        pendingHost = peer.host
                        pendingPort = peer.port
                        showImporter = true
                    }
                    .buttonStyle(.bordered)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 14).fill(cardColor))
            }

            Button {
                manualText = ""
                showManual = true
            } label: {
                Text("手动输入对方 IP 发送")
                    .frame(maxWidth: .infinity)
            }
            .buttonStyle(.borderedProminent)
        }
    }

    // MARK: - 收到的文件

    private var filesSection: some View {
        VStack(alignment: .leading, spacing: 10) {
            Text("收到的文件").font(.headline)

            if model.files.isEmpty {
                Text("还没有收到文件").font(.footnote).foregroundColor(.gray)
            }

            ForEach(model.files) { file in
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(file.url.lastPathComponent)
                            .font(.body)
                            .lineLimit(1)
                            .truncationMode(.middle)
                        Text("\(QD.sizeText(file.size)) · \(QD.timeText(file.date)) · 点一下分享")
                            .font(.caption)
                            .foregroundColor(.gray)
                    }
                    Spacer()
                    Image(systemName: "square.and.arrow.up")
                        .foregroundColor(linkColor)
                }
                .padding(14)
                .background(RoundedRectangle(cornerRadius: 14).fill(cardColor))
                .contentShape(Rectangle())
                .onTapGesture {
                    shareItems = [file.url]
                    showShare = true
                }
                .contextMenu {
                    Button(role: .destructive) {
                        model.delete(file)
                    } label: {
                        Text("删除")
                    }
                }
            }
        }
    }

    private var hintText: some View {
        Text("小提示\n1. 两台设备要连同一个 Wi-Fi（不要连访客网络）\n2. 第一次打开会问“允许访问本地网络”，一定要点允许\n3. 找不到对方就手动输入对方 IP\n4. 用电脑浏览器打开我的地址，可以直接拖文件进来")
            .font(.caption)
            .foregroundColor(Color(white: 0.5))
            .lineSpacing(3)
            .padding(.top, 8)
    }
}

// MARK: - 小弹窗

struct ManualIPSheet: View {
    @Binding var text: String
    var onDone: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("对方设备的 IP").font(.headline)
            TextField("例如 192.168.1.7", text: $text)
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .keyboardType(.numbersAndPunctuation)
                .disableAutocorrection(true)
            Text("在对方手机的“我的地址”里能看到，冒号后面的端口可以不写")
                .font(.caption)
                .foregroundColor(.gray)
            HStack {
                Button("取消") { dismiss() }
                Spacer()
                Button("连上并选文件") {
                    let value = text
                    dismiss()
                    onDone(value)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
    }
}

struct RenameSheet: View {
    @Binding var text: String
    var onDone: (String) -> Void
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("给这台设备起个名字").font(.headline)
            TextField("例如 我的iPhone", text: $text)
                .textFieldStyle(RoundedBorderTextFieldStyle())
                .disableAutocorrection(true)
            HStack {
                Button("取消") { dismiss() }
                Spacer()
                Button("好了") {
                    let value = text
                    dismiss()
                    onDone(value)
                }
                .buttonStyle(.borderedProminent)
            }
        }
        .padding(20)
    }
}

struct ShareSheet: UIViewControllerRepresentable {
    let items: [Any]

    func makeUIViewController(context: Context) -> UIActivityViewController {
        UIActivityViewController(activityItems: items, applicationActivities: nil)
    }

    func updateUIViewController(_ uiViewController: UIActivityViewController, context: Context) {
    }
}
