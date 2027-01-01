import SwiftUI

struct RemoteFilePickerView: View {
    @EnvironmentObject private var viewModel: AppViewModel
    @Binding var isPresented: Bool
    let initialPath: String
    let onSelect: (RemoteFileEntry) -> Void

    var body: some View {
        NavigationStack {
            Group {
                if !initialPath.isEmpty {
                    files(in: initialPath)
                } else {
                    projectSources
                }
            }
            .navigationTitle("选择电脑文件")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .cancellationAction) {
                    Button("取消") { isPresented = false }
                }
            }
        }
        .id(viewModel.client.cacheScope)
    }

    @ViewBuilder
    private var projectSources: some View {
        let projects = viewModel.agentProjects.filter { !$0.isNoProjectLike }
        if projects.isEmpty {
            ContentUnavailableView("没有项目", systemImage: "folder.badge.questionmark",
                                   description: Text("请先选择一个项目或打开带工作目录的对话。"))
        } else {
            List {
                Section {
                    ForEach(projects) { project in
                        NavigationLink {
                            files(in: project.cwd)
                                .navigationTitle(project.displayName)
                                .navigationBarTitleDisplayMode(.inline)
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "folder")
                                    .foregroundStyle(CloudexTheme.accent)
                                    .frame(width: CloudexTheme.iconSize, height: CloudexTheme.iconSize)
                                    .background(CloudexTheme.selectedFill, in: RoundedRectangle(cornerRadius: 10))
                                    .accessibilityHidden(true)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text(project.displayName).font(.body.weight(.semibold))
                                    Text(project.cwd)
                                        .font(.footnote)
                                        .foregroundStyle(CloudexTheme.secondary)
                                        .lineLimit(2)
                                        .truncationMode(.middle)
                                }
                            }
                            .frame(minHeight: CloudexTheme.actionSize)
                        }
                        .listRowBackground(CloudexTheme.surface)
                    }
                } header: {
                    Text("请先选择一个项目").textCase(nil)
                } footer: {
                    Text("选取附件不会更改对话的工作目录。")
                }
            }
            .scrollContentBackground(.hidden)
            .background(CloudexTheme.homeCanvas)
        }
    }

    private func files(in path: String) -> some View {
        WorkspaceFilesView(rootPath: path) { entry in
            onSelect(entry)
            isPresented = false
        }
    }
}
