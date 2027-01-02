import AppKit
import SwiftUI

/// What is going on, with Cancel where that is possible, or how it went.
struct ActionStatusView: View {
    let status: ActionStatus
    private static let noticeTime: Duration = .seconds(6)

    var body: some View {
        // Not a Group: that has nothing to hang the alert on when it is empty.
        VStack(spacing: 8) {
            if let working = status.working {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(working).accessibilityIdentifier("action.working")
                    if status.canCancel {
                        Button("Cancel") { status.cancel() }.accessibilityIdentifier("action.cancel")
                    }
                }
                .modifier(Bubble())
            } else if status.finishing > 0 {
                HStack(spacing: 10) {
                    ProgressView().controlSize(.small)
                    Text(ActionStatus.finishingText).accessibilityIdentifier("action.finishing")
                }
                .modifier(Bubble())
            }
            // Also beside the progress: it says why a second action is refused.
            if let notice = status.notice {
                HStack(spacing: 10) {
                    Text(notice).accessibilityIdentifier("action.notice")
                    Button { status.notice = nil } label: { Image(systemName: "xmark") }
                        .buttonStyle(.plain)
                        .accessibilityLabel("Close")
                }
                .modifier(Bubble())
                .task(id: notice) {
                    AccessibilityNotification.Announcement(notice).post()
                    try? await Task.sleep(for: Self.noticeTime)
                    if !Task.isCancelled { status.notice = nil }
                }
            }
        }
        .alert(
            "Something Went Wrong",
            isPresented: Binding(get: { status.errorMessage != nil }, set: { if !$0 { status.errorMessage = nil } })
        ) {
            Button("OK", role: .cancel) { status.errorMessage = nil }
        } message: {
            Text(status.errorMessage ?? "")
        }
    }

    private struct Bubble: ViewModifier {
        func body(content: Content) -> some View {
            content
                .padding(.horizontal, 14)
                .padding(.vertical, 9)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 10))
                .shadow(radius: 6, y: 2)
        }
    }
}

/// Asks where the copies go.
@MainActor
enum CopyFolderPanel {
    static func choose(count: Int) async -> URL? {
        let panel = NSOpenPanel()
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.message = "Choose a folder for \(count == 1 ? "a copy of the original" : "copies of the \(count.formatted()) originals")."
        panel.prompt = "Save Here"
        let answer: NSApplication.ModalResponse
        if let window = NSApp.keyWindow ?? NSApp.mainWindow {
            answer = await panel.beginSheetModal(for: window)
        } else {
            answer = await panel.begin()
        }
        return answer == .OK ? panel.url : nil
    }
}
