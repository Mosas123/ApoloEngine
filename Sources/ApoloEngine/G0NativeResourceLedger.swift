#if DEBUG
import Foundation

/// Counts top-level handles at Apolo's ownership boundaries, not every
/// allocation inside FFmpeg. Never dereferences or logs a stored address.
/// A custom AVIO buffer/retain slot is keyed by its AVIO context because
/// FFmpeg is allowed to replace the buffer address. No retention of objects.
final class G0NativeResourceLedger: @unchecked Sendable {
    enum Kind: String, CaseIterable, Sendable {
        case format, codec, packet, frame, resampler, avio, avioBuffer, streamRetain
    }

    struct Count: Sendable {
        var acquired = 0
        var released = 0
        var live = Set<UInt>()
    }

    struct Snapshot: Sendable {
        let counts: [Kind: Count]
        let duplicates: Int
        let unmatched: Int

        func count(_ kind: Kind) -> Count { counts[kind] ?? Count() }

        var fields: String {
            Kind.allCases.map { kind in
                let c = count(kind)
                return "\(kind.rawValue)=\(c.acquired)/\(c.released)/\(c.live.count)"
            }.joined(separator: " ") + " duplicates=\(duplicates) unmatched=\(unmatched)"
        }
    }

    static let shared = G0NativeResourceLedger()
    private let lock = NSLock()
    private var enabled = false
    private var counts: [Kind: Count] = [:]
    private var duplicates = 0
    private var unmatched = 0

    // Test capture scopes must not overlap. Do not reset an active session.
    func begin() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !enabled else { return false }
        counts.removeAll()
        duplicates = 0
        unmatched = 0
        enabled = true
        return true
    }

    func end() {
        lock.lock()
        enabled = false
        lock.unlock()
    }

    func acquire(_ kind: Kind, _ key: UInt) {
        lock.lock()
        defer { lock.unlock() }
        guard enabled else { return }
        var c = counts[kind] ?? Count()
        if c.live.insert(key).inserted {
            c.acquired += 1
        } else {
            duplicates += 1
        }
        counts[kind] = c
    }

    // avformat_open_input may update the caller's pointer. Preserve the
    // ownership count if a successful open returns a different address.
    func rekey(_ kind: Kind, from old: UInt, to new: UInt) {
        guard old != new else { return }
        lock.lock()
        defer { lock.unlock() }
        guard enabled else { return }
        var c = counts[kind] ?? Count()
        guard c.live.contains(old) else {
            unmatched += 1
            return
        }
        guard !c.live.contains(new) else {
            duplicates += 1
            return
        }
        c.live.remove(old)
        c.live.insert(new)
        counts[kind] = c
    }

    func release(_ kind: Kind, _ key: UInt) {
        lock.lock()
        defer { lock.unlock() }
        guard enabled else { return }
        var c = counts[kind] ?? Count()
        if c.live.remove(key) != nil {
            c.released += 1
        } else {
            unmatched += 1
        }
        counts[kind] = c
    }

    func snapshot() -> Snapshot {
        lock.lock()
        defer { lock.unlock() }
        return Snapshot(counts: counts, duplicates: duplicates, unmatched: unmatched)
    }
}
#endif
