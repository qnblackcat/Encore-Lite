// The converter of encore-patch (tweak/patcher/metallib.cpp), for shaders an app has in memory. See MetalVersions.m.
#include "../../tweak/patcher/metallib.cpp"

#include <cstdlib>

// Each function has the SHA-256 of its code next to it. iOS 16 ends the app with "Corrupted library" if they do not fit, newer systems
// do not mind, and Tesla's shaders were changed after they were compiled. Returns how many were corrected.
static int correctHashes(std::vector<uint8_t> &d) {
    auto u64at = [&](size_t at) { return load<u64>(d, at); };
    const u64 list = u64at(24), code = u64at(72);
    int corrected = 0;
    size_t at = list + 4;
    for (u32 i = 0, n = load<u32>(d, list); i < n; i++) {
        const u32 size = load<u32>(d, at);
        if (size < 8) fail("bad function entry");
        size_t hash = 0; u64 offset = 0, length = 0;
        for (size_t q = at + 4; q + 6 <= at + size && memcmp(&d.at(q), "ENDT", 4); ) {
            const u16 bytes = load<u16>(d, q + 4);
            if (!memcmp(&d.at(q), "HASH", 4) && bytes == 32) hash = q + 6;
            else if (!memcmp(&d.at(q), "OFFT", 4) && bytes == 24) offset = u64at(q + 6 + 16);
            else if (!memcmp(&d.at(q), "MDSZ", 4) && bytes == 8) length = u64at(q + 6);
            q += 6 + (size_t)bytes;
        }
        if (hash && length && code <= d.size() && offset <= d.size() - code && length <= d.size() - code - offset && hash + 32 <= d.size()) {
            unsigned char now[32];
            CC_SHA256(d.data() + code + offset, (CC_LONG)length, now);
            if (memcmp(now, d.data() + hash, 32)) { memcpy(d.data() + hash, now, 32); corrected++; }
        }
        at += size;
    }
    return corrected;
}

extern "C" __attribute__((visibility("hidden")))
void *encore_retarget_shaders(const void *data, size_t size, size_t *length, int *converted, int *failed) {
    try {
        if (size < 88 || memcmp(data, "MTLB", 4)) return nullptr;
        const uint8_t *bytes = static_cast<const uint8_t *>(data);
        std::vector<uint8_t> library(bytes, bytes + size);
        const int corrected = correctHashes(library);
        MetallibResult r = encore_retarget_metallib(library);
        *converted = r.converted + corrected; *failed = r.failed;
        if (!r.data.empty()) library = std::move(r.data);
        else if (!corrected) return nullptr;
        void *copy = malloc(library.size());
        if (!copy) return nullptr;
        memcpy(copy, library.data(), library.size());
        *length = library.size();
        return copy;
    } catch (const std::exception &) { return nullptr; }
}
