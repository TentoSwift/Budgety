//
//  BudgetyMacApp.swift
//  Budgety For macOS
//
//  macOS 用エントリポイント。iOS / visionOS と同じ Core Data + CloudKit スタックを共有し、
//  WindowGroup でメインウィンドウを表示する。
//  CKShare 招待リンクの受諾は NSApplicationDelegate (BudgetyMacAppDelegate) に委譲する。
//

import SwiftUI
import CoreData
#if canImport(CoreSpotlight)
import CoreSpotlight
#endif

/// 実エントリポイント。コマンドライン引数で動作を分岐する:
/// - `--mcp`         : GUI を出さず、内蔵 MCP サーバー (stdio) として動作 (戻らない)。
/// - `--mcp-install` : Claude Code 登録コマンドを stdout に出力して終了。
/// - それ以外        : 通常の GUI アプリ (BudgetyMacApp) を起動。
@main
enum BudgetyMacEntry {
    static func main() {
        let args = CommandLine.arguments
        if args.contains("--mcp") {
            MCPServer.run()                 // 戻らない
        }
        if args.contains("--mcp-install") {
            MCPServer.printInstallCommand()
            exit(0)
        }
        BudgetyMacApp.main()                // 通常起動
    }
}

struct BudgetyMacApp: App {
    let persistenceController = PersistenceController.shared
    @NSApplicationDelegateAdaptor(BudgetyMacAppDelegate.self) private var appDelegate

    @State private var toast: String?
    @ObservedObject private var siriNavigation = MacSiriNavigation.shared
    @Environment(\.openWindow) private var openWindow

    var body: some Scene {
        Window("Budgety", id: "main") {
            BudgetyMacContentView()
                .environment(\.managedObjectContext, persistenceController.container.viewContext)
                .frame(minWidth: 900, minHeight: 600)
                // 強制 / 任意アップデート判定 (version.json)。minimumVersion 未満なら
                // 閉じられないブロック画面を出す (iOS と同じ AppUpdateChecker)。
                .appUpdateGate()
                .overlay(alignment: .top) {
                    if let toast {
                        Text(toast)
                            .padding(.horizontal, 16).padding(.vertical, 10)
                            .background(.regularMaterial, in: Capsule())
                            .padding(.top, 12)
                            .transition(.move(edge: .top).combined(with: .opacity))
                    }
                }
                .task {
                    // シートを Spotlight に索引し、以後の変更で自動更新する。
                    SpotlightIndexer.start(context: persistenceController.container.viewContext)
                    // 為替レートを最新化 (キャッシュが当日中なら何もしない)
                    await FXRatesService.shared.refreshIfStale()
                    await UserProfileStore.shared.ensureUserRecordNameLoaded()
                    await UserProfileStore.shared.refreshAppleIDName()
                    // 同 Apple ID の他デバイスで編集された自分のプロフィールを取り込む
                    await UserProfileStore.shared.refreshOwnPublicProfile()
                    let ctx = persistenceController.container.viewContext
                    // 他参加者のプロフィール (Public DB) を prefetch
                    await UserProfileStore.shared.prefetchAllProfileURNs(in: ctx)
                    // CKShare がまだ非同期で取得中の可能性があるので数秒後に再 prefetch
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 3_000_000_000)
                        await UserProfileStore.shared.prefetchAllProfileURNs(in: ctx)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .NSPersistentStoreRemoteChange)) { _ in
                    Task { @MainActor in
                        try? await Task.sleep(nanoseconds: 200_000_000)
                        let ctx = persistenceController.container.viewContext
                        if (UserProfileStore.shared.userRecordName ?? "").isEmpty {
                            await UserProfileStore.shared.ensureUserRecordNameLoaded()
                        }
                        await UserProfileStore.shared.refreshOwnPublicProfile()
                        await UserProfileStore.shared.prefetchAllProfileURNs(in: ctx)
                    }
                }
                .onReceive(NotificationCenter.default.publisher(for: .expensoShareAccepted)) { note in
                    let title = (note.userInfo?["shareTitle"] as? String) ?? String(localized: "共有")
                    showToast(String(localized: "「\(title)」に参加しました"))
                }
                .onReceive(NotificationCenter.default.publisher(for: .expensoShareAcceptanceFailed)) { note in
                    let msg = (note.userInfo?["message"] as? String) ?? String(localized: "共有の受諾に失敗しました")
                    showToast(msg)
                }
                #if canImport(CoreSpotlight)
                // Spotlight 検索結果をタップして起動/復帰した時、対象シートを開く。
                .onContinueUserActivity(CSSearchableItemActionType) { activity in
                    if let identifier = activity.userInfo?[CSSearchableItemActivityIdentifier] as? String {
                        DeepLinkRouter.shared.requestOpenSheet(identifier: identifier)
                    }
                }
                #endif
        }
        .onChange(of: appDelegate.mainWindowRequest) {
            openWindow(id: "main")
        }
        .onChange(of: siriNavigation.selection, initial: true) { _, selection in
            if selection != nil { openWindow(id: "main") }
        }
        .defaultSize(width: 1100, height: 750)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        Settings {
            BudgetyMacSettingsView()
                .frame(width: 500, height: 350)
        }
    }

    private func showToast(_ message: String) {
        withAnimation { toast = message }
        DispatchQueue.main.asyncAfter(deadline: .now() + 3.0) {
            withAnimation { toast = nil }
        }
    }
}
