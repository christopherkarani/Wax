package io.github.christopherkarani.wax

import java.lang.ref.PhantomReference
import java.lang.ref.ReferenceQueue
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.locks.ReentrantReadWriteLock
import kotlin.concurrent.read
import kotlin.concurrent.thread
import kotlin.concurrent.write

/** An open store of the engine, until it is closed. */
internal class Store private constructor(private var at: Long) {
    /** Held for reading by whoever uses the store, and for writing to close it. */
    private val lock = ReentrantReadWriteLock()

    fun call(request: ByteArray): ByteArray = lock.read {
        if (at == 0L) throw WaxException("invalid", "the store is closed")
        Native.call(at, request)
    }

    fun close() = lock.write {
        if (at != 0L) Native.close(at)
        at = 0
    }

    companion object {
        fun open(folder: String): Store {
            val at = LongArray(1)
            result(Native.open(folder.toByteArray(), at))
            return Store(at[0])
        }
    }
}

/**
 * Closes the stores that a program left behind without closing them, such as with a screen that is gone.
 * Java has a class for this, but Android only since version 13.
 */
internal object Left {
    private val gone = ReferenceQueue<Wax>()
    private val open = ConcurrentHashMap.newKeySet<Watched>()

    private class Watched(wax: Wax, val store: Store) : PhantomReference<Wax>(wax, gone)

    init {
        thread(isDaemon = true, name = "wax") {
            while (true) {
                val one = gone.remove() as Watched
                open -= one
                one.store.close()
            }
        }
    }

    fun watch(wax: Wax, store: Store) {
        open += Watched(wax, store)
    }
}
