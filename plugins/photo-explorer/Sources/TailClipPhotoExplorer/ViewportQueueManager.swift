import Foundation

public class ViewportQueueManager {
    private var pendingIDs: [Int64] = []
    private let queue = DispatchQueue(label: "com.tailclip.ViewportQueueManager", attributes: .concurrent)

    public var onBatchReady: ([Int64]) -> Void = { _ in }

    public init() {}

    public func enqueue(ids: [Int64]) {
        queue.async(flags: .barrier) {
            for id in ids {
                if let idx = self.pendingIDs.firstIndex(of: id) {
                    self.pendingIDs.remove(at: idx)
                }
                self.pendingIDs.append(id)
            }
        }
    }

    public func setPriorityIDs(_ ids: [Int64]) {
        queue.async(flags: .barrier) {
            self.pendingIDs = ids
            let batchSize = min(20, self.pendingIDs.count)
            let batch = Array(self.pendingIDs.suffix(batchSize).reversed())
            self.pendingIDs.removeLast(batchSize)
            if !batch.isEmpty {
                DispatchQueue.main.async {
                    self.onBatchReady(batch)
                }
            }
        }
    }

    public func removeIDs(_ ids: [Int64]) {
        queue.async(flags: .barrier) {
            self.pendingIDs.removeAll { ids.contains($0) }
        }
    }

    public func popBatch() -> [Int64] {
        return queue.sync(flags: .barrier) {
            let batchSize = min(20, pendingIDs.count)
            let batch = Array(pendingIDs.suffix(batchSize).reversed())
            pendingIDs.removeLast(batchSize)
            return batch
        }
    }

    public func clear() {
        queue.async(flags: .barrier) {
            self.pendingIDs.removeAll()
        }
    }
}
