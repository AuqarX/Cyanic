import Foundation

/// 队列规则纯函数层（Coda 借鉴 #6）：生效序
/// （effectiveOrder）与 Play Next 块（playNextIndices）
/// 的全部顺序规则抽为无状态纯函数——输入当前
/// 顺序状态，输出新顺序状态；PlayerService 只做
/// 状态应用与副作用（起播、持久化、预解析、反馈）。
/// 随机类规则以 RandomNumberGenerator 注入，
/// 自检可用确定性种子复现。
enum PlaybackQueuePlan {

    // MARK: - Play Next 插入

    /// 把新曲目下标插入 Play Next 块：默认 LIFO
    /// （落在当前曲之后一位，后插入者先播，批内
    /// 保持原序）；afterExistingBlock 时落到整块
    /// 之后（相似歌曲电台不抢占用户显式 Play Next）。
    static func insertPlayNext(
        order: [Int],
        block: [Int],
        currentIndex: Int,
        newIndices: [Int],
        afterExistingBlock: Bool
    ) -> (order: [Int], block: [Int]) {
        guard !newIndices.isEmpty else { return (order, block) }
        var order = order
        var block = block
        if afterExistingBlock {
            let insertPosition = min(
                max(currentIndex + 1, 0) + block.count,
                order.count
            )
            order.insert(contentsOf: newIndices, at: insertPosition)
            block.append(contentsOf: newIndices)
        } else {
            let insertPosition = min(max(currentIndex + 1, 0), order.count)
            order.insert(contentsOf: newIndices, at: insertPosition)
            block.insert(contentsOf: newIndices, at: 0)
        }
        return (order, block)
    }

    /// 队列内行「下一首播放」移动语义：把生效序
    /// position 处的待播出现位置移到当前曲之后
    /// 一位，成为块首；当前行/已播行/已是下一首
    /// 的行返回 nil（不动作）。
    static func moveToPlayNext(
        order: [Int],
        block: [Int],
        currentIndex: Int,
        position: Int
    ) -> (order: [Int], block: [Int])? {
        guard order.indices.contains(position),
              position > currentIndex + 1 else { return nil }
        var order = order
        var block = block
        let queueIndex = order[position]
        order.remove(at: position)
        order.insert(queueIndex, at: currentIndex + 1)
        block.removeAll { $0 == queueIndex }
        block.insert(queueIndex, at: 0)
        return (order, block)
    }

    // MARK: - 待播段拖动重排

    /// 待播段内拖动重排：fromOffsets/toOffset 为
    /// 待播段内下标；重排后 Play Next 块按新段序
    /// 重排（块成员不变、顺序随段）。
    static func moveUpcoming(
        order: [Int],
        block: [Int],
        currentIndex: Int,
        fromOffsets: IndexSet,
        toOffset: Int
    ) -> (order: [Int], block: [Int])? {
        guard currentIndex >= 0, currentIndex + 1 < order.count else { return nil }
        var segment = Array(order[(currentIndex + 1)...])
        guard !segment.isEmpty else { return nil }
        let moving = fromOffsets.sorted().map { segment[$0] }
        guard !moving.isEmpty else { return nil }
        for index in fromOffsets.sorted(by: >) {
            segment.remove(at: index)
        }
        let removed = fromOffsets.filter { $0 < toOffset }.count
        let target = min(max(toOffset - removed, 0), segment.count)
        segment.insert(contentsOf: moving, at: target)
        let newOrder = Array(order[...currentIndex]) + segment
        var newBlock = block
        if !block.isEmpty {
            let blockSet = Set(block)
            newBlock = segment.filter { blockSet.contains($0) }
        }
        return (newOrder, newBlock)
    }

    // MARK: - 全量队列拖动重排（fix232）

    /// 全量列表拖动重排：已播行、当前行与待播行
    /// 均可拖起、落点不限段。当前曲下标跟随其
    /// 出现位置移动（播放不中断、下一首按新位置
    /// 之后取）；已播行拖入待播段即重新排入待播，
    /// 待播行拖入已播段即移出待播。Play Next 块
    /// 只保留重排后仍在当前曲之后的成员、顺序随
    /// 新生效序（拖入已播段的块成员离开块，拖入
    /// 待播段的普通行不入块）。fromOffsets/toOffset
    /// 为全量生效序下标（List onMove 口径）。
    static func moveEntries(
        order: [Int],
        block: [Int],
        currentIndex: Int,
        fromOffsets: IndexSet,
        toOffset: Int
    ) -> (order: [Int], block: [Int], currentIndex: Int)? {
        guard order.indices.contains(currentIndex),
              !fromOffsets.isEmpty,
              fromOffsets.allSatisfy({ order.indices.contains($0) }),
              toOffset >= 0, toOffset <= order.count else { return nil }
        let currentQueueIndex = order[currentIndex]
        var order = order
        let moving = fromOffsets.sorted().map { order[$0] }
        for index in fromOffsets.sorted(by: >) {
            order.remove(at: index)
        }
        let removed = fromOffsets.filter { $0 < toOffset }.count
        let target = min(max(toOffset - removed, 0), order.count)
        order.insert(contentsOf: moving, at: target)
        guard let newCurrentIndex = order.firstIndex(of: currentQueueIndex)
        else { return nil }
        let blockSet = Set(block)
        let newBlock = order.enumerated()
            .filter { $0.offset > newCurrentIndex && blockSet.contains($0.element) }
            .map(\.element)
        return (order, newBlock, newCurrentIndex)
    }

    // MARK: - 跳播

    /// 点播生效序 position 处的规划：点中块内条目
    /// 时原地起播（块内被跳过的条目留作已播段）；
    /// 点中块外行时把待播块整体移到该行之后。
    /// 返回新顺序与实际起播位置；目标不存在返回 nil。
    static func jumpPlan(
        order: [Int],
        block: [Int],
        position: Int
    ) -> (order: [Int], targetPosition: Int)? {
        guard order.indices.contains(position) else { return nil }
        let targetQueueIndex = order[position]
        if block.contains(targetQueueIndex) || block.isEmpty {
            return (order, position)
        }
        var order = order.filter { !block.contains($0) }
        guard let basePosition = order.firstIndex(of: targetQueueIndex) else { return nil }
        order.insert(contentsOf: block, at: basePosition + 1)
        return (order, basePosition)
    }

    /// 起播后修剪 Play Next 块：位置在起播位及
    /// 之前的块成员（已被到达或越过）与已不在
    /// 生效序中的成员离开待播块。
    static func prunedBlock(
        order: [Int],
        block: [Int],
        startedPosition: Int
    ) -> [Int] {
        block.filter { queueIndex in
            guard let entryPosition = order.firstIndex(of: queueIndex) else {
                return false
            }
            return entryPosition > startedPosition
        }
    }

    // MARK: - 删除与重映射

    /// 删除队列条目后的下标重映射：生效序与块
    /// 移除被删下标，其余下标按被删计数前移。
    static func removingEntries(
        order: [Int],
        block: [Int],
        removed: Set<Int>
    ) -> (order: [Int], block: [Int]) {
        func remap(_ index: Int) -> Int {
            index - removed.filter { $0 < index }.count
        }
        return (
            order.filter { !removed.contains($0) }.map(remap),
            block.filter { !removed.contains($0) }.map(remap)
        )
    }

    // MARK: - 追加与随机周期

    /// 追加一批新下标到生效序尾部（随机开启时
    /// 批内洗牌，与自动续播同口径）。
    static func appendedOrder<R: RandomNumberGenerator>(
        order: [Int],
        base: Int,
        count: Int,
        shuffle: Bool,
        using generator: inout R
    ) -> [Int] {
        var newIndices = Array(base..<(base + count))
        if shuffle { newIndices.shuffle(using: &generator) }
        return order + newIndices
    }

    /// 下一随机周期：新排列的首曲不与上一周期
    /// 末曲相同（队列多于一首时）。
    static func cycleOrder<R: RandomNumberGenerator>(
        queueCount: Int,
        lastPlayed: Int?,
        using generator: inout R
    ) -> [Int] {
        var order = Array(0..<queueCount).shuffled(using: &generator)
        if order.count > 1, let lastPlayed, order.first == lastPlayed {
            order.swapAt(0, 1)
        }
        return order
    }

    // MARK: - 推进决策

    enum NextDecision: Equatable {
        /// 起播指定生效位置。
        case start(position: Int)
        /// 队尾回绕到首位（reshuffle 时先换新周期序）。
        case wrap(reshuffle: Bool)
        /// 队列结束（repeat off 且无自动续播接管）。
        case endOfQueue
        /// 无可推进（空队列/无当前位）。
        case none
    }

    /// 曲末/手动下一首的顺序决策：副作用（自动
    /// 续播取歌、结束停播、反馈）由服务层执行。
    static func nextDecision(
        orderCount: Int,
        currentIndex: Int,
        repeatMode: RepeatMode,
        shuffleEnabled: Bool
    ) -> NextDecision {
        guard orderCount > 0, currentIndex >= 0 else { return .none }
        let nextPosition = currentIndex + 1
        if nextPosition < orderCount {
            return .start(position: nextPosition)
        }
        switch repeatMode {
        case .off:
            return .endOfQueue
        case .all:
            return .wrap(reshuffle: shuffleEnabled)
        case .one:
            return .wrap(reshuffle: false)
        }
    }

    // MARK: - 自检

    /// 确定性种子自检（单测式）：覆盖插入 LIFO/
    /// 电台落点、移动、拖动、跳播块内/块外、修剪、
    /// 删除重映射、追加洗牌、周期首曲避让、推进
    /// 决策九组规则，返回通过计数。启动时跑一次
    /// 并记诊断日志，真机可核对计数。
    static func runSelfChecks() -> (passed: Int, total: Int) {
        var passed = 0
        var total = 0
        func check(_ condition: Bool) {
            total += 1
            if condition { passed += 1 }
        }

        // Play Next LIFO：后插入者先播、批内保序。
        var result = insertPlayNext(order: [0, 1, 2], block: [], currentIndex: 0,
                                    newIndices: [3, 4], afterExistingBlock: false)
        check(result.order == [0, 3, 4, 1, 2] && result.block == [3, 4])
        result = insertPlayNext(order: result.order, block: result.block, currentIndex: 0,
                                newIndices: [5], afterExistingBlock: false)
        check(result.order == [0, 5, 3, 4, 1, 2] && result.block == [5, 3, 4])
        // 电台落点：整块之后。
        result = insertPlayNext(order: result.order, block: result.block, currentIndex: 0,
                                newIndices: [6], afterExistingBlock: true)
        check(result.order == [0, 5, 3, 4, 6, 1, 2] && result.block == [5, 3, 4, 6])
        // 空插入不变。
        result = insertPlayNext(order: [0], block: [], currentIndex: 0,
                                newIndices: [], afterExistingBlock: false)
        check(result.order == [0] && result.block == [])

        // 移动到下一首：块首轮换与守卫。
        let moved = moveToPlayNext(order: [0, 5, 3, 4, 6, 1, 2], block: [5, 3, 4, 6],
                                   currentIndex: 0, position: 4)
        check(moved?.order == [0, 6, 5, 3, 4, 1, 2] && moved?.block == [6, 5, 3, 4])
        check(moveToPlayNext(order: [0, 1, 2], block: [], currentIndex: 0, position: 1) == nil)
        check(moveToPlayNext(order: [0, 1, 2], block: [], currentIndex: 1, position: 0) == nil)

        // 待播段拖动：段内移动与块序跟随。
        let dragged = moveUpcoming(order: [0, 5, 3, 4, 1], block: [5, 3, 4],
                                   currentIndex: 0, fromOffsets: IndexSet(integer: 3), toOffset: 0)
        check(dragged?.order == [0, 1, 5, 3, 4] && dragged?.block == [5, 3, 4])
        let draggedBlock = moveUpcoming(order: [0, 5, 3, 4, 1], block: [5, 3, 4],
                                        currentIndex: 0, fromOffsets: IndexSet(integer: 2), toOffset: 0)
        check(draggedBlock?.order == [0, 4, 5, 3, 1] && draggedBlock?.block == [4, 5, 3])

        // fix232 全量拖动：已播行拖到下一首位重新
        // 排入待播、当前行拖动下标跟随、待播块行
        // 拖入已播段离块、越界守卫。
        let playedToNext = moveEntries(order: [0, 1, 2, 3], block: [],
                                       currentIndex: 2,
                                       fromOffsets: IndexSet(integer: 0),
                                       toOffset: 3)
        check(playedToNext?.order == [1, 2, 0, 3]
              && playedToNext?.currentIndex == 1)
        let currentDragged = moveEntries(order: [0, 1, 2, 3], block: [],
                                         currentIndex: 1,
                                         fromOffsets: IndexSet(integer: 1),
                                         toOffset: 4)
        check(currentDragged?.order == [0, 2, 3, 1]
              && currentDragged?.currentIndex == 3)
        let upcomingToPlayed = moveEntries(order: [0, 5, 3, 4, 1],
                                           block: [5, 3, 4],
                                           currentIndex: 0,
                                           fromOffsets: IndexSet(integer: 1),
                                           toOffset: 0)
        check(upcomingToPlayed?.order == [5, 0, 3, 4, 1]
              && upcomingToPlayed?.currentIndex == 1
              && upcomingToPlayed?.block == [3, 4])
        check(moveEntries(order: [0, 1], block: [], currentIndex: 5,
                          fromOffsets: IndexSet(integer: 0),
                          toOffset: 1) == nil)

        // 跳播：块内原地、块外移块、目标缺失。
        let jumpIn = jumpPlan(order: [0, 5, 3, 4, 1], block: [5, 3, 4], position: 2)
        check(jumpIn?.order == [0, 5, 3, 4, 1] && jumpIn?.targetPosition == 2)
        let jumpOut = jumpPlan(order: [0, 5, 3, 4, 1, 2], block: [5, 3, 4], position: 5)
        check(jumpOut?.order == [0, 1, 2, 5, 3, 4] && jumpOut?.targetPosition == 2)
        check(jumpPlan(order: [0, 1], block: [], position: 5) == nil)

        // 块修剪：起播位及之前离开块、失踪成员离开。
        check(prunedBlock(order: [0, 5, 3, 4, 1], block: [5, 3, 4], startedPosition: 2) == [4])
        check(prunedBlock(order: [0, 1], block: [9], startedPosition: 0) == [])

        // 删除重映射。
        let removed = removingEntries(order: [0, 5, 3, 4, 1, 2], block: [5, 3, 4], removed: [3, 5])
        check(removed.order == [0, 3, 1, 2] && removed.block == [3])

        // 追加与洗牌（种子确定性：只验集合与长度）。
        var rng = SeededGenerator(seed: 42)
        let appended = appendedOrder(order: [0, 1], base: 2, count: 3, shuffle: true, using: &rng)
        check(appended.count == 5 && Set(appended) == Set([0, 1, 2, 3, 4]))
        var rng2 = SeededGenerator(seed: 42)
        check(appendedOrder(order: [0, 1], base: 2, count: 3, shuffle: false, using: &rng2) == [0, 1, 2, 3, 4])

        // 周期序：首曲避让上周期末曲、为全排列。
        var rng3 = SeededGenerator(seed: 7)
        let cycle = cycleOrder(queueCount: 5, lastPlayed: 2, using: &rng3)
        check(Set(cycle) == Set([0, 1, 2, 3, 4]) && cycle.first != 2)
        var rng4 = SeededGenerator(seed: 7)
        check(cycleOrder(queueCount: 1, lastPlayed: 0, using: &rng4) == [0])

        // 推进决策四象限。
        check(nextDecision(orderCount: 3, currentIndex: 0, repeatMode: .off, shuffleEnabled: false) == .start(position: 1))
        check(nextDecision(orderCount: 3, currentIndex: 2, repeatMode: .off, shuffleEnabled: false) == .endOfQueue)
        check(nextDecision(orderCount: 3, currentIndex: 2, repeatMode: .all, shuffleEnabled: true) == .wrap(reshuffle: true))
        check(nextDecision(orderCount: 3, currentIndex: 2, repeatMode: .one, shuffleEnabled: true) == .wrap(reshuffle: false))
        check(nextDecision(orderCount: 0, currentIndex: -1, repeatMode: .all, shuffleEnabled: false) == .none)

        // fix194 列表循环续播语义：队尾预取追加后，
        // 旧队尾的推进决策由 wrap 变 start（新歌接
        // 在旧队尾之后），回绕只在新队尾发生；随机
        // +列表循环追加集合保全且新队尾仍 wrap 重洗。
        var rng5 = SeededGenerator(seed: 11)
        let extended = appendedOrder(order: [0, 1, 2], base: 3, count: 2, shuffle: false, using: &rng5)
        check(extended == [0, 1, 2, 3, 4])
        check(nextDecision(orderCount: extended.count, currentIndex: 2, repeatMode: .all, shuffleEnabled: false) == .start(position: 3))
        check(nextDecision(orderCount: extended.count, currentIndex: 4, repeatMode: .all, shuffleEnabled: false) == .wrap(reshuffle: false))
        var rng6 = SeededGenerator(seed: 11)
        let extendedShuffled = appendedOrder(order: [2, 0, 1], base: 3, count: 2, shuffle: true, using: &rng6)
        check(extendedShuffled.count == 5 && Set(extendedShuffled) == Set([0, 1, 2, 3, 4]))
        check(nextDecision(orderCount: extendedShuffled.count, currentIndex: 4, repeatMode: .all, shuffleEnabled: true) == .wrap(reshuffle: true))

        return (passed, total)
    }

    /// 自检用确定性随机源（LCG）。
    struct SeededGenerator: RandomNumberGenerator {
        var state: UInt64
        init(seed: UInt64) { state = seed }
        mutating func next() -> UInt64 {
            state = state &* 6364136223846793005 &+ 1442695040888963407
            return state >> 33
        }
    }
}
