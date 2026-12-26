package android.media

/**
 * What the device can decode, which extensions ask before they offer a source.
 * The Mac app's player decodes all of these itself, at any size, so each is
 * listed. Descriptors follow API 35.
 */
class MediaCodecList(@Suppress("UNUSED_PARAMETER") kind: Int) {
    fun getCodecInfos(): Array<MediaCodecInfo> = DECODERS.map { MediaCodecInfo(it) }.toTypedArray()

    companion object {
        const val REGULAR_CODECS: Int = 0
        const val ALL_CODECS: Int = 1
        private val DECODERS = listOf("video/avc", "video/hevc", "video/av01", "video/x-vnd.on2.vp9", "video/x-vnd.on2.vp8", "video/mp4v-es",
            "video/dolby-vision", "audio/mp4a-latm", "audio/ac3", "audio/eac3", "audio/eac3-joc", "audio/opus", "audio/vorbis", "audio/flac", "audio/mpeg")

        @JvmStatic fun getCodecCount(): Int = DECODERS.size
        @JvmStatic fun getCodecInfoAt(index: Int): MediaCodecInfo = MediaCodecInfo(DECODERS[index])
    }
}

class MediaCodecInfo internal constructor(private val type: String) {
    fun getName(): String = "cloudstream.${type.substringAfter('/')}.decoder"
    fun getCanonicalName(): String = getName()
    fun isEncoder(): Boolean = false
    fun isHardwareAccelerated(): Boolean = true
    fun isSoftwareOnly(): Boolean = false
    fun getSupportedTypes(): Array<String> = arrayOf(type)
    fun getCapabilitiesForType(type: String): CodecCapabilities {
        require(type.equals(this.type, ignoreCase = true)) { "codec does not support type" }
        return CodecCapabilities(type)
    }

    class CodecCapabilities internal constructor(private val type: String) {
        fun getVideoCapabilities(): VideoCapabilities? = if (type.startsWith("video/")) VideoCapabilities() else null
        fun getMimeType(): String = type
        fun isFeatureSupported(@Suppress("UNUSED_PARAMETER") name: String?): Boolean = false
    }

    class VideoCapabilities internal constructor() {
        fun isSizeSupported(@Suppress("UNUSED_PARAMETER") width: Int, @Suppress("UNUSED_PARAMETER") height: Int): Boolean = true
        fun areSizeAndRateSupported(@Suppress("UNUSED_PARAMETER") width: Int, @Suppress("UNUSED_PARAMETER") height: Int,
            @Suppress("UNUSED_PARAMETER") frameRate: Double): Boolean = true
    }
}
