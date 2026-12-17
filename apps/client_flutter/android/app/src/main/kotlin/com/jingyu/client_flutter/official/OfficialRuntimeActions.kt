package com.jingyu.client_flutter.official

/**
 * Intent/notification action mapping for the official runtime foreground service.
 *
 * Mirrors DshService's split: the notification "停止操作" action stops exactly one
 * phone task and never the engine; stopping the engine is a separate action that
 * goes through the coordinator's close path (persist off -> block admission ->
 * stop -> verify exit). Pure Kotlin so the mapping is JVM-testable without Android.
 */
object OfficialRuntimeActions {
    const val ACTION_SYNC = "com.jingyu.client_flutter.official.SYNC"
    const val ACTION_STOP_ENGINE = "com.jingyu.client_flutter.official.STOP_ENGINE"
    const val ACTION_STOP_PHONE_TASK = "com.jingyu.client_flutter.official.STOP_PHONE_TASK"
    const val EXTRA_TASK_ID = "taskId"

    sealed interface Command {
        /** Refresh the foreground notification from the coordinator status. */
        object Sync : Command

        /** Close the engine through the coordinator (never just a task). */
        object StopEngine : Command

        /** DshService "停止操作": stop exactly [taskId]; the engine stays running. */
        data class StopPhoneTask(val taskId: Long) : Command

        /** Unknown action or a phone-task stop without a task id. */
        object Invalid : Command
    }

    fun parse(action: String?, taskId: Long?): Command = when (action) {
        ACTION_SYNC -> Command.Sync
        ACTION_STOP_ENGINE -> Command.StopEngine
        ACTION_STOP_PHONE_TASK -> if (taskId != null) Command.StopPhoneTask(taskId) else Command.Invalid
        else -> Command.Invalid
    }
}
