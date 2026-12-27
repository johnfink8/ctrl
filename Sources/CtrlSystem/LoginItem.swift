import ServiceManagement

/// Whether macOS starts this app when its user logs in.
public enum LoginItem {
    /// Returns why macOS does not do as asked, or nil if it does.
    public static func set(_ on: Bool) -> String? {
        let item = SMAppService.mainApp
        do {
            switch (on, item.status) {
            case (true, .enabled), (false, .notRegistered), (false, .notFound): return nil
            case (true, _): try item.register()
            case (false, _): try item.unregister()
            }
        } catch {
            // Registering fails if the user switched the app off in System Settings, which only they can undo.
            guard on, item.status == .requiresApproval else { return error.localizedDescription }
        }
        guard on, item.status != .enabled else { return nil }
        return item.status == .requiresApproval
            ? "ctrl core is switched off in System Settings > General > Login Items & Extensions."
            : "macOS did not accept ctrl core as a login item."
    }
}
