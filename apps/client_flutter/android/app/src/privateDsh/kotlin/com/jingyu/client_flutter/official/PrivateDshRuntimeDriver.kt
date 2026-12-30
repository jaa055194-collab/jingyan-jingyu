package com.jingyu.client_flutter.official

import android.content.Context
import android.os.Process as AndroidProcess
import android.system.Os
import android.system.OsConstants
import java.io.File
import java.net.InetAddress
import java.net.InetSocketAddress
import java.net.ServerSocket
import java.net.Socket
import java.nio.file.Files
import java.nio.file.LinkOption
import java.util.concurrent.CopyOnWriteArrayList
import java.util.concurrent.Executors
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicReference
import kotlin.concurrent.thread

/** Only the first matching signal or its deadline can advance the startup phase. */
internal class PrivateDshReadyGate {
    private val waiting = AtomicBoolean(true)

    fun accept(line: String, baseUrl: String): PrivateDshReadyLine? {
        if (!waiting.get()) return null
        val ready = PrivateDshLaunchPlan.parseReadyLine(line) ?: return null
        return ready.takeIf { it.baseUrl == baseUrl && waiting.compareAndSet(true, false) }
    }

    fun expire(): Boolean = waiting.compareAndSet(true, false)
}

/** Never retain a subprocess line. Only fixed, non-sensitive categories leave this boundary. */
internal object PrivateDshStartupFailures {
    fun hint(line: String): OfficialRuntimeError? = when {
        line.contains("CANNOT LINK EXECUTABLE") || line.contains("cannot locate symbol") ->
            OfficialRuntimeError("native_link_failed", "手机系统未能加载 DSH 原生执行器")
        line.contains("proot error:", ignoreCase = true) &&
            (line.contains("ptrace", ignoreCase = true) || line.contains("Operation not permitted")) ->
            OfficialRuntimeError("runtime_device_restricted", "系统限制了 DSH 本机执行器运行")
        line.contains("No space left on device") || line.contains("ENOSPC") ->
            OfficialRuntimeError("storage_insufficient", "手机可用存储不足，请释放空间后重试")
        line.contains("Cannot allocate memory") || line.contains("heap out of memory", ignoreCase = true) ->
            OfficialRuntimeError("runtime_memory_low", "启动 DSH 时内存不足，请关闭其他应用后重试")
        line.contains("EADDRINUSE") ->
            OfficialRuntimeError("runtime_port_busy", "本机端口已被占用，请重试以重新分配端口")
        else -> null
    }

    fun exit(code: Int, ready: Boolean, hint: OfficialRuntimeError?): OfficialRuntimeError {
        if (ready) return OfficialRuntimeError("engine_exited", "DSH 引擎已退出（退出码 $code）")
        if (code == 0) return OfficialRuntimeError("engine_exited_before_ready", "DSH 引擎在就绪前已退出")
        val reason = hint ?: OfficialRuntimeError("engine_start_exited", "DSH 引擎在就绪前异常退出")
        return OfficialRuntimeError(reason.code, "${reason.message}（退出码 $code）")
    }
}

internal enum class PrivateDshStartStage(val code: String, val explanation: String) {
    VERIFY("runtime_verify_failed", "无法读取或核验 DSH 本机运行环境"),
    TEMPORARY_FILES("proot_tmp_unavailable", "无法准备 DSH 临时目录，请检查可用存储"),
    PORT("runtime_port_unavailable", "无法为 DSH 分配本机端口，请重试"),
    LAUNCHER("runtime_launcher_failed", "无法准备 DSH 本机启动脚本"),
    OVERLAY("runtime_overlay_failed", "无法载入 DSH 本机会话组件，请检查可用存储"),
    COMMAND("runtime_launch_plan_invalid", "DSH 启动参数与当前运行环境不匹配"),
    PID("stale_pid_cleanup_failed", "无法清理上次启动留下的 DSH 进程记录"),
    SPAWN("runtime_executor_failed", "系统未能启动 DSH 原生执行器，请检查手机版本和可用内存"),
    WATCH("runtime_watch_failed", "无法监测 DSH 引擎就绪状态，请重试"),
    ;

    fun failure(error: Throwable): OfficialRuntimeError = when (error) {
        is PrivateDshManifestException -> OfficialRuntimeError("runtime_manifest_invalid", "运行时清单校验失败")
        is PrivateDshInstallException -> OfficialRuntimeError(error.code, error.message)
        is OutOfMemoryError -> OfficialRuntimeError("runtime_memory_low", "启动 DSH 时内存不足，请关闭其他应用后重试")
        is SecurityException -> OfficialRuntimeError("runtime_access_denied", "系统阻止了 DSH 启动操作（$code）")
        else -> OfficialRuntimeError(code, explanation)
    }
}

/**
 * Real PRoot-only adapter for the pinned DSH schema-1 runtime.
 *
 * Only synthetic local owners may opt into the in-process persona and empty
 * session bridge. No host history, host credentials or task telemetry.
 */
class PrivateDshRuntimeDriver(context: Context) : OfficialRuntimeDriver {
    private val app = context.applicationContext
    private val installer = PrivateDshRuntimeInstaller(app)
    @Volatile private var cachedManifest: PrivateDshRuntimeManifest? = null
    private val state = PrivateDshRuntimeState(initialInstalledVersion())
    private val lock = Any()
    private val worker = Executors.newSingleThreadExecutor { runnable ->
        Thread(runnable, "jingyu-private-dsh").apply { isDaemon = true }
    }
    private val timers = Executors.newSingleThreadScheduledExecutor { runnable ->
        Thread(runnable, "jingyu-private-dsh-timer").apply { isDaemon = true }
    }

    @Volatile private var session: ProcessSession? = null
    @Volatile private var newestGeneration: Int = 0
    @Volatile private var stoppingGeneration: Int? = null
    @Volatile private var canceledGeneration: Int? = null
    @Volatile private var blockedGeneration: Int? = null

    private data class StartOperation(
        val generation: Int,
        val onReady: (OfficialReadyInfo) -> Unit,
        val onFailed: (OfficialRuntimeError) -> Unit,
        val finished: AtomicBoolean = AtomicBoolean(false),
        val readyGate: PrivateDshReadyGate = PrivateDshReadyGate(),
        val readyDelivered: AtomicBoolean = AtomicBoolean(false),
    )

    private class ProcessSession(
        val generation: Int,
        val process: Process,
        val rootfs: File,
        val plan: PrivateDshLaunchPlan,
        val operation: StartOperation,
        val account: String,
        val bridge: PrivateDshSessions?,
    ) {
        val stopStarted = AtomicBoolean(false)
        val exited = AtomicBoolean(false)
        val startupHint = AtomicReference<OfficialRuntimeError?>(null)
        val readers = CopyOnWriteArrayList<Thread>()
    }

    private fun activeBridge(account: String): PrivateDshSessions? {
        val active = session ?: return null
        if (active.account != account || !active.operation.readyDelivered.get() ||
            active.exited.get() || active.stopStarted.get() || isGenerationWithdrawn(active.generation)) return null
        return active.bridge
    }

    override fun bindAgentMaterial(material: OfficialAgentMaterial, onDone: (OfficialAgentBindingOutcome) -> Unit) {
        activeBridge(material.account)?.bind(material, onDone)
            ?: onDone(OfficialAgentBindingOutcome(false, OfficialAgentBindingReason.RUNTIME_UNAVAILABLE))
    }

    override fun revokeAgentBinding(account: String, aiId: String?) {
        session?.bridge?.revoke(account, aiId)
    }

    override fun inspectSession(request: OfficialSessionInspectRequest, onDone: (OfficialSessionInspection) -> Unit) {
        activeBridge(request.account)?.inspect(request, onDone)
            ?: onDone(OfficialSessionInspection.rejected(OfficialSessionReason.RUNTIME_UNAVAILABLE))
    }

    override fun createSeededSession(request: OfficialSessionCreateRequest, onDone: (OfficialSessionCreateOutcome) -> Unit) {
        activeBridge(request.account)?.create(request, onDone)
            ?: onDone(OfficialSessionCreateOutcome.rejected(OfficialSessionReason.RUNTIME_UNAVAILABLE))
    }

    override fun attachSession(request: OfficialSessionAttachRequest, onDone: (OfficialSessionAttachOutcome) -> Unit) {
        activeBridge(request.account)?.attach(request, onDone)
            ?: onDone(OfficialSessionAttachOutcome.rejected(OfficialSessionReason.RUNTIME_UNAVAILABLE))
    }

    override fun retireSession(request: OfficialSessionRetireRequest, onDone: (OfficialSessionRetireOutcome) -> Unit) {
        activeBridge(request.account)?.retire(request, onDone)
            ?: onDone(OfficialSessionRetireOutcome.rejected(OfficialSessionReason.RUNTIME_UNAVAILABLE))
    }

    override fun standaloneHomeCapability(): OfficialStandaloneHomeCapability =
        standaloneHomeCapabilityDeclaration(hasPrivateStandaloneHomeStorage())

    /**
     * The standalone adapter may only expose the app-private PRoot instance.
     * Both persistent and temporary roots must remain below internal app
     * storage; no host/session/persona channel participates in this path.
     */
    private fun hasPrivateStandaloneHomeStorage(): Boolean = runCatching {
        fun childOf(child: File, parent: File): Boolean {
            val childPath = child.canonicalPath
            val parentPath = parent.canonicalPath
            return childPath != parentPath && childPath.startsWith(parentPath + File.separator)
        }
        childOf(installer.baseDir, app.filesDir) &&
            childOf(installer.rootfs, installer.baseDir) &&
            childOf(File(app.cacheDir, "proot-tmp"), app.cacheDir)
    }.getOrDefault(false)

    override fun inspect(): OfficialRuntimeSnapshot = state.snapshot()

    override fun install(generation: Int, onDone: (OfficialInstallOutcome) -> Unit) {
        noteGeneration(generation)
        worker.execute {
            if (isGenerationWithdrawn(generation)) {
                state.cancelPending(generation)
                return@execute
            }
            try {
                val manifest = loadManifest()
                if (installer.isCurrent(manifest)) {
                    state.completeInstall(manifest.runtimeVersion)
                    deliverInstall(generation, OfficialInstallOutcome(ok = true, runtimeVersion = manifest.runtimeVersion), onDone)
                    return@execute
                }
                state.beginInstall(generation)
                installer.install(
                    manifest = manifest,
                    onProgress = { done, total ->
                        if (!isGenerationWithdrawn(generation)) state.installProgress(done, total)
                    },
                    isCancelled = { isGenerationWithdrawn(generation) },
                )
                if (isGenerationWithdrawn(generation)) {
                    state.cancelPending(generation)
                    return@execute
                }
                state.completeInstall(manifest.runtimeVersion, generation = generation)
                deliverInstall(generation, OfficialInstallOutcome(ok = true, runtimeVersion = manifest.runtimeVersion), onDone)
            } catch (cancelled: PrivateDshCancelledException) {
                state.cancelPending(generation)
            } catch (error: Throwable) {
                val failure = installError(error)
                state.failInstall(generation, failure)
                deliverInstall(
                    generation,
                    OfficialInstallOutcome(ok = false, error = failure),
                    onDone,
                )
            }
        }
    }

    override fun start(
        generation: Int,
        account: String,
        runtimeVersion: String,
        onReady: (OfficialReadyInfo) -> Unit,
        onFailed: (OfficialRuntimeError) -> Unit,
    ) {
        noteGeneration(generation)
        val operation = StartOperation(generation, onReady, onFailed)
        worker.execute {
            if (isGenerationWithdrawn(generation)) {
                state.cancelPending(generation)
                return@execute
            }
            // The public coordinator normally serializes stops/starts. If a
            // direct caller left an older process, retire that exact session
            // synchronously before allocating a new one.
            val existing = session
            if (existing != null && existing.process.isAlive) stopSession(existing)
            synchronized(lock) {
                if (session != null && session?.process?.isAlive != true) session = null
            }
            if (isGenerationWithdrawn(generation)) {
                state.cancelPending(generation)
                return@execute
            }
            state.beginStart(generation, account)
            var stage = PrivateDshStartStage.VERIFY
            try {
                val manifest = loadManifest()
                installer.verifyDeviceAbi(manifest)
                installer.verifyNativeLibraries()
                if (runtimeVersion != manifest.runtimeVersion ||
                    installer.installedVersion() != runtimeVersion ||
                    !installer.isCurrent(manifest)
                ) {
                    // No process was spawned. The coordinator can revalidate a stale
                    // persisted version using the normal guarded installer once.
                    failStart(
                        operation,
                        OfficialRuntimeError("runtime_not_installed", "未找到与安装包版本匹配的 DSH 运行环境"),
                        stopAfter = false,
                    )
                    return@execute
                }

                stage = PrivateDshStartStage.TEMPORARY_FILES
                val tmp = File(app.cacheDir, "proot-tmp")
                if (!tmp.isDirectory && !tmp.mkdirs()) {
                    throw PrivateDshInstallException("proot_tmp_unavailable", "无法创建 PRoot 临时目录")
                }
                stage = PrivateDshStartStage.PORT
                val port = pickPort()
                stage = PrivateDshStartStage.LAUNCHER
                val rootfs = installer.rootfs.canonicalPath
                // GUEST_ENV is reserved for non-secret launch metadata. These two
                // assignments mirror upstream DshProcess: bridge discovery of the
                // installed rootfs and PRoot's guest-side resolver for Node glibc.
                val guestEnv = linkedMapOf("DSH_GO_RUNTIME_ROOT" to rootfs)
                if (File(installer.rootfs, "opt/dsh-go/direct/proot-dns.mjs").isFile) {
                    val fixedOptions = manifest.launchArgv
                        .firstOrNull { it.startsWith("NODE_OPTIONS=") }
                        ?.removePrefix("NODE_OPTIONS=")
                        ?.takeIf { it.isNotEmpty() }
                    guestEnv["NODE_OPTIONS"] =
                        (listOfNotNull(fixedOptions) + "--import=/opt/dsh-go/direct/proot-dns.mjs").joinToString(" ")
                }
                PrivateDshGuestFiles.repairLaunchers(installer.rootfs)
                val local = Regex("local_[0-9a-f]{32}").matches(account)
                val launch = if (local) {
                    stage = PrivateDshStartStage.OVERLAY
                    val script = app.assets.open("jingyu/local-sessions.mjs").use { it.readBytes() }
                    val persona = app.assets.open("jingyu/jingyu-persona.mjs").use { it.readBytes() }
                    PrivateDshGuestFiles.sessionOverlay(installer.rootfs, manifest.launchArgv, script, persona)
                } else manifest.launchArgv
                stage = PrivateDshStartStage.COMMAND
                val plan = PrivateDshLaunchPlan.from(
                    launchArgv = launch,
                    launchEnv = manifest.launchEnv,
                    nativeLibDir = app.applicationInfo.nativeLibraryDir,
                    rootfs = rootfs,
                    tmp = tmp.absolutePath,
                    port = port,
                    guestEnv = guestEnv,
                )
                stage = PrivateDshStartStage.PID
                val pidFile = File(installer.rootfs, "tmp/dsh-web.pid").toPath()
                if (Files.exists(pidFile, LinkOption.NOFOLLOW_LINKS) || Files.isSymbolicLink(pidFile)) {
                    Files.delete(pidFile)
                }
                if (Files.exists(pidFile, LinkOption.NOFOLLOW_LINKS)) {
                    throw PrivateDshInstallException("stale_pid_cleanup_failed", "无法清理上一次运行时 PID 文件")
                }

                stage = PrivateDshStartStage.SPAWN
                val builder = ProcessBuilder(plan.argv).directory(app.filesDir)
                val environment = builder.environment()
                environment.clear()
                environment["PATH"] = "/system/bin:/system/xbin"
                environment["HOME"] = app.filesDir.absolutePath
                environment["TMPDIR"] = tmp.absolutePath
                environment["ANDROID_ROOT"] = System.getenv("ANDROID_ROOT") ?: "/system"
                environment["ANDROID_DATA"] = System.getenv("ANDROID_DATA") ?: "/data"
                environment["PROOT_TMP_DIR"] = tmp.absolutePath
                environment.putAll(plan.environment)

                var created: ProcessSession? = null
                synchronized(lock) {
                    if (isGenerationWithdrawnLocked(generation)) {
                        state.cancelPending(generation)
                        return@execute
                    }
                    val process = builder.start()
                    val bridge = if (local) PrivateDshSessions(account, generation, process.outputStream) else null
                    val next = ProcessSession(generation, process, installer.rootfs, plan, operation, account, bridge)
                    session = next
                    state.markProcessStarted(generation)
                    created = next
                }
                val active = created ?: return@execute
                stage = PrivateDshStartStage.WATCH
                startReaders(active)
                startWaiter(active)
                timers.schedule({
                    if (!operation.finished.get() && !active.exited.get() &&
                        active.process.isAlive && operation.readyGate.expire()
                    ) {
                        failStart(
                            operation,
                            OfficialRuntimeError("start_timeout", "DSH 引擎在 5 分钟内未发出就绪信号，请保持应用在前台重试"),
                            stopAfter = true,
                        )
                    }
                }, TOKEN_TIMEOUT_MS, TimeUnit.MILLISECONDS)
            } catch (error: Throwable) {
                failStart(operation, stage.failure(error), stopAfter = true)
            }
        }
    }

    override fun blockAdmission(generation: Int) {
        synchronized(lock) { blockedGeneration = generation }
    }

    override fun cancelPendingStart(generation: Int) {
        synchronized(lock) {
            canceledGeneration = generation
            state.cancelPending(generation)
        }
        stopProcessAsync(generation)
    }

    override fun requestStop(request: OfficialStopRequest) {
        synchronized(lock) {
            stoppingGeneration = request.generation
            state.submitStop(request.generation)
            state.cancelPending(request.generation)
        }
        // cancelTasks is honored conservatively: the whole engine is stopped,
        // never reported as a separately drained task set we cannot observe.
        stopProcessAsync(request.generation)
    }

    override fun attachPage(generation: Int) = state.attachPage(generation)

    override fun releasePage(generation: Int) = state.releasePage(generation)

    private fun startReaders(active: ProcessSession) {
        val stdout = thread(name = "jingyu-dsh-stdout", isDaemon = true) {
            try {
                active.process.inputStream.bufferedReader().use { reader ->
                    reader.forEachLine { line ->
                        active.bridge?.onLine(line)
                        if (active.exited.get() || active.operation.finished.get()) return@forEachLine
                        val ready = active.operation.readyGate.accept(line, active.plan.baseUrl) ?: return@forEachLine
                        try {
                            thread(name = "jingyu-dsh-ready", isDaemon = true) {
                                try {
                                    finishReady(active, ready)
                                } catch (error: Throwable) {
                                    failStart(active.operation, PrivateDshStartStage.WATCH.failure(error), stopAfter = true)
                                }
                            }
                        } catch (error: Throwable) {
                            failStart(active.operation, PrivateDshStartStage.WATCH.failure(error), stopAfter = true)
                        }
                    }
                }
            } catch (_: Exception) {
                // The waiter reports the process result; output is never logged,
                // because even neighboring lines can contain user secrets.
            }
        }
        val stderr = thread(name = "jingyu-dsh-stderr", isDaemon = true) {
            try {
                active.process.errorStream.bufferedReader().use { reader ->
                    reader.forEachLine { line ->
                        if (!active.operation.finished.get() && active.startupHint.get() == null) {
                            PrivateDshStartupFailures.hint(line)?.let { active.startupHint.compareAndSet(null, it) }
                        }
                    }
                }
            } catch (_: Exception) {
            }
        }
        active.readers.add(stdout)
        active.readers.add(stderr)
    }

    private fun startWaiter(active: ProcessSession) {
        thread(name = "jingyu-dsh-wait", isDaemon = true) {
            val code = try {
                active.process.waitFor()
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                -1
            }
            active.exited.set(true)
            active.bridge?.close()
            for (reader in active.readers) {
                try {
                    reader.join(1_500)
                } catch (_: InterruptedException) {
                    Thread.currentThread().interrupt()
                    break
                }
            }
            handleProcessExit(active, code)
        }
    }

    private fun finishReady(active: ProcessSession, ready: PrivateDshReadyLine) {
        val deadline = System.nanoTime() + PORT_READY_TIMEOUT_NS
        while (System.nanoTime() < deadline) {
            if (active.exited.get() || !active.process.isAlive || isGenerationWithdrawn(active.generation)) return
            if (canConnect(active.plan.port)) {
                val deliver = synchronized(lock) {
                    if (session !== active || active.exited.get() || isGenerationWithdrawnLocked(active.generation)) {
                        false
                    } else if (!active.operation.finished.compareAndSet(false, true)) {
                        false
                    } else {
                        state.markReady(active.generation, active.plan.baseUrl, ready.token)
                        active.operation.readyDelivered.set(true)
                        true
                    }
                }
                if (deliver) {
                    runCatching {
                        active.operation.onReady(
                            OfficialReadyInfo(
                                generation = active.generation,
                                baseUrl = active.plan.baseUrl,
                                launchToken = ready.token,
                                serviceAvailable = true,
                                // Launch-token loopback grant confirmed; this is
                                // not a claim of account/provider authentication.
                                authenticated = true,
                            ),
                        )
                    }
                }
                return
            }
            try {
                Thread.sleep(100)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                break
            }
        }
        if (active.exited.get() || !active.process.isAlive || isGenerationWithdrawn(active.generation)) return
        failStart(
            active.operation,
            OfficialRuntimeError("port_timeout", "DSH 引擎已发出就绪信号，但 90 秒内未能连接本机端口"),
            stopAfter = true,
        )
    }

    private fun handleProcessExit(active: ProcessSession, code: Int) {
        val unexpected = synchronized(lock) {
            if (session === active) session = null
            !isGenerationWithdrawnLocked(active.generation)
        }
        val error = if (unexpected) {
            PrivateDshStartupFailures.exit(code, active.operation.readyDelivered.get(), active.startupHint.get())
        } else {
            null
        }
        state.processExited(active.generation, error)
        if (error != null && !active.operation.readyDelivered.get() &&
            active.operation.finished.compareAndSet(false, true)
        ) {
            state.failStart(active.generation, error)
            runCatching { active.operation.onFailed(error) }
        }
        runCatching { OfficialRuntimeHost.get(app).coordinator.onNativeStateChanged() }
    }

    private fun failStart(operation: StartOperation, error: OfficialRuntimeError, stopAfter: Boolean) {
        val shouldNotify = synchronized(lock) {
            if (!operation.finished.compareAndSet(false, true)) return
            val withdrawn = isGenerationWithdrawnLocked(operation.generation)
            if (!withdrawn && stopAfter) stoppingGeneration = operation.generation
            !withdrawn
        }
        if (shouldNotify) {
            state.failStart(operation.generation, error)
            runCatching { operation.onFailed(error) }
        } else {
            state.cancelPending(operation.generation)
        }
        if (stopAfter) stopProcessAsync(operation.generation)
    }

    private fun stopProcessAsync(generation: Int) {
        val target = synchronized(lock) {
            session?.takeIf { it.generation == generation }
        } ?: return
        worker.execute { stopSession(target) }
    }

    private fun stopSession(active: ProcessSession) {
        if (!active.stopStarted.compareAndSet(false, true)) return
        active.bridge?.close()
        val plan = PrivateDshStopPlan.default()
        val process = active.process
        val nodePid = ownedNodePid(active.rootfs)
        val prootPid = ownedProotPid(active.rootfs, nodePid)
        if (process.isAlive && nodePid != null) signalOwned(nodePid, OsConstants.SIGTERM)
        if (!waitForExit(process, plan.nodeGraceMs)) {
            if (process.isAlive && prootPid != null) {
                signalOwned(prootPid, OsConstants.SIGQUIT)
            }
        }
        if (!waitForExit(process, plan.quitGraceMs)) {
            // Last-resort after SIGQUIT: never call plain Process.destroy(),
            // which PRoot ignores and which would orphan Node tracees.
            runCatching { if (process.isAlive) process.destroyForcibly() }
        }
        try {
            process.waitFor()
        } catch (_: InterruptedException) {
            Thread.currentThread().interrupt()
        }
    }

    private fun ownedNodePid(rootfs: File): Int? {
        return try {
            val path = File(rootfs, "tmp/dsh-web.pid").toPath()
            if (Files.isSymbolicLink(path) || !Files.isRegularFile(path, LinkOption.NOFOLLOW_LINKS)) return null
            if (Files.size(path) > 64) return null
            val pid = path.toFile().readText().trim().toIntOrNull() ?: return null
            if (!isOwnedPid(pid)) return null
            val command = File("/proc/$pid/cmdline").readBytes().toString(Charsets.UTF_8)
            if (command.contains("dsh")) pid else null
        } catch (_: Exception) {
            null
        }
    }

    private fun ownedProotPid(rootfs: File, nodePid: Int?): Int? {
        if (nodePid != null) {
            val parent = parentPid(nodePid)
            if (parent != null && isOwnedPid(parent) && readCommand(parent).contains("proot", ignoreCase = true)) {
                return parent
            }
        }
        val root = runCatching { rootfs.canonicalPath }.getOrDefault(rootfs.absolutePath)
        val entries = File("/proc").listFiles() ?: return null
        for (entry in entries) {
            val pid = entry.name.toIntOrNull() ?: continue
            if (!isOwnedPid(pid)) continue
            val command = readCommand(pid)
            if (command.contains("proot", ignoreCase = true) && command.contains(root)) return pid
        }
        return null
    }

    private fun parentPid(pid: Int): Int? = try {
        val stat = File("/proc/$pid/stat").readText()
        val end = stat.lastIndexOf(')')
        if (end < 0) null else stat.substring(end + 1).trim().split(Regex("\\s+")).getOrNull(1)?.toIntOrNull()
    } catch (_: Exception) {
        null
    }

    private fun readCommand(pid: Int): String = try {
        File("/proc/$pid/cmdline").readBytes().toString(Charsets.UTF_8).replace('\u0000', ' ')
    } catch (_: Exception) {
        ""
    }

    private fun signalOwned(pid: Int, signal: Int) {
        if (!isOwnedPid(pid)) return
        runCatching { Os.kill(pid, signal) }
    }

    private fun isOwnedPid(pid: Int): Boolean {
        if (pid <= 1 || pid == AndroidProcess.myPid()) return false
        return try {
            Os.stat("/proc/$pid").st_uid == AndroidProcess.myUid()
        } catch (_: Exception) {
            false
        }
    }

    private fun waitForExit(process: Process, millis: Long): Boolean {
        val deadline = System.nanoTime() + millis * 1_000_000L
        while (process.isAlive && System.nanoTime() < deadline) {
            try {
                Thread.sleep(50)
            } catch (_: InterruptedException) {
                Thread.currentThread().interrupt()
                break
            }
        }
        return !process.isAlive
    }

    private fun deliverInstall(
        generation: Int,
        outcome: OfficialInstallOutcome,
        onDone: (OfficialInstallOutcome) -> Unit,
    ) {
        if (isGenerationWithdrawn(generation)) return
        runCatching { onDone(outcome) }
    }

    private fun noteGeneration(generation: Int) {
        synchronized(lock) {
            if (generation > newestGeneration) newestGeneration = generation
        }
    }

    private fun isGenerationWithdrawn(generation: Int): Boolean = synchronized(lock) {
        isGenerationWithdrawnLocked(generation)
    }

    private fun isGenerationWithdrawnLocked(generation: Int): Boolean =
        generation < newestGeneration ||
            stoppingGeneration == generation ||
            canceledGeneration == generation ||
            blockedGeneration == generation

    private fun loadManifest(): PrivateDshRuntimeManifest {
        cachedManifest?.let { return it }
        val json = app.assets.open("runtime/manifest.json").bufferedReader().use { it.readText() }
        return PrivateDshRuntimeManifest.parse(json).also { cachedManifest = it }
    }

    private fun initialInstalledVersion(): String? = try {
        val manifest = loadManifest()
        if (installer.isCurrent(manifest)) manifest.runtimeVersion else null
    } catch (_: Exception) {
        null
    }

    private fun installError(error: Throwable): OfficialRuntimeError = when (error) {
        is PrivateDshManifestException -> OfficialRuntimeError("runtime_manifest_invalid", "运行时清单校验失败")
        is PrivateDshInstallException -> OfficialRuntimeError(error.code, error.message)
        is OutOfMemoryError -> OfficialRuntimeError("install_memory_low", "解包 DSH 时内存不足，请关闭其他应用后重试")
        is SecurityException -> OfficialRuntimeError("runtime_storage_denied", "系统拒绝访问 DSH 私有运行目录")
        else -> OfficialRuntimeError("install_failed", "运行环境安装失败")
    }

    companion object {
        internal fun standaloneHomeCapabilityDeclaration(
            privateStorage: Boolean,
        ): OfficialStandaloneHomeCapability = OfficialStandaloneHomeCapability(
            standaloneHome = privateStorage,
            standaloneHomeIsolation = privateStorage,
        )

        // Cold PRoot + Node startup on slower phones can take several minutes.
        // Once the strict signal is accepted, only the separate port deadline applies.
        private const val TOKEN_TIMEOUT_MS = 300_000L
        private const val PORT_READY_TIMEOUT_NS = 90_000L * 1_000_000L

        fun canConnect(port: Int): Boolean = try {
            Socket().use {
                it.connect(InetSocketAddress("127.0.0.1", port), 500)
                true
            }
        } catch (_: Exception) {
            false
        }

        fun pickPort(): Int {
            for (candidate in 3080..3100) {
                try {
                    ServerSocket(candidate, 1, InetAddress.getByName("127.0.0.1")).close()
                    return candidate
                } catch (_: Exception) {
                }
            }
            return ServerSocket(0, 1, InetAddress.getByName("127.0.0.1")).use { it.localPort }
        }
    }
}
