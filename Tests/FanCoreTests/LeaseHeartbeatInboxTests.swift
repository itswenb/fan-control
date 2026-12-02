import Foundation
import Testing
import FanCore

struct LeaseHeartbeatInboxTests {
    @Test func statusCacheReportsItsAgeAndCoalescesRefreshesWhileHardwareIsBlocked() throws {
        let inbox = LeaseHeartbeatInbox()
        inbox.publishFanReply(HelperReply(available: true), at: 10)
        #expect(inbox.fanStatusReply(at: 12)?.statusAge == 2)
        #expect(inbox.fanStatusReply(at: 14)?.stateUnavailable == true)
        #expect(inbox.beginFanStatusRequest())
        #expect(!inbox.beginFanStatusRequest())
        inbox.endFanStatusRequest()
        #expect(inbox.beginFanStatusRequest())
        var alreadyOld = HelperReply(available: true)
        alreadyOld.statusAge = 20
        inbox.publishFanReply(alreadyOld, at: 14)
        #expect(inbox.fanStatusReply(at: 14)?.stateUnavailable == true)
        #expect(inbox.fanStatusReply(at: 15)?.statusAge == 21)
        inbox.close()
        #expect(inbox.fanStatusReply(at: 15) == nil && !inbox.beginFanStatusRequest())
    }

    @Test func newerAutomaticIntentSupersedesOlderDelayedApplyEvenWhenDeliveredOutOfOrder() {
        let inbox = LeaseHeartbeatInbox()
        inbox.recordFanIntent(2)
        inbox.recordFanIntent(1)
        #expect(!inbox.isCurrentFanIntent(1))
        #expect(inbox.isCurrentFanIntent(2))
        inbox.close()
        #expect(!inbox.isCurrentFanIntent(2))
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

    @Test func fanStatusIsInvalidatedWhenMutatingOrClosingTheConnection() throws {
        let inbox = LeaseHeartbeatInbox(), owner = UUID()
        var reply = HelperReply(available: true, status: SessionStatus(owner: owner, policies: [], pendingRecovery: [], message: nil))
        reply.ownsSession = true
        inbox.publishFanReply(reply, at: 10)
        #expect(try #require(inbox.fanStatusReply(at: 12)).status?.owner == owner)
        inbox.invalidateFanReply()
        #expect(inbox.fanStatusReply(at: 12) == nil)
        inbox.publishFanReply(reply, at: 30)
        inbox.close()
        inbox.publishFanReply(reply, at: 31)
        #expect(inbox.fanStatusReply(at: 31) == nil)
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
