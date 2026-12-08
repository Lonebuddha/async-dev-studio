import StudioKernel
import StudioPresentation

final class WorkspaceModelTests {
    @MainActor func testCreateSelectsNewProjectAndClosesForm() async throws {
        let model = WorkspaceModel(kernel: try ProjectKernel(store: TestStore()))
        model.beginCreatingProject()
        model.draftName = "Portal"
        model.createProject()
        try expectEqual(model.projects.map(\.name), ["Portal"])
        try expectEqual(model.selectedProjectID, model.projects.first?.id)
        try expectFalse(model.isCreatingProject)
    }

    @MainActor func testCancelCreatesNothingAndClearsDraftOnNextAttempt() async throws {
        let model = WorkspaceModel(kernel: try ProjectKernel(store: TestStore()))
        model.beginCreatingProject()
        model.draftName = "Unfinished"
        model.cancelCreatingProject()
        try expectTrue(model.projects.isEmpty)
        model.beginCreatingProject()
        try expectEqual(model.draftName, "")
        try expectNil(model.creationError)
    }

    @MainActor func testInvalidNameKeepsFormOpenAndShowsError() async throws {
        let model = WorkspaceModel(kernel: try ProjectKernel(store: TestStore()))
        model.beginCreatingProject()
        model.draftName = " \n"
        model.createProject()
        try expectTrue(model.isCreatingProject)
        try expectTrue(model.projects.isEmpty)
        try expectNil(model.selectedProjectID)
        try expectNotNil(model.creationError)
    }

    @MainActor func testCreateRetriesWithValidDefaultFolder() throws {
        let store = TestStore()
        let model = WorkspaceModel(kernel: try ProjectKernel(store: store))
        model.beginCreatingProject()
        model.draftName = "With folder"
        model.draftDefaultFolder = "relative/path"
        model.createProject()
        try expectTrue(model.isCreatingProject)
        try expectTrue(store.projects.isEmpty)
        try expectNotNil(model.creationError)

        model.draftDefaultFolder = "  /tmp  "
        model.createProject()
        try expectEqual(store.projects.first?.defaultFolder, "/tmp")
        try expectEqual(model.selectedProject?.defaultFolder, "/tmp")
        try expectFalse(model.isCreatingProject)
        model.beginCreatingProject()
        try expectEqual(model.draftDefaultFolder, "")
    }

    @MainActor func testFailedSaveKeepsDraftAndAllowsRetry() async throws {
        let store = TestStore()
        let model = WorkspaceModel(kernel: try ProjectKernel(store: store))
        model.beginCreatingProject()
        model.draftName = "Portal"
        store.failSave = true
        model.createProject()
        try expectTrue(model.isCreatingProject)
        try expectEqual(model.draftName, "Portal")
        try expectTrue(model.projects.isEmpty)
        try expectNotNil(model.creationError)
        store.failSave = false
        model.createProject()
        try expectFalse(model.isCreatingProject)
        try expectNil(model.creationError)
        try expectEqual(model.projects.count, 1)
    }

    @MainActor func testTemporaryTabsAreScopedToTheirProjectAndNeverSaved() throws {
        let store = TestStore()
        let first = Project(name: "First")
        let second = Project(name: "Second")
        store.projects = [first, second]
        let model = WorkspaceModel(kernel: try ProjectKernel(store: store))
        let editor = AppInstance(appTypeID: "editor", name: "Text Editor", configuration: .init())

        model.openTemporaryInstance(editor, projectID: first.id)
        try expectEqual(model.openInstances, [editor])
        try expectEqual(model.selectedInstanceID, editor.id)
        try expectEqual(store.projects, [first, second])
        model.selectedProjectID = second.id
        try expectTrue(model.openInstances.isEmpty)
        model.openInstance(editor.id)
        try expectEqual(model.selectedProjectID, first.id)
        model.closeInstance(editor.id)
        try expectTrue(model.instances(in: first).isEmpty)
        try expectNil(model.selectedInstanceID)
    }
}

private final class TestStore: ProjectStore {
    var projects: [Project] = []
    var failSave = false
    func load() throws -> [Project] { projects }
    func save(_ projects: [Project]) throws {
        if failSave { throw Failure.storage }
        self.projects = projects
    }
    private enum Failure: Error { case storage }
}
