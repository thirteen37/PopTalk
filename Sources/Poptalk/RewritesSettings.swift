import PoptalkCore
import SwiftUI

/// Settings → General → Rewrites (#240): the saved instructions the menu bar's Rewrite Selection runs.
struct RewritesSection: View {
    @State private var editing = false
    @AppStorage(TriggerKey.key) private var triggerKey = TriggerKey.rightOption  // #251: follows the picker above

    var body: some View {
        Section {
            HStack {
                Text("Run a saved instruction on the selection from the menu bar's Rewrite Selection, as if you held \(triggerKey.name) over it and said it.")
                    .font(.footnote).foregroundStyle(.secondary)
                Spacer()
                Button("Edit Rewrites…") { editing = true }
            }
        } header: {
            Text("Rewrites")
        }
        .sheet(isPresented: $editing) { RewritesSheet() }
    }
}

/// The list: edit in place, drag to reorder, delete, add. Saved as it changes (`Rewrites.save` drops blank rows).
private struct RewritesSheet: View {
    @State private var list = Rewrites.load(.standard)
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(alignment: .leading) {
            List {
                ForEach(list.indices, id: \.self) { i in
                    HStack {
                        Image(systemName: "line.3.horizontal").foregroundStyle(.tertiary)
                        // Bounds-checked: a deleted row's field can still read once while SwiftUI updates.
                        TextField("Instruction", text: Binding(get: { list.indices.contains(i) ? list[i] : "" },
                                                               set: { if list.indices.contains(i) { list[i] = $0 } }),
                                  prompt: Text("Make it friendlier"))
                        Button { list.remove(at: i) } label: { Image(systemName: "trash") }
                            .buttonStyle(.borderless).help("Delete")
                    }
                }
                .onMove { list.move(fromOffsets: $0, toOffset: $1) }
            }
            Text("Each runs exactly as if said over the selection, so word it the way you'd say it. Drag to reorder.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            HStack {
                Button("Add Rewrite") { list.append("") }
                Button("Restore Defaults") { list = Rewrites.defaults }
                Spacer()
                Button("Done") { dismiss() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding()
        .frame(width: 440, height: 360)
        .onChange(of: list) { _, l in Rewrites.save(l, to: .standard) }
    }
}
