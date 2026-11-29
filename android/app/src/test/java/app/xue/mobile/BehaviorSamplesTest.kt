package app.xue.mobile

import app.xue.mobile.core.Approval
import app.xue.mobile.core.Delivery
import app.xue.mobile.core.ExecutionDecisions
import app.xue.mobile.core.NextStep
import app.xue.mobile.core.ObservationFailure
import app.xue.mobile.core.ObservationSnapshot
import app.xue.mobile.core.ObservationSource
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test

/**
 * The five behavior samples required by plan §5: 确定未发送、发送未知、读取失败、
 * 审批拒绝、取消. Semantics must match the Swift XueCore checks.
 */
class BehaviorSamplesTest {

    @Test
    fun determinedNotSentMayBeRetriedAfterReobservation() {
        assertEquals(NextStep.REOBSERVE_AND_REAUTHORIZE, ExecutionDecisions.nextStepAfter(Delivery.NOT_SENT))
    }

    @Test
    fun unknownDeliveryIsNeverAutomaticallyResent() {
        assertEquals(NextStep.STOP_NO_RESEND, ExecutionDecisions.nextStepAfter(Delivery.UNKNOWN))
        assertEquals(NextStep.VERIFY_GOAL_WITH_NEW_OBSERVATION, ExecutionDecisions.nextStepAfter(Delivery.SENT))
    }

    @Test
    fun readFailureIsDistinctFromEmptyAndUnsupported() {
        val failed = ObservationFailure.Failed(ObservationSource.ACCESSIBILITY_TREE, "service closed")
        val empty = ObservationFailure.Empty(ObservationSource.ACCESSIBILITY_TREE)
        val unsupported = ObservationFailure.Unsupported
        assertFalse(failed == empty)
        assertFalse(empty == unsupported)
        assertTrue(failed is ObservationFailure.Failed)
    }

    @Test
    fun approvalIsRejectedWhenTargetOrObservationChanges() {
        val approval = Approval(
            actionId = "tap:confirm",
            deviceID = "phone-1",
            targetAppID = "shop",
            observationRevision = 7,
            targetFingerprint = "tap:confirm:确认支付"
        )
        // Same action, same app, newer observation, same target: permitted.
        assertTrue(approval.permits("tap:confirm", "phone-1", "shop", 8, "tap:confirm:确认支付"))
        // Same revision reuse: permitted (equal revision, no newer state claimed).
        assertTrue(approval.permits("tap:confirm", "phone-1", "shop", 7, "tap:confirm:确认支付"))
        // Older observation: rejected.
        assertFalse(approval.permits("tap:confirm", "phone-1", "shop", 6, "tap:confirm:确认支付"))
        // Semantic target changed: rejected even with a newer revision.
        assertFalse(approval.permits("tap:confirm", "phone-1", "shop", 9, "tap:confirm:取消订单"))
        // Different action: rejected.
        assertFalse(approval.permits("tap:pay", "phone-1", "shop", 8, "tap:confirm:确认支付"))
        // Different device: rejected.
        assertFalse(approval.permits("tap:confirm", "phone-2", "shop", 8, "tap:confirm:确认支付"))
        // Different foreground app: rejected.
        assertFalse(approval.permits("tap:confirm", "phone-1", "mail", 8, "tap:confirm:确认支付"))
    }

    @Test
    fun cancelledObservationIsNotFreshEvidence() {
        val cancelled = ObservationSnapshot("phone-1", "shop", 9, cancelled = true)
        val fresh = ObservationSnapshot("phone-1", "shop", 9, cancelled = false)
        assertFalse(cancelled.isUsableEvidence)
        assertTrue(fresh.isUsableEvidence)
    }
}
