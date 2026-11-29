import SwiftUI
import XueAgent

/// Keeps each conversation and its delete button in the accessibility tree.
struct ConversationHistoryView: View {
    @Bindable var controller: AgentConversationController
    @Environment(\.dismiss) private var dismiss
    @State private var deletingID: UUID?
    @State private var confirmsClear = false

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 0) {
                Text("对话仅存本机，最多 50 个会话、30 天。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .lineSpacing(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .padding(16)
                    // The full disclosure stays available to VoiceOver.
                    .accessibilityHint("不参与设备备份。原始屏幕、截图和设备输入参数不保存在对话历史；恢复后需要重新观察。删除不会清除模型服务已经接收的内容。")
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: XGDesign.cornerRadius, style: .continuous))
                    .padding(.top, 8)

                if controller.sessions.isEmpty {
                    emptyState
                } else {
                    Text("本机对话")
                        .font(.subheadline.weight(.semibold))
                        .foregroundStyle(.secondary)
                        .accessibilityAddTraits(.isHeader)
                        .padding(.leading, 4)
                        .padding(.top, XGDesign.sectionSpacing)
                        .padding(.bottom, 8)
                    VStack(spacing: 0) {
                        ForEach(controller.sessions) { session in
                            sessionRow(session)
                            if session.id != controller.sessions.last?.id {
                                Divider().padding(.leading, 16)
                            }
                        }
                    }
                    .background(Color(uiColor: .secondarySystemGroupedBackground), in: RoundedRectangle(cornerRadius: XGDesign.cornerRadius, style: .continuous))
                }

                if let notice = controller.statusMessage {
                    Text(notice)
                        .font(.footnote)
                        .foregroundStyle(.secondary)
                        .lineSpacing(2)
                        .padding(.top, 12)
                }
            }
            .padding(.horizontal, XGDesign.pageMargin)
            .padding(.bottom, 20)
        }
        .background(Color(uiColor: .systemGroupedBackground))
        .navigationTitle("对话历史")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("清空", role: .destructive) { confirmsClear = true }
                    .disabled(controller.isRunning || (controller.sessions.isEmpty && !controller.historyRequiresExplicitClear))
                    .accessibilityIdentifier("clearConversationHistory")
            }
        }
        .confirmationDialog("删除这段本机对话？", isPresented: Binding(
            get: { deletingID != nil },
            set: { if !$0 { deletingID = nil } }
        ), titleVisibility: .visible) {
            if let id = deletingID {
                Button("删除对话", role: .destructive) {
                    Task { await controller.deleteConversation(id: id) }
                    deletingID = nil
                }
            }
        }
        .confirmationDialog("清除所有本机对话？", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("清除所有对话", role: .destructive) {
                Task { await controller.deleteAllConversations() }
            }
        } message: {
            if controller.historyRequiresExplicitClear {
                Text("原历史文件无法读取或版本不受支持，目前仍保留。清空会删除其中的全部对话，并恢复保存新对话；此操作无法撤销。")
            } else {
                Text("清除本机保存的全部对话，此操作无法撤销。")
            }
        }
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill(Color(uiColor: .tertiarySystemFill))
                    .frame(width: 44, height: 44)
                Image(systemName: "bubble.left.and.bubble.right")
                    .font(.system(size: 20, weight: .medium))
                    .foregroundStyle(.secondary)
            }
            .accessibilityHidden(true)
            Text(controller.historyRequiresExplicitClear ? "对话历史需要恢复。" : "还没有保存的对话。")
                .font(.subheadline.weight(.medium))
            if controller.historyRequiresExplicitClear {
                Text("原历史文件已保留。可使用兼容版本读取，或点右上角「清空」并确认删除原历史，以恢复保存新对话。")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.center)
                    .fixedSize(horizontal: false, vertical: true)
                    .lineSpacing(2)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 90)
    }

    private func sessionRow(_ session: AgentConversation) -> some View {
        HStack(alignment: .center, spacing: 8) {
            Button {
                Task {
                    await controller.openConversation(id: session.id)
                    dismiss()
                }
            } label: {
                VStack(alignment: .leading, spacing: 5) {
                    HStack(spacing: 6) {
                        Text(title(for: session))
                            .font(.subheadline.weight(.medium))
                            .foregroundStyle(.primary)
                            .lineLimit(2)
                            .multilineTextAlignment(.leading)
                        if session.id == controller.conversation.id {
                            Text("当前")
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(Color(uiColor: .tertiarySystemFill), in: Capsule())
                        }
                    }
                    Text(session.updatedAt, format: .dateTime.month().day().hour().minute())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .monospacedDigit()
                    if session.status == .interrupted {
                        Text("上次运行中断")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)

            Button {
                deletingID = session.id
            } label: {
                Image(systemName: "trash")
                    .font(.system(size: 15, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 36, height: 36)
                    .background(Color(uiColor: .tertiarySystemFill), in: Circle())
            }
            .buttonStyle(.plain)
            .frame(width: 44, height: 44)
            .contentShape(Rectangle())
            .disabled(controller.isRunning)
            .accessibilityLabel("删除对话")
            .accessibilityHint("确认后删除这段本机对话。")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
    }

    private func title(for session: AgentConversation) -> String {
        session.visibleEntries.first(where: { $0.role == .user })?.text ?? "新对话"
    }
}
