#pragma once

// Decrypt every arm64 Mach-O below `src` that is still encrypted in the copy `dst`, without starting the app: the
// kernel decrypts pages of a mapping made with mremap_encrypted, which is what dyld does for a framework.
// Returns how many were decrypted.
int decrypt_direct(const char *src, const char *dst);
