import SwiftUI

/// The VAEs in the models folders: those Atelier imported, those models name as their own, and
/// other VAE files found there, each with the families it fits. Imported ones can be renamed (the
/// name the VAE setting shows), and any can go to the Trash except one a downloaded model uses as
/// its own.
struct VAEsSheet: View {
  @Environment(ModelLibrary.self) private var library
  @Environment(\.dismiss) private var dismiss
  @State private var renaming: ModelLibrary.VAE?
  @State private var newName = ""
  @State private var trashing: ModelLibrary.VAE?
  @State private var isLoading = true

  var body: some View {
    VStack(alignment: .leading, spacing: 12) {
      Text("VAEs").font(.headline)
      Text(
        "A model can decode with another VAE of its family, picked in its VAE setting. Import one with Import… ▸ Choose Files…, or by dropping it on the Models screen."
      )
      .font(.callout).foregroundStyle(.secondary)
      .fixedSize(horizontal: false, vertical: true)
      Group {
        if library.vaes.isEmpty {
          ContentUnavailableView(
            isLoading ? "Looking for VAEs…" : "No VAEs", systemImage: "square.stack.3d.down.right",
            description: Text(isLoading ? "" : "No models folder has a VAE file."))
        } else {
          List {
            ForEach(sections, id: \.title) { section in
              Section(section.title) {
                ForEach(section.vaes) { vae in row(vae) }
              }
            }
          }
        }
      }
      .frame(minHeight: 260, maxHeight: 420)
      HStack {
        Spacer()
        Button("Done") { dismiss() }
          .keyboardShortcut(.defaultAction)
      }
    }
    .sheetPadding()
    .sheetFrame(width: 560)
    .task(id: library.create.modelFiles) {
      await library.reloadVAEs()
      isLoading = false
    }
    .alert(
      "Rename VAE", isPresented: Binding(get: { renaming != nil }, set: { if !$0 { renaming = nil } }),
      presenting: renaming
    ) { vae in
      TextField("Name", text: $newName)
      Button("Cancel", role: .cancel) {}
      Button("Rename") { Task { await library.renameVAE(vae, to: newName) } }
        .disabled(newName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
    } message: { _ in
      Text("The name the VAE setting shows. The file keeps its own.")
    }
    .confirmationDialog(
      trashing.map { "Move \($0.name) to the Trash?" } ?? "",
      isPresented: Binding(get: { trashing != nil }, set: { if !$0 { trashing = nil } }),
      presenting: trashing
    ) { vae in
      Button("Move to Trash", role: .destructive) { Task { await library.trashVAE(vae) } }
    } message: { vae in
      Text(
        vae.kind == .imported
          ? "Its file goes to the Trash and Atelier's list forgets it. Settings that pick it will say it's missing."
          : "Its file goes to the Trash. Settings that pick it will say it's missing.")
    }
    .libraryErrorAlert()
  }

  private var sections: [(title: String, vaes: [ModelLibrary.VAE])] {
    [
      ("Imported", library.vaes.filter { $0.kind == .imported }),
      ("Models' Own", library.vaes.filter { $0.kind == .modelsOwn }),
      ("Other VAE Files", library.vaes.filter { $0.kind == .found }),
    ].filter { !$0.1.isEmpty }
  }

  private func row(_ vae: ModelLibrary.VAE) -> some View {
    HStack(alignment: .firstTextBaseline) {
      VStack(alignment: .leading, spacing: 2) {
        Text(vae.name).lineLimit(1).truncationMode(.middle)
        Text(vae.family).font(.caption).foregroundStyle(.secondary)
        Text(detail(vae)).font(.caption2).foregroundStyle(.tertiary).lineLimit(2).truncationMode(.middle)
      }
      Spacer()
      Menu {
        actions(vae)
      } label: {
        Image(systemName: "ellipsis.circle")
      }
      .borderlessMenuStyle()
      .fixedSize()
      .accessibilityLabel("Actions for \(vae.name)")
    }
    .contextMenu { actions(vae) }
  }

  private func detail(_ vae: ModelLibrary.VAE) -> String {
    var parts = [vae.file]
    if vae.folder == nil { parts.append("file missing") }
    if !vae.usedBy.isEmpty { parts.append("the own VAE of " + vae.usedBy.prefix(3).formatted(.list(type: .and))) }
    if vae.kind == .found, vae.family == "Unknown" { parts.append("fits no model whose VAE is here") }
    return parts.joined(separator: " · ")
  }

  @ViewBuilder
  private func actions(_ vae: ModelLibrary.VAE) -> some View {
    Button("Rename…", systemImage: "pencil") {
      newName = vae.name
      renaming = vae
    }
    .disabled(vae.kind != .imported || vae.registryFolder == nil)
    .help(vae.kind == .imported ? "Change the name the VAE setting shows" : "Only VAEs Atelier imported have a name of their own")
    #if os(macOS)
      Button("Show in Finder", systemImage: "folder") { library.reveal(vae.file) }
        .disabled(vae.folder == nil)
    #endif
    Divider()
    Button("Move to Trash…", systemImage: "trash", role: .destructive) { trashing = vae }
      .disabled(library.trashProblem(vae) != nil)
      .help(library.trashProblem(vae) ?? "Move the file to the Trash")
  }
}
