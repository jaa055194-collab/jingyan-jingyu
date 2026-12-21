package com.jingyu.client_flutter.push

/**
 * R3/N2 durable device-binding store. The binding is the host's proof that
 * this device may receive vendor pushes for one account at one generation.
 * Without an active binding the worker only compensates generation-0
 * sync-path rows; it never invents a binding.
 */
interface PushBindingStore {
    fun readBinding(): PushBinding?

    fun writeBinding(binding: PushBinding?)
}
