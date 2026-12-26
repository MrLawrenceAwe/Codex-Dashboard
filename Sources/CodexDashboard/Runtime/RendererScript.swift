import Foundation

enum RendererScript {
    static let destroy = """
    (() => { window.__codexDashboard?.destroy?.(); return typeof window.__codexDashboard === 'undefined'; })()
    """

    static let openChatOverview = """
    (() => { window.__codexDashboard?.openChatOverview?.(); return true; })()
    """

    static func hasActiveSpeechInput(contractSource: String) -> String {
        """
        (() => {
          \(contractSource)
          return codexUIContracts.hasActiveSpeechInput();
        })()
        """
    }

    static func openThread(_ threadID: String) -> String? {
        guard
            let data = try? JSONSerialization.data(withJSONObject: threadID, options: .fragmentsAllowed),
            let encodedThreadID = String(data: data, encoding: .utf8)
        else { return nil }
        return """
        (() => {
          if (window.__codexDashboard?.isOpen?.()) return false;
          window.dispatchEvent(new MessageEvent('message', {
            data: { type: 'navigate-to-route', path: `/local/${encodeURIComponent(\(encodedThreadID))}` },
            source: null,
          }));
          return true;
        })()
        """
    }

    static func deliverThreads(_ threads: [RendererThread]) throws -> String {
        let json = try encodeJSON(threads)
        return """
        (() => {
          const dashboard = window.__codexDashboard;
          return dashboard?.applyThreads?.(\(json)) === true;
        })()
        """
    }

    static func deliverProjects(_ projects: [RendererProject]) throws -> String {
        "window.__codexDashboard?.applyProjects?.(\(try encodeJSON(projects))) === true"
    }

    static func deliverThreadChanges(_ threads: [RendererThread], since previous: [RendererThread]) throws -> String {
        struct Changes: Encodable {
            let updatedThreads: [RendererThread]
            let orderedIDs: [String]?
        }
        let previousByID = Dictionary(previous.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        let ids = threads.map(\.id)
        let changes = Changes(
            updatedThreads: threads.filter { previousByID[$0.id] != $0 },
            orderedIDs: ids == previous.map(\.id) ? nil : ids
        )
        return "window.__codexDashboard?.applyThreadChanges?.(\(try encodeJSON(changes))) === true"
    }

    static func deliverAccountPopover(_ snapshot: AccountPopoverSnapshot?) throws -> String {
        let json = try encodeJSON(snapshot)
        return "(() => window.__codexDashboard?.applyAccountPopoverSnapshot?.(\(json)) === true)()"
    }

    static let accountPopoverUnavailable = "__codexDashboardUnavailable__"
    static let reviewActionPending = "__codexDashboardReviewPending__"
    static let pollRendererActions = """
    (() => {
      const api = window.__codexDashboard;
      const account = api?.readQueuedAccountPopoverAction?.();
      if (account === 'null' && api.pendingReviewAction?.()) return '\(reviewActionPending)';
      return account ?? '\(accountPopoverUnavailable)';
    })()
    """

    static func acknowledgeAccountPopoverAction(_ action: AccountPopoverAction) throws -> String {
        "window.__codexDashboard?.acknowledgeAccountPopoverAction?.(\(try encodeJSON(action.requestID))) === true"
    }

    static func completeAccountPopoverAction(_ action: AccountPopoverAction, snapshot: AccountPopoverSnapshot) throws -> String {
        "window.__codexDashboard?.completeAccountPopoverAction?.(\(try encodeJSON(action.requestID)), \(try encodeJSON(snapshot))) === true"
    }

    static let exportPromptLibrary = "window.__codexDashboard?.exportPromptLibrary?.() ?? null"

    static let exportPendingPromptLibrary =
        "window.__codexDashboard?.exportPendingPromptLibrary?.() ?? null"

    static let discardPendingPromptLibrary =
        "window.__codexDashboard?.discardPendingPromptLibrary?.() === true"

    static func deliverPromptLibrary(_ library: PromptLibraryDocument) throws -> String {
        let json = try encodeJSON(library)
        return """
        (() => window.__codexDashboard?.applyPromptLibrary?.(\(json)) === true)()
        """
    }

    static func acknowledgePendingPromptLibrary(_ library: PromptLibraryDocument) throws -> String {
        let json = try encodeJSON(library)
        return "(() => window.__codexDashboard?.acknowledgePendingPromptLibrary?.(\(json)) === true)()"
    }

    static let pendingReviewAction = "window.__codexDashboard?.pendingReviewAction?.() ?? null"

    static func deliverReviewPageSnapshot(_ snapshot: ReviewPageSnapshot) throws -> String {
        "window.__codexDashboard?.applyReviewPageSnapshot?.(\(try encodeJSON(snapshot))) === true"
    }

    static func appServerRequest(method: String, params: [String: Any]) throws -> String {
        let request = try JSONSerialization.data(
            withJSONObject: ["method": method, "params": params],
            options: [.sortedKeys]
        )
        return "window.__codexDashboard?.requestAppServer?.(\(String(decoding: request, as: UTF8.self)))"
    }

    private static func encodeJSON(_ value: some Encodable) throws -> String {
        String(decoding: try JSONEncoder().encode(value), as: UTF8.self)
    }
}
