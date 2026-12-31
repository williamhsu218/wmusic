import Foundation

// MARK: - LibraryViewModel + Startup

extension LibraryViewModel {
    /// Runs the launch sequence the first time the main window appears.
    ///
    /// Closing the window destroys its view tree but not this model, so a
    /// reopened window runs its `.task` again. Repeating the launch there
    /// re-read the saved page and sort over the live ones and reloaded
    /// everything. The work runs in its own task because closing the window
    /// cancels the view's: a launch cut short would otherwise count as done.
    ///
    /// - Returns: `true` when this call ran the sequence, `false` when an
    ///   earlier window already had.
    func runStartupOnce(_ sequence: @escaping @MainActor () async -> Void) async -> Bool {
        if let startupTask {
            await startupTask.value
            return false
        }
        let task = Task { await sequence() }
        self.startupTask = task
        await task.value
        return true
    }
}
