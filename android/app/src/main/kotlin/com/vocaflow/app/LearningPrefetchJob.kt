package com.vocaflow.app

import android.app.job.JobInfo
import android.app.job.JobParameters
import android.app.job.JobScheduler
import android.app.job.JobService
import android.content.ComponentName
import android.content.Context
import android.net.ConnectivityManager
import android.net.NetworkCapabilities
import android.os.Build
import android.os.Handler
import android.os.Looper
import android.util.Log
import com.google.firebase.auth.FirebaseAuth
import com.google.firebase.firestore.FirebaseFirestore
import com.google.firebase.firestore.Query
import com.google.firebase.firestore.Source

/**
 * Warms the Firestore cache for immutable learning chunks. Never writes study
 * progress, starts Flutter, or treats a cached revision as current.
 */
class LearningPrefetchJob : JobService() {
    private val handler = Handler(Looper.getMainLooper())
    private var running: JobParameters? = null
    private var timeout: Runnable? = null

    override fun onStartJob(params: JobParameters): Boolean {
        if (running != null) return false
        val uid = currentUid() ?: return false
        if (!canRead(uid)) return false
        val throttle = getSharedPreferences("learning_prefetch", MODE_PRIVATE)
        val now = System.currentTimeMillis()
        val last = throttle.getLong("last_attempt", 0)
        if (now >= last && now - last < MIN_ATTEMPT_INTERVAL) return false
        throttle.edit().putLong("last_attempt", now).apply()
        running = params
        timeout = Runnable { finish(params) }.also {
            handler.postDelayed(it, RUN_TIMEOUT)
        }
        FirebaseFirestore.getInstance()
            .collection("users").document(uid).collection("learningStateV2")
            .orderBy("updatedAt", Query.Direction.DESCENDING).limit(6)
            .get(Source.SERVER)
            .addOnSuccessListener { heads ->
                // At most two bounded server downloads. Cache hits do not use
                // the budget or prevent warming another recently updated head.
                val candidates = heads.documents.mapNotNull { head ->
                    val revision = head.get("revision") as? String ?: return@mapNotNull null
                    val bytes = (head.get("byteLength") as? Number)?.toLong() ?: return@mapNotNull null
                    val count = (head.get("chunkCount") as? Number)?.toInt() ?: return@mapNotNull null
                    if (!revision.matches(REVISION) || bytes !in 1..MAX_BYTES ||
                        count != ((bytes + CHUNK_BYTES - 1) / CHUNK_BYTES).toInt()
                    ) return@mapNotNull null
                    val query = head.reference.collection("versions").document(revision)
                        .collection("chunks").limit(count.toLong())
                    Candidate(query, count)
                }.iterator()
                prefetchNext(params, uid, candidates, 2)
            }
            .addOnFailureListener { finish(params) }
        return true
    }

    private data class Candidate(val chunks: Query, val count: Int)

    private fun prefetchNext(
        params: JobParameters,
        uid: String,
        candidates: Iterator<Candidate>,
        remaining: Int,
    ) {
        if (running !== params) return
        if (!canRead(uid) || !candidates.hasNext() || remaining == 0) {
            finish(params)
            return
        }
        val candidate = candidates.next()
        candidate.chunks.get(Source.CACHE).addOnCompleteListener { cached ->
            if (running !== params) return@addOnCompleteListener
            if (!canRead(uid)) {
                finish(params)
            } else if (cached.isSuccessful && cached.result.size() == candidate.count) {
                prefetchNext(params, uid, candidates, remaining)
            } else {
                candidate.chunks.get(Source.SERVER).addOnCompleteListener {
                    if (running === params && it.isSuccessful &&
                        it.result.size() == candidate.count
                    ) {
                        Log.d("LearningPrefetch", "Prefetched ${candidate.count} learning chunks")
                    }
                    prefetchNext(params, uid, candidates, remaining - 1)
                }
            }
        }
    }

    private fun canRead(uid: String): Boolean =
        !activityVisible && currentUid() == uid &&
            allowsBackup(this, uid) && (!wifiOnly(this, uid) || isOnWifi(this))

    private fun finish(params: JobParameters) {
        if (running !== params) return
        clear()
        jobFinished(params, false)
    }

    private fun clear() {
        timeout?.let(handler::removeCallbacks)
        timeout = null
        running = null
    }

    override fun onStopJob(params: JobParameters): Boolean {
        if (running?.jobId == params.jobId) clear()
        return false
    }

    override fun onDestroy() {
        clear()
        super.onDestroy()
    }

    companion object {
        private const val PERIODIC = 70501
        private const val AFTER_LEAVING = 70502
        private const val MIN_ATTEMPT_INTERVAL = 15 * 60_000L
        private const val RUN_TIMEOUT = 18_000L
        private const val CHUNK_BYTES = 256 * 1024L
        private const val MAX_BYTES = 2 * 1024 * 1024L
        private val REVISION = Regex("[0-9a-f]{64}")
        private var activityVisible = false

        fun activityStarted(context: Context) {
            activityVisible = true
            // Foreground startup performs its own authoritative server reads.
            // Stop background cache warming so it cannot compete with study
            // startup or keep doing network work while the learner is active.
            val scheduler = context.getSystemService(JobScheduler::class.java)
            scheduler.cancel(PERIODIC)
            scheduler.cancel(AFTER_LEAVING)
        }

        fun activityStopped(context: Context) {
            activityVisible = false
            val scheduler = context.getSystemService(JobScheduler::class.java)
            val uid = currentUid()
            if (uid == null || !allowsBackup(context, uid)) {
                scheduler.cancel(PERIODIC)
                scheduler.cancel(AFTER_LEAVING)
                return
            }
            val network = if (wifiOnly(context, uid)) JobInfo.NETWORK_TYPE_UNMETERED
                else JobInfo.NETWORK_TYPE_ANY
            val component = ComponentName(context, LearningPrefetchJob::class.java)
            fun job(id: Int) = JobInfo.Builder(id, component)
                .setRequiredNetworkType(network)
                .apply {
                    if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                        setRequiresBatteryNotLow(true)
                    }
                }
            if (scheduler.getPendingJob(PERIODIC)?.networkType != network) {
                scheduler.schedule(job(PERIODIC).setPeriodic(30 * 60_000L).build())
            }
            scheduler.schedule(job(AFTER_LEAVING).setMinimumLatency(2 * 60_000L).build())
        }

        private fun preferences(context: Context) =
            context.getSharedPreferences("FlutterSharedPreferences", Context.MODE_PRIVATE)

        private fun currentUid(): String? =
            runCatching { FirebaseAuth.getInstance().currentUser?.uid }.getOrNull()

        private fun allowsBackup(context: Context, uid: String): Boolean {
            val prefs = preferences(context)
            return prefs.getBoolean("flutter.autoBackup.enabled.$uid", false) &&
                prefs.getBoolean("flutter.autoBackup.initialized.$uid", false)
        }

        private fun wifiOnly(context: Context, uid: String): Boolean =
            preferences(context).getString("flutter.autoBackup.network.$uid", null) == "wifiOnly"

        private fun isOnWifi(context: Context): Boolean {
            val manager = context.getSystemService(ConnectivityManager::class.java)
            return manager.getNetworkCapabilities(manager.activeNetwork)
                ?.hasTransport(NetworkCapabilities.TRANSPORT_WIFI) == true
        }
    }
}
