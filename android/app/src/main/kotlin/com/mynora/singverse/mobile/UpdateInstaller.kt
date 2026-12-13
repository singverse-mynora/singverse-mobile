package com.mynora.singverse.mobile

import android.app.Activity
import android.content.Intent
import android.content.pm.PackageInfo
import android.content.pm.PackageManager
import android.net.Uri
import android.os.Build
import android.provider.Settings
import androidx.core.content.FileProvider
import java.io.File
import java.util.concurrent.Executor
import java.util.zip.ZipFile

/** Verifies the cached APK again before handing its URI to the system installer. */
internal class UpdateInstaller(
    private val activity: Activity,
    private val worker: Executor,
    private val busy: () -> Boolean,
) {
    companion object {
        const val PERMISSION_REQUEST = 7405
        private const val MAX_CACHE_AGE_MS = 24 * 60 * 60 * 1000L
    }

    internal class InvalidApk(message: String) : Exception(message)

    private data class Installation(
        val path: String,
        val version: String,
        val size: Long,
        val sha256: String,
        val complete: (Result<String>) -> Unit,
    )

    private val directory = File(activity.cacheDir, "updates/shiphub")
    private var pending: Installation? = null
    private var awaitingPermission = false

    @Suppress("DEPRECATION")
    fun info(): Map<String, Any?> {
        val cutoff = System.currentTimeMillis() - MAX_CACHE_AGE_MS
        directory.listFiles()?.filter {
            it.isDirectory && it.name.startsWith("shiphub-") && it.lastModified() < cutoff
        }?.forEach { it.deleteRecursively() }
        val info = activity.packageManager.getPackageInfo(activity.packageName, 0)
        return mapOf(
            "version" to info.versionName,
            "abi" to Build.SUPPORTED_ABIS.firstOrNull(),
            "cacheDirectory" to directory.absolutePath,
        )
    }

    fun install(path: String, version: String, size: Long, sha256: String, complete: (Result<String>) -> Unit) {
        if (pending != null) {
            complete(Result.failure(IllegalStateException("系统安装程序正在处理更新")))
            return
        }
        val request = Installation(path, version, size, sha256, complete)
        pending = request
        prepare(request, allowPermissionPrompt = true)
    }

    fun resumeInstallation() {
        if (!awaitingPermission) return
        val request = pending ?: return
        awaitingPermission = false
        if (!canInstall()) {
            finish(request, Result.success("permission-denied"))
            return
        }
        prepare(request, allowPermissionPrompt = false)
    }

    fun close() {
        pending?.let { finish(it, Result.failure(IllegalStateException("安装已中断，请重试"))) }
    }

    private fun prepare(request: Installation, allowPermissionPrompt: Boolean) {
        if (busy()) {
            finish(request, Result.success("deferred"))
            return
        }
        worker.execute {
            val verified = runCatching { verify(request) }
            activity.runOnUiThread {
                if (pending === request) {
                    val outcome = runCatching {
                        val apk = verified.getOrThrow()
                        when {
                            busy() -> "deferred"
                            canInstall() -> {
                                val uri = FileProvider.getUriForFile(activity, "${activity.packageName}.updates", apk)
                                activity.startActivity(
                                    Intent(Intent.ACTION_VIEW)
                                        .setDataAndType(uri, "application/vnd.android.package-archive")
                                        .addFlags(Intent.FLAG_GRANT_READ_URI_PERMISSION),
                                )
                                "installer"
                            }
                            allowPermissionPrompt -> {
                                openPermissionSettings()
                                null
                            }
                            else -> "permission-denied"
                        }
                    }
                    outcome.onSuccess { status ->
                        if (status != null) finish(request, Result.success(status))
                    }.onFailure { finish(request, Result.failure(it)) }
                }
            }
        }
    }

    private fun finish(request: Installation, outcome: Result<String>) {
        pending = null
        awaitingPermission = false
        request.complete(outcome)
    }

    private fun canInstall() =
        Build.VERSION.SDK_INT < 26 || activity.packageManager.canRequestPackageInstalls()

    @Suppress("DEPRECATION")
    private fun openPermissionSettings() {
        awaitingPermission = true
        activity.startActivityForResult(
            Intent(Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES, Uri.parse("package:${activity.packageName}")),
            PERMISSION_REQUEST,
        )
    }

    @Suppress("DEPRECATION")
    private fun verify(request: Installation): File {
        val apk = File(request.path).canonicalFile
        if (apk.name != "singverse-mobile.apk" ||
            apk.parentFile?.name?.startsWith("shiphub-") != true ||
            apk.parentFile?.parentFile != directory.canonicalFile || !apk.isFile) {
            throw InvalidApk("安装包已变化，请重新下载")
        }
        try {
            UpdatePayload.verify(apk, request.size, request.sha256) {
                check(!Thread.currentThread().isInterrupted) { "安装已中断，请重试" }
            }
            val flags = if (Build.VERSION.SDK_INT >= 28) PackageManager.GET_SIGNING_CERTIFICATES else PackageManager.GET_SIGNATURES
            val packages = activity.packageManager
            val installed = packages.getPackageInfo(activity.packageName, flags)
            val archive = packages.getPackageArchiveInfo(apk.absolutePath, flags) ?: error("安装包格式无效")
            require(archive.packageName == activity.packageName) { "安装包包名不匹配" }
            require(versionCode(archive) > versionCode(installed) && archive.versionName == request.version.removePrefix("v")) {
                "安装包版本不匹配或不是更新版本"
            }
            require((archive.applicationInfo?.minSdkVersion ?: Int.MAX_VALUE) <= Build.VERSION.SDK_INT) {
                "新版本不支持此 Android 版本"
            }
            require(signatures(archive) == signatures(installed)) {
                "安装包签名与当前应用不同，无法覆盖安装"
            }
            val abis = ZipFile(apk).use { zip ->
                zip.entries().asSequence().map { it.name }
                    .filter { it.startsWith("lib/") && it.endsWith(".so") }
                    .map { it.split('/')[1] }.toSet()
            }
            require(abis.isEmpty() || abis.any { it in Build.SUPPORTED_ABIS }) {
                "新版本不支持此手机的处理器"
            }
            return apk
        } catch (e: Exception) {
            apk.delete()
            throw InvalidApk(e.message ?: "安装包校验失败，请重新下载")
        }
    }

    @Suppress("DEPRECATION")
    private fun versionCode(info: PackageInfo): Long =
        if (Build.VERSION.SDK_INT >= 28) info.longVersionCode else info.versionCode.toLong()

    @Suppress("DEPRECATION")
    private fun signatures(info: PackageInfo): Set<android.content.pm.Signature> {
        val signatures = if (Build.VERSION.SDK_INT >= 28) info.signingInfo?.apkContentsSigners else info.signatures
        require(!signatures.isNullOrEmpty()) { "无法读取应用签名" }
        return signatures.toSet()
    }
}
