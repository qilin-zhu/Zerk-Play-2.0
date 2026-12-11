package cloud.zerk.play

import android.content.Context
import android.net.wifi.WifiManager
import android.util.Log
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel

/**
 * MulticastLock：安卓默认会把组播/广播包滤掉，不持有这把锁就收不到 SSDP 的
 * M-SEARCH（手机会一直找不到这台设备）。锁只在投屏接收开着的时候持有。
 *
 * 只支持 WiFi；走网线的电视盒子上拿不到 WIFI_SERVICE，那就退化成「靠出站
 * 通告被发现」——仍然能收到控制点的单播 SOAP，只是无法应答搜索。
 */
object Multicast {
    private const val TAG = "Multicast"
    private const val CHANNEL = "zerk/multicast"

    private var lock: WifiManager.MulticastLock? = null

    fun install(context: Context, messenger: BinaryMessenger) {
        val app = context.applicationContext
        MethodChannel(messenger, CHANNEL).setMethodCallHandler { call, result ->
            when (call.method) {
                "acquire" -> {
                    try {
                        if (lock == null) {
                            val wifi = app.getSystemService(Context.WIFI_SERVICE) as? WifiManager
                            if (wifi == null) {
                                Log.w(TAG, "no WIFI_SERVICE: multicast lock unavailable")
                                result.success(false)
                                return@setMethodCallHandler
                            }
                            lock = wifi.createMulticastLock("zerk-dlna").apply { setReferenceCounted(false) }
                        }
                        lock?.acquire()
                        result.success(true)
                    } catch (t: Throwable) {
                        Log.w(TAG, "acquire failed", t)
                        result.success(false)
                    }
                }
                "release" -> {
                    try {
                        lock?.release()
                    } catch (t: Throwable) {
                        Log.w(TAG, "release failed", t)
                    }
                    result.success(true)
                }
                else -> result.notImplemented()
            }
        }
    }
}
