package app.xue.mobile.core

/**
 * Stage B behavior samples aligned with the Swift XueCore contracts
 * (Sources/XueCore). These data types and decision rules are the reusable
 * sample layer only; they do not implement device observation, input, or app
 * control. Unsupported capabilities must be reported as unsupported — never
 * faked.
 */

/** Mirrors XueCore `Delivery`: 已发送不等于生效；未知不得自动重发。 */
enum class Delivery {
    NOT_SENT,
    SENT,
    UNKNOWN
}

enum class ObservationSource {
    ACCESSIBILITY_TREE,
    SCREENSHOT,
    TEXT_RECOGNITION
}

/** Mirrors XueCore `ObservationFailure`: 空树和读取失败不混淆。 */
sealed class ObservationFailure {
    object Unsupported : ObservationFailure()
    object Cancelled : ObservationFailure()
    data class Empty(val source: ObservationSource) : ObservationFailure()
    data class Failed(val source: ObservationSource?, val reason: String) : ObservationFailure()
}

/**
 * Mirrors XueCore `Approval.permits`: an approval binds the exact action,
 * device, foreground app, semantic target, and a minimum observation revision.
 * A newer observation of the same target may reuse it; an older one never can.
 */
data class Approval(
    val actionId: String,
    val deviceID: String,
    val targetAppID: String,
    val observationRevision: Long,
    val targetFingerprint: String
) {
    fun permits(
        actionId: String,
        deviceID: String,
        foregroundAppID: String,
        observationRevision: Long,
        targetFingerprint: String
    ): Boolean =
        actionId == this.actionId &&
            deviceID == this.deviceID &&
            targetAppID == foregroundAppID &&
            observationRevision >= this.observationRevision &&
            targetFingerprint == this.targetFingerprint
}

/**
 * Mirrors the §6.2 resend rules enforced by `ExecutionCoordinator`:
 * - 未知投递：不自动重发，先停止并等待用户重新评估；
 * - 确定未发送：可以重试，但必须先重新观察并重新授权；
 * - 已发送：必须重新观察并验证目标，不能当作成功。
 */
enum class NextStep {
    STOP_NO_RESEND,
    REOBSERVE_AND_REAUTHORIZE,
    VERIFY_GOAL_WITH_NEW_OBSERVATION
}

object ExecutionDecisions {
    fun nextStepAfter(delivery: Delivery): NextStep = when (delivery) {
        Delivery.UNKNOWN -> NextStep.STOP_NO_RESEND
        Delivery.NOT_SENT -> NextStep.REOBSERVE_AND_REAUTHORIZE
        Delivery.SENT -> NextStep.VERIFY_GOAL_WITH_NEW_OBSERVATION
    }
}

/**
 * Mirrors the coordinator's cancellation rule: an observation that was
 * cancelled is never fresh evidence, so it cannot authorize an input.
 */
data class ObservationSnapshot(
    val deviceID: String,
    val foregroundAppID: String,
    val revision: Long,
    val cancelled: Boolean
) {
    val isUsableEvidence: Boolean get() = !cancelled
}
