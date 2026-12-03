import Foundation
import Testing
import FanCore

struct LeaseHeartbeatInboxTests {
    @Test func statusReadsKeepTheOriginalAgeUntilTheWorkerPublishes() {
        let cache = FanStatusCache(), client = UUID()
        #expect(cache.reply(for: client, at: 10).stateUnavailable == true)
        cache.publish(HelperReply(available: true), at: 10)
        let warm = cache.reply(for: client, at: 12)
        #expect(warm.statusAge == 2 && warm.available)
        #expect(cache.reply(for: client, at: 14).stateUnavailable == true)
        #expect(cache.reply(for: client, at: 15).statusAge == 5)
        cache.publish(HelperReply(available: true), at: 15)
        #expect(cache.reply(for: client, at: 15).statusAge == 0)
        #expect(cache.reply(for: client, at: 15).available)
    }

    @Test func newerAutomaticIntentSupersedesOlderDelayedApplyEvenWhenDeliveredOutOfOrder() {
        let inbox = LeaseHeartbeatInbox()
        inbox.recordFanIntent(2)
        inbox.recordFanIntent(1)
        #expect(!inbox.isCurrentFanIntent(1))
        #expect(inbox.isCurrentFanIntent(2))
        inbox.completeFanCommand(FanCommandReceipt(sequence: 2, outcome: .released))
        inbox.completeFanCommand(FanCommandReceipt(sequence: 1, outcome: .applied))
        #expect(inbox.lastFanCommand == FanCommandReceipt(sequence: 2, outcome: .released))
        inbox.close()
        #expect(!inbox.isCurrentFanIntent(2))
        #expect(inbox.lastFanCommand == nil)
    }

    @Test func sleepHeartbeatArrivalTimeIsMonotonicAndClosesWithConnection() {
        let inbox = LeaseHeartbeatInbox()
        inbox.recordSleepHeartbeat(at: 12)
        inbox.recordSleepHeartbeat(at: 10)
        #expect(inbox.latestSleepHeartbeat == 12)
        inbox.close()
        inbox.recordSleepHeartbeat(at: 20)
        #expect(!inbox.isOpen && inbox.latestSleepHeartbeat == nil)
    }

    @Test func onePublishedStatusIsProjectedForEachClient() {
        let cache = FanStatusCache(), owner = UUID()
        let reply = HelperReply(available: true, status: SessionStatus(owner: owner, policies: [], pendingRecovery: [], message: nil))
        cache.publish(reply, at: 10)
        #expect(cache.reply(for: owner, at: 12).ownsSession)
        let other = cache.reply(for: UUID(), at: 12)
        #expect(!other.ownsSession && !other.available && other.status?.owner == owner)
    }

    @Test func sleepHeartbeatCacheExpiresAndCannotSurviveConnectionClose() {
        let inbox = LeaseHeartbeatInbox(), client = UUID()
        var reply = HelperReply(available: false)
        reply.sleepStatus = SleepInhibitionStatus(available: true, owner: client, active: true)
        reply.ownsSession = true
        inbox.publishSleepReply(reply, at: 10)
        #expect(inbox.recentSleepReply(at: 16)?.sleepStatus?.owner == client)
        #expect(inbox.recentSleepReply(at: 25.01) == nil)
        inbox.invalidateSleepReply()
        #expect(inbox.recentSleepReply(at: 16) == nil)
        inbox.publishSleepReply(reply, at: 20)
        inbox.close()
        #expect(inbox.recentSleepReply(at: 20) == nil)
    }
}
