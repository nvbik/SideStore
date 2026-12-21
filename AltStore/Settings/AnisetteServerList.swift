//
//  AnisetteServerList.swift
//  SideStore
//
//  Created by ny on 6/18/24.
//  Copyright © 2024 SideStore. All rights reserved.
//

@preconcurrency import UIKit
import SwiftUI
import SideSign

private typealias SUIButton = SwiftUI.Button

// MARK: - AnisetteServerData
struct AnisetteServerData: Codable {
    let servers: [Server]
    let oda: ODAValue?

    enum CodingKeys: String, CodingKey {
        case servers
        case oda
    }

    init(servers: [Server], oda: ODAValue? = nil) {
        self.servers = servers
        self.oda = oda
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.servers = (try? container.decode([Server].self, forKey: .servers)) ?? []
        self.oda = try? container.decodeIfPresent(ODAValue.self, forKey: .oda)
    }
}

// MARK: - Server
struct Server: Codable, Identifiable, Hashable {
    var id: String { address }
    var name: String
    var address: String
}

final class AnisetteViewModel: ObservableObject {
    @Published var items: [AnisetteServerItem] = []
    @Published var isSyncingConfig: Bool = false

    init() {
        Task { @MainActor in
            self.items = await AnisetteServersManager.shared.loadLocalServers()
        }
    }

    @MainActor
    func reloadServers() async {
        self.items = await AnisetteServersManager.shared.loadLocalServers()
    }

    @MainActor
    func addCustomServer(name: String, address: String) async {
        self.items = await AnisetteServersManager.shared.addCustomServer(name: name, address: address)
    }

    @MainActor
    func removeServer(_ item: AnisetteServerItem) async {
        self.items = await AnisetteServersManager.shared.removeServer(address: item.address)
    }

    @MainActor
    func resetToDefaultServers() async {
        if let resetItems = try? await AnisetteServersManager.shared.resetToOriginalState() {
            self.items = resetItems
        }
    }

    func moveItems(from source: IndexSet, to destination: Int) {
        items.move(fromOffsets: source, toOffset: destination)
        let currentItems = items
        Task {
            await AnisetteServersManager.shared.saveLocalServers(currentItems)
        }
    }
}

struct AnisetteServersView: View {
    @Environment(\.presentationMode) var presentationMode
    @StateObject private var viewModel = AnisetteViewModel()
    @State private var selectedServerURL: String = ""
    @State private var showingAddServerSheet = false
    @State private var showingResetAlert = false

    var selected: String?
    var onResetAdiPb: (() -> Void)?

    init(
        selected: String? = nil,
        onResetAdiPb: (() -> Void)? = nil
    ) {
        self.selected = selected
        self.onResetAdiPb = onResetAdiPb
    }

    var body: some View {
        List {
            Section {
                ForEach(Array(viewModel.items.enumerated()), id: \.element.id) { index, item in
                    SwiftUI.Button {
                        selectServer(item)
                    } label: {
                        HStack(spacing: 12) {
                            Text("#\(index + 1)")
                                .font(.subheadline.monospacedDigit().weight(.bold))
                                .foregroundColor(.secondary)
                                .frame(minWidth: 26, alignment: .leading)

                            VStack(alignment: .leading, spacing: 2) {
                                Text(item.name)
                                    .font(.body)
                                    .foregroundColor(.primary)

                                Text(item.address)
                                    .font(.caption)
                                    .foregroundColor(.secondary)
                            }

                            Spacer()

                            if selectedServerURL.caseInsensitiveCompare(item.address) == .orderedSame {
                                Image(systemName: "checkmark")
                                    .font(.body.weight(.semibold))
                                    .foregroundColor(.accentColor)
                            }
                        }
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(PlainButtonStyle())
                    #if !os(tvOS)
                    .swipeActions(edge: .trailing, allowsFullSwipe: true) {
                        SwiftUI.Button(role: .destructive) {
                            Task {
                                await viewModel.removeServer(item)
                                selectedServerURL = UserDefaults.standard.menuAnisetteURL
                            }
                        } label: {
                            Label("Xóa", systemImage: "trash")
                        }
                    }
                    #endif
                }
                .onMove(perform: viewModel.moveItems)
            } header: {
                Text("Available Servers")
            } footer: {
                Text("Kéo để sắp xếp thứ tự ưu tiên. Khi đổi máy chủ sẽ tự động Reset adi.pb và đồng bộ cấu hình mới từ máy chủ.")
            }

            Section {
                SwiftUI.Button(role: .destructive) {
                    showingResetAlert = true
                } label: {
                    HStack {
                        Spacer()
                        Label("Khôi phục danh sách mặc định", systemImage: "arrow.counterclockwise")
                            .font(.subheadline.weight(.medium))
                        Spacer()
                    }
                }
            }

            // Bottom spacing section
            Section {
                Color.clear
                    .frame(height: 20)
                    .listRowBackground(Color.clear)
            }
        }
        #if !os(tvOS)
        .listStyle(.insetGrouped)
        #else
        .listStyle(.grouped)
        #endif
        .navigationTitle("Anisette Servers")
        .toolbar {
            ToolbarItem(placement: .navigationBarTrailing) {
                SwiftUI.Button {
                    showingAddServerSheet = true
                } label: {
                    Image(systemName: "plus")
                }
                .accessibilityLabel("Thêm máy chủ tùy chỉnh")
            }
        }
        .overlay(
            Group {
                if viewModel.isSyncingConfig {
                    VStack(spacing: 10) {
                        ProgressView()
                        Text("Đang đồng bộ cấu hình...")
                            .font(.caption.weight(.medium))
                            .foregroundColor(.primary)
                    }
                    .padding(16)
                    .background(.ultraThinMaterial)
                    .cornerRadius(12)
                    .shadow(radius: 8)
                }
            }
        )
        .sheet(isPresented: $showingAddServerSheet) {
            AddCustomAnisetteServerSheet { name, address in
                Task {
                    await viewModel.addCustomServer(name: name, address: address)
                }
            }
        }
        .alert("Khôi phục danh sách mặc định?", isPresented: $showingResetAlert) {
            SwiftUI.Button("Khôi phục", role: .destructive) {
                Task {
                    await viewModel.resetToDefaultServers()
                    let defaultURL = UserDefaults.standard.menuAnisetteURL
                    selectedServerURL = defaultURL
                    if let first = viewModel.items.first(where: { $0.address.caseInsensitiveCompare(defaultURL) == .orderedSame }) {
                        await syncAfterServerSwitch(to: first)
                    }
                }
            }
            SwiftUI.Button("Hủy", role: .cancel) {}
        } message: {
            Text("Danh sách máy chủ sẽ được đặt lại về 9 máy chủ mặc định và chọn SideStore (New).")
        }
        .task {
            await viewModel.reloadServers()
            let active = UserDefaults.standard.menuAnisetteURL
            if !active.isEmpty {
                selectedServerURL = active
            } else if let selected, !selected.isEmpty {
                selectedServerURL = selected
            }
        }
    }

    private func selectServer(_ item: AnisetteServerItem) {
        let previousServerURL = UserDefaults.standard.menuAnisetteURL
        selectedServerURL = item.address
        UserDefaults.standard.menuAnisetteURL = item.address
        UserDefaults.standard.synchronize()

        if previousServerURL.caseInsensitiveCompare(item.address) != .orderedSame {
            AnisetteConfigManager.shared.anisetteAdiBlob = nil
            debugLog("[AnisetteServersView] Switched server from '\(previousServerURL)' to '\(item.address)' -> reset adi.pb & syncing remote config")
            Task {
                await syncAfterServerSwitch(to: item)
            }
        }
    }

    @MainActor
    private func syncAfterServerSwitch(to item: AnisetteServerItem) async {
        viewModel.isSyncingConfig = true
        defer { viewModel.isSyncingConfig = false }

        do {
            _ = try await AnisetteConfigManager.shared.syncFromServerAndApplyClientConfig(serverURLString: item.address)
            if let topVC = UIApplication.shared.topViewController() {
                ToastView(
                    text: "Đã đổi server, Reset adi.pb & đồng bộ cấu hình",
                    detailText: item.name
                ).show(in: topVC)
            }
        } catch {
            debugLog("[AnisetteServersView] Remote Server Sync failed for '\(item.address)': \(error.localizedDescription)")
            if let topVC = UIApplication.shared.topViewController() {
                ToastView(
                    text: "Đã đổi server & Reset adi.pb",
                    detailText: "\(item.name) (không tải được cấu hình mới)"
                ).show(in: topVC)
            }
        }
    }
}

private struct AddCustomAnisetteServerSheet: View {
    @Environment(\.dismiss) private var dismiss
    @State private var serverName: String = ""
    @State private var serverURL: String = ""
    @State private var validationError: String? = nil

    let onAdd: (String, String) -> Void

    var body: some View {
        NavigationView {
            Form {
                Section(header: Text("Thông tin máy chủ")) {
                    TextField("Tên máy chủ (tùy chọn)", text: $serverName)
                        .disableAutocorrection(true)

                    TextField("https://ani.example.com", text: $serverURL)
                        .autocapitalization(.none)
                        .disableAutocorrection(true)
                        #if !os(tvOS)
                        .keyboardType(.URL)
                        #endif
                }

                if let validationError {
                    Section {
                        Text(validationError)
                            .font(.footnote)
                            .foregroundColor(.red)
                    }
                }
            }
            .navigationTitle("Thêm máy chủ tùy chỉnh")
            #if !os(tvOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    SwiftUI.Button("Hủy") {
                        dismiss()
                    }
                }
                ToolbarItem(placement: .confirmationAction) {
                    SwiftUI.Button("Thêm") {
                        saveCustomServer()
                    }
                    .disabled(serverURL.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                }
            }
        }
    }

    private func saveCustomServer() {
        var trimmedURL = serverURL.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmedURL.isEmpty else {
            validationError = "Vui lòng nhập địa chỉ máy chủ."
            return
        }
        if !trimmedURL.lowercased().hasPrefix("http://") && !trimmedURL.lowercased().hasPrefix("https://") {
            trimmedURL = "https://\(trimmedURL)"
        }
        guard let parsed = URL(string: trimmedURL), parsed.host != nil else {
            validationError = "Địa chỉ URL không hợp lệ. Ví dụ: https://ani.example.com"
            return
        }

        onAdd(serverName, trimmedURL)
        dismiss()
    }
}
