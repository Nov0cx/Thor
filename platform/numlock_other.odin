#+build darwin, freebsd, openbsd, netbsd
package platform

// No NumLock state here; a Mac keypad always types digits.
num_lock_on :: proc() -> bool {
    return true
}
