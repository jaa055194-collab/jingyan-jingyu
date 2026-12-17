package com.jingyu.client_flutter.official

/**
 * G1 (2/2) exit verification.
 *
 * Turns the actually observed native snapshot into per-resource evidence. A
 * submitted stop request is never evidence by itself: each of the seven
 * resources (foreground service, notification, process, subtasks, listener
 * port, launch grant, page) must be observed released before
 * [OfficialExitEvidence.complete] is true. Stopping one phone task only clears
 * that task; the engine stays alive until the separate engine-stop path drains
 * every resource (DshService task/engine split).
 */
class OfficialExitVerifier {
    fun evaluate(snapshot: OfficialRuntimeSnapshot): OfficialExitEvidence =
        OfficialExitEvidence(
            serviceStopped = !snapshot.serviceRunning,
            notificationRemoved = !snapshot.notificationVisible,
            processExited = !snapshot.processAlive,
            subtasksDrained = snapshot.runningSubtasks <= 0,
            portClosed = !snapshot.listenerOpen,
            launchGrantRevoked = !snapshot.launchGrantValid,
            pageReleased = !snapshot.pageAttached,
        )

    fun isComplete(snapshot: OfficialRuntimeSnapshot): Boolean = evaluate(snapshot).complete
}
