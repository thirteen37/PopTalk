import PoptalkCore
import SwiftUI

/// Settings → Rewrites (#240, its own tab since #252): the saved instructions the menu bar's Rewrite Selection runs.
/// Edit in place, drag to reorder, delete, add. Saved as it changes (`Rewrites.save` drops blank rows).
struct RewritesView: View {
    @State private var list = Rewrites.load(.standard)
    @AppStorage(TriggerKey.key) private var triggerKey = TriggerKey.rightOption  // #251: follows General's picker

    var body: some View {
        VStack(alignment: .leading) {
            Text("Run a saved instruction on the selection from the menu bar's Rewrite Selection, as if you held \(triggerKey.name) over it and said it. Each runs exactly as if said, so word it the way you'd say it. Drag to reorder. Stored on this Mac only.")
                .font(.footnote).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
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
            .overlay { if list.isEmpty { Text("No rewrites").foregroundStyle(.secondary) } }
            HStack {
                Button("Add Rewrite") { list.append("") }
                Button("Restore Defaults") { list = Rewrites.defaults }
            }
        }
        .padding()
        .frame(width: SettingsView.width, height: 400)
        .onChange(of: list) { _, l in Rewrites.save(l, to: .standard) }
    }
}
