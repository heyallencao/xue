import SwiftUI
import XueCore

// MARK: - Memory manager (F1 用户透明与控制)

/// The on-device durable-memory list: view and delete what the agent remembers
/// across conversations. Entries never leave the device (the file is backup
/// excluded); deletion takes effect at the next task submission because the
/// injection text is rebuilt per submit.
struct MemoryManagerView: View {
    let store: TaskMemoryStore

    @State private var entries: [MemoryEntry] = []
    @State private var confirmsClear = false

    private let kinds: [(MemoryEntry.Kind, String, String)] = [
        (.preference, "偏好", "用户明说的习惯"),
        (.template, "模板", "成功任务的参数化轨迹"),
        (.environment, "环境", "观察积累的设备事实")
    ]

    var body: some View {
        Group {
            if entries.isEmpty {
                emptyState
            } else {
                entryList
            }
        }
        .navigationTitle("记忆管理")
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                Button("清空", role: .destructive) { confirmsClear = true }
                    .disabled(entries.isEmpty)
                    .accessibilityIdentifier("clearMemoryEntries")
            }
        }
        .confirmationDialog("清除所有记忆？", isPresented: $confirmsClear, titleVisibility: .visible) {
            Button("清除所有记忆", role: .destructive) {
                store.deleteAll()
                reload()
            }
        } message: {
            Text("删除本机保存的全部记忆（偏好、模板与环境事实），此操作无法撤销。")
        }
        .task { reload() }
    }

    private var entryList: some View {
        List {
            ForEach(kinds, id: \.0) { kind, title, footnote in
                let group = entries.filter { $0.kind == kind }
                if !group.isEmpty {
                    Section {
                        ForEach(group, id: \.id) { entry in
                            entryRow(entry)
                        }
                    } header: {
                        Text("\(title) · \(group.count)")
                    } footer: {
                        Text(footnote)
                    }
                }
            }
        }
    }

    private func entryRow(_ entry: MemoryEntry) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(entry.content)
                .font(.subheadline)
                .fixedSize(horizontal: false, vertical: true)
            Text(memoryMeta(entry))
                .font(.caption2)
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 2)
        .accessibilityElement(children: .combine)
        .accessibilityHint("左右滑动可删除这条记忆。")
        .swipeActions {
            Button(role: .destructive) {
                store.delete(id: entry.id)
                reload()
            } label: {
                Label("删除", systemImage: "trash")
            }
        }
    }

    /// Date plus a short source-session code. The full session ID stays off
    /// the row: it is an opaque identifier, the date carries the provenance.
    private func memoryMeta(_ entry: MemoryEntry) -> String {
        let date = entry.createdAt.formatted(date: .abbreviated, time: .shortened)
        if let source = entry.sourceSessionID {
            let code = source.prefix(6).uppercased()
            return "\(date) · 来源会话 \(code)"
        }
        return date
    }

    private var emptyState: some View {
        VStack(spacing: 10) {
            Image(systemName: "memorychip")
                .font(.system(size: 34, weight: .light))
                .foregroundStyle(.secondary)
            Text("还没有保存的记忆。")
                .font(.subheadline.weight(.medium))
            Text("对话中说「记住…」，模型会经 memory_save 保存偏好；每次任务提交都会按相关性注入这些记忆。删除即刻生效。")
                .font(.footnote)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .fixedSize(horizontal: false, vertical: true)
                .lineSpacing(2)
                .padding(.horizontal, 24)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(.vertical, 90)
        .accessibilityElement(children: .combine)
    }

    private func reload() {
        entries = store.entries().sorted { $0.createdAt > $1.createdAt }
    }
}
