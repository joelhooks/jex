import CryptoKit
import UIKit

/// How a capture began. The warm bridge can carry a fixed writing hint,
/// but only an explicit allow at both ends of that job authorizes an upload.
nonisolated struct AstraContext: Codable, Equatable, Sendable {
    enum Source: String, Codable, Sendable, CaseIterable {
        case app, shortcut, keyboard, keyboardAuto, warm, warmAuto, handoff
    }

    let source: Source
    var namedField: Bool?
    var block: AstraStatus?
    var work: AstraWork?
}

/// Keep document IDs inside the extension. Some editors expose ordinary input
/// traits but no document ID. Bind those to one visible keyboard appearance
/// and unchanged traits, and never infer permission from a disconnected proxy.
@MainActor
struct AstraField: Equatable {
    let appearance: UUID
    let document: UUID?
    let keyboard: UIKeyboardType?
    let content: UITextContentType?
    let secure: Bool?
    let block: AstraStatus?
    let work: AstraWork

    init(appearance: UUID, document: UUID?, visible: Bool, fullAccess: Bool,
         secure: Bool?, content: UITextContentType?, keyboard: UIKeyboardType?,
         returnKey: UIReturnKeyType? = nil, lab: AstraDictation = AstraDictation()) {
        self.appearance = appearance
        self.document = document
        self.keyboard = keyboard
        self.content = content
        self.secure = secure
        if !lab.isEnabled || !fullAccess {
            block = .onDevice
        } else if !lab.maySend {
            block = .incognito
        } else if !visible || (document == nil && secure == nil && keyboard == nil && content == nil) {
            block = .fieldChanged
        } else if !AstraDictation.permitsField(fullAccess: fullAccess, secure: secure,
                                                content: content, keyboard: keyboard) {
            block = .protectedField
        } else {
            block = nil
        }
        // iOS exposes editor traits, not a reliable host app identity. Don't
        // infer an app from the document or read any surrounding text.
        if block != nil || lab.work == .off {
            work = .off
        } else if keyboard == .webSearch || returnKey == .search || returnKey == .google || returnKey == .yahoo {
            work = .search
        } else if keyboard == .twitter {
            work = .post
        } else if returnKey == .send {
            work = .message
        } else {
            work = .general
        }
    }
}

/// A manual start and a keyboard auto-start have the same permission rules.
/// Once a job leaves its field it cannot regain permission by switching back.
@MainActor
final class AstraKeyboardRoute {
    private let initial: AstraField
    private var document: UUID?
    private(set) var context: AstraContext
    var permitted: Bool { context.block == nil }

    init(field: AstraField, warm: Bool, automatic: Bool) {
        initial = field
        document = field.document
        context = AstraContext(source: warm ? (automatic ? .warmAuto : .warm)
                                           : (automatic ? .keyboardAuto : .keyboard),
                               namedField: field.document != nil, block: field.block, work: field.work)
    }

    @discardableResult
    func validate(_ field: AstraField?) -> Bool {
        guard permitted else { return false }
        guard let field, field.block == nil, field.appearance == initial.appearance else {
            context.block = field?.block ?? .fieldChanged
            return false
        }
        if let document {
            if document != field.document { context.block = .fieldChanged }
        } else if field.keyboard == initial.keyboard, field.secure == initial.secure, field.content == initial.content {
            // UIKit can name the field after the mic opens. Bind once, then
            // require that exact ID for every subsequent check.
            document = field.document
        } else {
            context.block = .fieldChanged
        }
        return permitted
    }
}

extension AstraDictation {
    /// A URL alone must never enable remote speech. The keyboard records a
    /// one-use permit on an actual Open Jex tap. Handoffs change appearances,
    /// so a return to the keyboard requires the original named document.
    private struct Handoff: Codable {
        let job: String
        let time: TimeInterval
        let match: Data
        var started: Bool
        var work: AstraWork?

        static func match(_ job: String, _ document: UUID) -> Data {
            Data(SHA256.hash(data: Data((job + document.uuidString).utf8)))
        }
    }

    private static let handoffKey = "astra.handoff.v1"
    private var handoff: Handoff? {
        guard let data = defaults?.data(forKey: Self.handoffKey) else { return nil }
        return try? JSONDecoder().decode(Handoff.self, from: data)
    }

    func clearHandoff() {
        defaults?.removeObject(forKey: Self.handoffKey)
    }

    func prepareHandoff(job: String, field: AstraField, now: TimeInterval) {
        clearHandoff()
        guard maySend, field.block == nil, let document = field.document, UUID(uuidString: job) != nil else { return }
        let permit = Handoff(job: job, time: now, match: Handoff.match(job, document), started: false,
                             work: field.work)
        defaults?.set(try? JSONEncoder().encode(permit), forKey: Self.handoffKey)
    }

    func startHandoff(job: String, now: TimeInterval) -> Bool {
        guard maySend, var permit = handoff, permit.job == job, !permit.started,
              (0...KeyboardLaunchRequest.handoffWindow).contains(now - permit.time) else { return false }
        permit.started = true
        defaults?.set(try? JSONEncoder().encode(permit), forKey: Self.handoffKey)
        return true
    }

    var handoffWork: AstraWork { handoff?.work ?? .off }

    func stopHandoff(job: String, field: AstraField, now: TimeInterval) -> Bool {
        guard let permit = handoff, permit.job == job else { return false }
        clearHandoff()
        guard maySend, permit.started, field.block == nil, let document = field.document,
              permitsWork(permit.work ?? .off),
              (0...(KeyboardLaunchRequest.handoffWindow + (permit.work ?? .off).maxSeconds)).contains(now - permit.time)
        else { return false }
        return permit.match == Handoff.match(job, document)
    }
}
