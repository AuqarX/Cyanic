// CodaChain port for Cyanic — adapted from Coda 0.1.7 (commit 1e8deb6).
// Source: Sources/Coda/Core/Player/Streaming/Playback/Helpers/PlayerQueueEntries.swift
// Port notes: top-level types renamed with the CodaChain prefix so the new
// chain coexists with Cyanic's existing player until integration removes it.
// Original attribution below is preserved verbatim.
//
//
//  Created by Dimitrios Chatzieleftheriou on 04/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

enum CodaChainPlayerQueueType {
    case upcoming
    case buffering
}

/// Handles the buffering and upcoming upcoming `AudioEntries`
/// The underlying objects are defined as `CodaChainQueue<CodaChainAudioEntry>`
final class CodaChainPlayerQueueEntries {
    private let lock = CodaChainUnfairLock()
    private var bufferring: CodaChainQueue<CodaChainAudioEntry>
    private var upcoming: CodaChainQueue<CodaChainAudioEntry>

    /// Returns `true` when both underlying entries are empty
    var isEmpty: Bool {
        lock.withLock {
            bufferring.isEmpty && upcoming.isEmpty
        }
    }

    /// Returns the count of both underlying entries
    var count: Int {
        lock.withLock {
            bufferring.count + upcoming.count
        }
    }

    init() {
        bufferring = CodaChainQueue<CodaChainAudioEntry>()
        upcoming = CodaChainQueue<CodaChainAudioEntry>()
    }

    /// Returns an array containing all items in the queue for the specified `type`.
    ///
    /// - Note: This method returns the items in the queue without removing them.
    ///
    /// - Parameter type: A `CodaChainPlayerQueueType` specifying the type of the queue.
    /// - Returns: An array of `CodaChainAudioEntry` objects representing the items in the queue.
    func items(type: CodaChainPlayerQueueType) -> [CodaChainAudioEntry] {
        lock.lock(); defer { lock.unlock() }
        return queue(for: type).items
    }

    /// Adds the `item` to the underlying queue for the specified `type`
    /// - parameter item: An `CodaChainAudioEntry` object to be added
    /// - parameter type: The type fo the underlying queue as expressed by `CodaChainPlayerQueueType`
    func enqueue(item: CodaChainAudioEntry, type: CodaChainPlayerQueueType) {
        lock.lock(); defer { lock.unlock() }
        queue(for: type).enqueue(item: item)
    }

    /// Returns and removes the `item` to the underlying queue for the specified `type`
    /// - parameter item: An `CodaChainAudioEntry` object to be added
    /// - parameter type: The type fo the underlying queue as expressed by `CodaChainPlayerQueueType`
    /// - returns: An `CodaChainAudioEntry` if found
    func dequeue(type: CodaChainPlayerQueueType) -> CodaChainAudioEntry? {
        lock.lock(); defer { lock.unlock() }
        return queue(for: type).dequeue()
    }

    func insert(item: CodaChainAudioEntry, type: CodaChainPlayerQueueType, after afterItem: CodaChainAudioEntry) {
        lock.lock(); defer { lock.unlock() }
        if let indexForAfterItem = queue(for: type).items.firstIndex(of: afterItem) {
            queue(for: .upcoming).insert(item: item, at: indexForAfterItem)
        }
    }

    /// Inserts the `item` at the specified index in the underlying queue for the specified `type`.
    /// - Parameters:
    ///   - item: An `CodaChainAudioEntry` object to be added.
    ///   - type: The type of the underlying queue as expressed by `CodaChainPlayerQueueType`.
    ///   - index: The index at which to insert the item.
    func insert(item: CodaChainAudioEntry, type: CodaChainPlayerQueueType, at index: Int) {
        lock.lock(); defer { lock.unlock() }
        queue(for: type).insert(item: item, at: index)
    }

    /// Removes the item at the specified index from the underlying queue for the specified `type`.
    /// - Parameters:
    ///   - type: The type of the underlying queue as expressed by `CodaChainPlayerQueueType`.
    ///   - index: The index of the item to remove.
    func remove(item: CodaChainAudioEntry, type: CodaChainPlayerQueueType) {
        lock.lock(); defer { lock.unlock() }
        queue(for: type).remove(item: item)
    }

    /// Appends (skips) the `items` to the underlying queue for the specified `type`
    /// - parameter item: An `CodaChainAudioEntry` object to be added
    /// - parameter type: The type fo the underlying queue as expressed by `CodaChainPlayerQueueType`
    func skip(items: [CodaChainAudioEntry], type: CodaChainPlayerQueueType) {
        lock.lock(); defer { lock.unlock() }
        queue(for: type).skip(items: items)
    }

    /// Append (skip) the `item` to the underlying queue for the specified `type`
    /// - parameter item: An `CodaChainAudioEntry` object to be added
    /// - parameter type: The type fo the underlying queue as expressed by `CodaChainPlayerQueueType`
    func skip(item: CodaChainAudioEntry, type: CodaChainPlayerQueueType) {
        lock.lock(); defer { lock.unlock() }
        queue(for: type).skip(item: item)
    }

    func count(for type: CodaChainPlayerQueueType) -> Int {
        lock.lock(); defer { lock.unlock() }
        return queue(for: type).count
    }

    /// Removes all elements from the specified queue type
    func removeAll(for type: CodaChainPlayerQueueType) {
        lock.lock(); defer { lock.unlock() }
        queue(for: type).removeAll()
    }

    /// Removes all elements from all queue type
    func removeAll() {
        lock.lock(); defer { lock.unlock() }
        queue(for: .buffering).removeAll()
        queue(for: .upcoming).removeAll()
    }

    /// Returns an array of `CodaChainAudioEntryId` of both underlying queues
    /// - returns: The newly constructed array of `CodaChainAudioEntryId` objects
    func pendingEntriesId() -> [CodaChainAudioEntryId] {
        lock.lock(); defer { lock.unlock() }
        let upcomingIds = upcoming.map { $0.id }
        let bufferingIds = bufferring.map { $0.id }
        return upcomingIds + bufferingIds
    }

    func requeueBufferingEntries(block: (CodaChainAudioEntry) -> Void) {
        lock.lock(); defer { lock.unlock() }
        let bufferring = queue(for: .buffering)
        bufferring.forEach(block)
        let bufferringItems = bufferring.map { $0 }
        queue(for: .upcoming).skip(items: bufferringItems)
        queue(for: .buffering).removeAll()
    }

    /// - parameter type: A `CodaChainPlayerQueueType`
    /// - returns: The appropriate queue for given type
    private func queue(for type: CodaChainPlayerQueueType) -> CodaChainQueue<CodaChainAudioEntry> {
        switch type {
        case .buffering:
            return bufferring
        case .upcoming:
            return upcoming
        }
    }
}

extension CodaChainPlayerQueueEntries: CustomDebugStringConvertible {
    var debugDescription: String {
        "PlayerQueue upcoming: \(upcoming.count), buffering: \(bufferring.count)"
    }
}
