package io.github.christopherkarani.wax

/** The functions of `v2/crates/wax-jni`. */
internal object Native {
    init {
        System.loadLibrary("wax_jni")
    }

    /** Writes into [store] where the opened store is. Gives back a reply, as all but [close] do. */
    @JvmStatic
    external fun open(folder: ByteArray, store: LongArray): ByteArray

    @JvmStatic
    external fun call(store: Long, request: ByteArray): ByteArray

    @JvmStatic
    external fun close(store: Long)
}
