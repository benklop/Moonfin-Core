package org.moonfin.androidtv

import android.content.Context
import android.content.RestrictionsManager
import android.os.Bundle
import android.os.Parcelable
import org.json.JSONArray
import org.json.JSONObject

/**
 * Sign-in details handed to the app by whoever set the device up, so that a
 * TV can open on its users without anyone typing on it.
 *
 * They come from one of two places. An MDM (any Android Enterprise device or
 * profile owner) sets them as the app's managed configuration, declared in
 * res/xml/app_restrictions.xml. Without an MDM, `adb shell content call`
 * hands the same keys to [ProvisioningProvider], which keeps them here. The
 * managed configuration wins when both are present, because an MDM can also
 * change or withdraw it later.
 *
 * Dart reads the result as one JSON object, the same shape either way.
 */
object ManagedProvisioning {
    const val CHANNEL = "org.moonfin.androidtv/provisioning"

    private const val PREFS = "moonfin_provisioning"
    private const val KEY_ADB = "adb_config"

    /** Told when either source changes, so a running app can re-apply. */
    @Volatile
    var onChanged: (() -> Unit)? = null

    /** The current provisioning as JSON with a "source" key, or null if none. */
    fun read(context: Context): String? {
        managedConfig(context)?.let { return it.put("source", "managed").toString() }
        val stored = prefs(context).getString(KEY_ADB, null) ?: return null
        return try {
            JSONObject(stored).put("source", "adb").toString()
        } catch (_: Exception) {
            null
        }
    }

    /** Keeps [json] as the ADB-provisioned configuration. Throws if it is not an object. */
    fun storeAdb(context: Context, json: String) {
        val parsed = JSONObject(json)
        prefs(context).edit().putString(KEY_ADB, parsed.toString()).commit()
        onChanged?.invoke()
    }

    fun clearAdb(context: Context) {
        prefs(context).edit().remove(KEY_ADB).commit()
        onChanged?.invoke()
    }

    private fun prefs(context: Context) =
        context.getSharedPreferences(PREFS, Context.MODE_PRIVATE)

    private fun managedConfig(context: Context): JSONObject? {
        val manager = context.getSystemService(Context.RESTRICTIONS_SERVICE)
            as? RestrictionsManager ?: return null
        val bundle = try {
            manager.applicationRestrictions
        } catch (_: Exception) {
            null
        } ?: return null
        if (bundle.isEmpty) return null
        return bundleToJson(bundle)
    }

    @Suppress("DEPRECATION")
    private fun bundleToJson(bundle: Bundle): JSONObject {
        val json = JSONObject()
        for (key in bundle.keySet()) {
            when (val value = bundle.get(key)) {
                null -> {}
                is Bundle -> json.put(key, bundleToJson(value))
                is Array<*> -> {
                    val array = JSONArray()
                    for (item in value) {
                        when (item) {
                            is Bundle -> array.put(bundleToJson(item))
                            is Parcelable, null -> {}
                            else -> array.put(item)
                        }
                    }
                    json.put(key, array)
                }
                else -> json.put(key, value)
            }
        }
        return json
    }
}
