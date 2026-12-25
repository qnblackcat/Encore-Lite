// Calls to functions that iOS 16 lacks return zero instead of crashing.
//
// A rewritten app weak-links every function import iOS 16 does not provide, so
// the slot stays NULL and the first call jumps to address 0. Newer-iOS entry points
// are overwhelmingly small conveniences (feedback, availability queries, accessors,
// builders for features that do not exist here), and returning zero/nil is the
// least harmful answer.
//
// Which slots are safe to fill is decided at rewrite time (scripts/rewrite_app.py):
// a weak import that is only ever *called* through a `__stubs` entry, and whose slot
// no other code loads (an `if (&function)` existence check would), is bound to this
// library's ordinal while staying weak. This library exports no such name, so dyld
// leaves the slot NULL, and here the slots bound to our own ordinal and still NULL
// get a stand-in. Existence-checked functions keep their original provider and stay NULL.
//
// Each filled slot gets its own 8-byte thunk, so a call can be attributed. With
// /private/var/tmp/encore-log-missing present, the first call of each function is
// appended to /private/var/tmp/encore-missing-calls.txt as "<pid> <image> <symbol>".
#include "CompatLibrary.h"
#include "ChainedImports.h"
#include "SectionABI.h"
#include <dlfcn.h>
#include <fcntl.h>
#include <mach-o/dyld.h>
#include <mach-o/fixup-chains.h>
#include <mach-o/getsect.h>
#include <mach-o/loader.h>
#include <mach/mach.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

enum { kThunkCount = 4096 };

extern const char encoreMissingThunks[] __asm__("_encoreMissingThunks");

static const char *gNames[kThunkCount];
static const char *gImages[kThunkCount];
static uintptr_t gResults[kThunkCount];
extern const char encoreEmptyTupleMetadata[] __asm__("_$sytN");
extern const char encoreEmptyArrayStorage[] __asm__("__swiftEmptyArrayStorage");
extern const char encoreEmptySetSingleton[] __asm__("__swiftEmptySetSingleton");
extern const char encoreEmptyDictionarySingleton[] __asm__("__swiftEmptyDictionarySingleton");
static uint8_t gSeen[kThunkCount];
static unsigned gUsed;

// Conservative Swift 5 mangling parser for detecting non-optional Array/Set/Dictionary return types
// (Say<T>G, Shy<T>G, SDy<K><V>G). Any unrecognized construct returns -1 so unknown symbols fall back to 0.
static ptrdiff_t skipIdent(const char *s, size_t i, size_t end) {
    if (i >= end) return -1;
    if (s[i] >= '1' && s[i] <= '9') {
        size_t len = 0;
        while (i < end && s[i] >= '0' && s[i] <= '9') {
            size_t digit = (size_t)(s[i] - '0');
            if (len > (end - i) / 10) return -1;
            len = len * 10 + digit;
            i++;
        }
        return (len <= end - i) ? (ptrdiff_t)(i + len) : -1;
    }
    if (s[i] == '0') {
        i++;
        if (i < end && s[i] == '0') {
            i++;
            if (i >= end || s[i] < '1' || s[i] > '9') return -1;
            return skipIdent(s, i, end);
        }
        bool hasWordSubsts = true;
        while (i < end) {
            char c = s[i];
            if (c == '0') return (ptrdiff_t)(i + 1);
            if (c >= '1' && c <= '9') {
                ptrdiff_t next = skipIdent(s, i, end);
                if (next < 0) return -1;
                i = (size_t)next;
                if (!hasWordSubsts) return (ptrdiff_t)i;
            } else if (c >= 'a' && c <= 'z') {
                i++;
            } else if (c >= 'A' && c <= 'Z') {
                i++;
                hasWordSubsts = false;
            } else {
                return -1;
            }
        }
    }
    return -1;
}

static ptrdiff_t skipIndex(const char *s, size_t i, size_t end) {
    if (i >= end) return -1;
    if (s[i] == '_') return (ptrdiff_t)(i + 1);
    if (s[i] >= '0' && s[i] <= '9') {
        while (i < end && s[i] >= '0' && s[i] <= '9') i++;
        if (i < end && s[i] == '_') return (ptrdiff_t)(i + 1);
    }
    return -1;
}

static ptrdiff_t skipSubstitution(const char *s, size_t i, size_t end) {
    i++;
    if (i >= end) return -1;
    if (s[i] >= 'A' && s[i] <= 'Z') return (ptrdiff_t)(i + 1);
    if (s[i] >= 'a' && s[i] <= 'z') {
        while (i < end && s[i] >= 'a' && s[i] <= 'z') i++;
        return (i < end && s[i] >= 'A' && s[i] <= 'Z') ? (ptrdiff_t)(i + 1) : -1;
    }
    if (s[i] >= '0' && s[i] <= '9') {
        while (i < end && s[i] >= '0' && s[i] <= '9') i++;
        return (i < end && ((s[i] >= 'A' && s[i] <= 'Z') || (s[i] >= 'a' && s[i] <= 'z'))) ? (ptrdiff_t)(i + 1) : -1;
    }
    return -1;
}

static bool isStdlibSimpleType(char c) {
    return strchr("iubfdSBqvwypPRMrtTUWXYZNOQIEFGHJKL", c) != NULL;
}

static ptrdiff_t parseType(const char *s, size_t i, size_t end, int depth);

static ptrdiff_t parseTypeListItem(const char *s, size_t i, size_t end, int depth, int *count) {
    if (i + 2 < end && s[i] == 'S' && s[i + 1] >= '2' && s[i + 1] <= '9' && isStdlibSimpleType(s[i + 2])) {
        *count = s[i + 1] - '0';
        return (ptrdiff_t)(i + 3);
    }
    ptrdiff_t next = parseType(s, i, end, depth);
    if (next < 0) return -1;
    *count = 1;
    return next;
}

// Parses only a bare Say<T>G / Shy<T>G / SDy<K><V>G without consuming trailing Optional (`Sg`) or other modifiers.
static ptrdiff_t parseCollectionOnly(const char *s, size_t i, size_t end, int depth) {
    if (depth > 16 || i + 3 >= end || s[i] != 'S') return -1;
    char kind = s[i + 1];
    if ((kind != 'a' && kind != 'h' && kind != 'D') || s[i + 2] != 'y') return -1;
    size_t p = i + 3;
    int argc = 0;
    while (p < end && s[p] != 'G') {
        int cnt = 0;
        ptrdiff_t next = parseTypeListItem(s, p, end, depth + 1, &cnt);
        if (next < 0) return -1;
        p = (size_t)next;
        argc += cnt;
    }
    if (p >= end || s[p] != 'G') return -1;
    return argc == (kind == 'D' ? 2 : 1) ? (ptrdiff_t)(p + 1) : -1;
}

static size_t consumeFuncAttrs(const char *s, size_t i, size_t end) {
    size_t p = i;
    while (p < end) {
        if (s[p] == 'c') return p + 1;
        if (s[p] == 'K') {
            p++;
        } else if (s[p] == 'Y' && p + 1 < end && strchr("abcBKiAgun", s[p + 1])) {
            p += 2;
        } else if (s[p] == 'X' && p + 1 < end && strchr("EBbfeFCcpm", s[p + 1])) {
            p += 2;
        } else {
            break;
        }
    }
    return i;
}

static ptrdiff_t parseNominalChain(const char *s, size_t i, size_t end) {
    size_t p = i;
    bool got = false;
    while (p < end) {
        if (s[p] == 'A') {
            ptrdiff_t next = skipSubstitution(s, p, end);
            if (next < 0) break;
            p = (size_t)next;
            if (p < end && s[p] == 'E') {
                p++;
            } else {
                got = true;
            }
            continue;
        }
        if (s[p] >= '0' && s[p] <= '9') {
            ptrdiff_t next = skipIdent(s, p, end);
            if (next < 0 || (size_t)next >= end) break;
            size_t pos = (size_t)next;
            char tag = s[pos];
            if (tag == 'V' || tag == 'C' || tag == 'O' || tag == 'P' || tag == 'a') {
                p = pos + 1;
                got = true;
                continue;
            }
            if (tag == 'E') {
                p = pos + 1;
                continue;
            }
            if (tag == 'Q' && pos + 1 < end && (s[pos + 1] == 'z' || s[pos + 1] == 'a')) {
                p = pos + 2;
                got = true;
                continue;
            }
            if (tag == 'L' && pos + 1 < end && s[pos + 1] == 'L') {
                p = pos + 2;
                continue;
            }
            if (tag == '_' && pos + 1 < end) {
                if (s[pos + 1] == 'p') {
                    p = pos + 2;
                    got = true;
                    continue;
                }
                size_t q = pos + 1;
                bool matchedQZ = false;
                while (q < end && s[q] >= '0' && s[q] <= '9') {
                    ptrdiff_t q2 = skipIdent(s, q, end);
                    if (q2 < 0 || (size_t)q2 >= end) break;
                    size_t qpos = (size_t)q2;
                    if (qpos + 1 < end && s[qpos] == 'Q' && s[qpos + 1] == 'Z') {
                        p = qpos + 2;
                        got = true;
                        matchedQZ = true;
                        break;
                    }
                    if (s[qpos] == '_') {
                        q = qpos + 1;
                        continue;
                    }
                    break;
                }
                if (matchedQZ) continue;
            }
        }
        break;
    }
    return got ? (ptrdiff_t)p : -1;
}

static ptrdiff_t parseType(const char *s, size_t i, size_t end, int depth) {
    if (depth > 16 || i >= end) return -1;
    ptrdiff_t cur = -1;
    char c = s[i];
    if (c == 'S') {
        if (i + 1 >= end) return -1;
        char c2 = s[i + 1];
        if (c2 == 'a' || c2 == 'h' || c2 == 'D') {
            cur = parseCollectionOnly(s, i, end, depth);
        } else if (c2 == 'o' || c2 == 'C' || c2 == 's') {
            cur = parseNominalChain(s, i + 2, end);
        } else if (c2 == 'c') {
            if (i + 2 < end && strchr("PTtfEegGhIiMmSsAaCcpr", s[i + 2]))
                cur = (ptrdiff_t)(i + 3);
            else
                cur = parseNominalChain(s, i + 2, end);
        } else if (isStdlibSimpleType(c2)) {
            cur = (ptrdiff_t)(i + 2);
        } else {
            return -1;
        }
    } else if (c == 's') {
        cur = parseNominalChain(s, i + 1, end);
    } else if (c == 'A') {
        cur = skipSubstitution(s, i, end);
        if (cur < 0) return -1;
        size_t p = (size_t)cur;
        while (p < end) {
            if (s[p] == 'E') {
                p++;
                continue;
            }
            if (s[p] == 'A') {
                ptrdiff_t sub = skipSubstitution(s, p, end);
                if (sub >= 0 && (size_t)sub < end && s[sub] == 'E') {
                    p = (size_t)sub + 1;
                    continue;
                }
            }
            if (s[p] >= '0' && s[p] <= '9') {
                ptrdiff_t id = skipIdent(s, p, end);
                if (id >= 0 && (size_t)id < end) {
                    size_t ipos = (size_t)id;
                    char tag = s[ipos];
                    if (tag == 'V' || tag == 'C' || tag == 'O' || tag == 'P' || tag == 'a' || tag == 'E') {
                        p = ipos + 1;
                        continue;
                    }
                    if (tag == '_' && ipos + 1 < end && s[ipos + 1] == 'p') {
                        p = ipos + 2;
                        continue;
                    }
                    if (tag == 'Q' && ipos + 1 < end && (s[ipos + 1] == 'z' || s[ipos + 1] == 'a')) {
                        p = ipos + 2;
                        continue;
                    }
                }
            }
            break;
        }
        cur = (ptrdiff_t)p;
    } else if (c == 'y') {
        if (i + 1 < end && (s[i + 1] == 'p' || s[i + 1] == 't')) cur = (ptrdiff_t)(i + 2);
        else if (i + 2 < end && s[i + 1] == 'X' && s[i + 2] == 'l') cur = (ptrdiff_t)(i + 3);
        else return -1;
    } else if (c == 'x') {
        cur = (ptrdiff_t)(i + 1);
    } else if (c == 'q') {
        if (i + 1 < end && s[i + 1] == 'd') {
            ptrdiff_t p = skipIndex(s, i + 2, end);
            cur = p >= 0 ? skipIndex(s, (size_t)p, end) : -1;
        } else {
            cur = skipIndex(s, i + 1, end);
        }
    } else if (c >= '0' && c <= '9') {
        ptrdiff_t p = skipIdent(s, i, end);
        if (p < 0) return -1;
        size_t pos = (size_t)p;
        if (pos + 1 < end && s[pos] == 'Q' && (s[pos + 1] == 'z' || s[pos + 1] == 'a'))
            cur = (ptrdiff_t)(pos + 2);
        else if (pos + 1 < end && s[pos] == '_' && s[pos + 1] >= '0' && s[pos + 1] <= '9')
            cur = parseNominalChain(s, i, end);
        else
            cur = parseNominalChain(s, pos, end);
    } else {
        return -1;
    }
    if (cur < 0) return -1;

    size_t p = (size_t)cur;
    while (p < end) {
        if (p + 1 < end && s[p] == 'S' && s[p + 1] == 'g') { p += 2; continue; }
        if (p + 1 < end && s[p] == '_' && s[p + 1] == 'p') { p += 2; continue; }
        if (p + 1 < end && s[p] == 'X' && (s[p + 1] == 'p' || s[p + 1] == 'm')) { p += 2; continue; }
        if (strchr("pmzhnd", s[p])) { p++; continue; }
        if (s[p] == 'y') {
            if (p + 1 < end && strchr("cKXY", s[p + 1])) {
                size_t next = consumeFuncAttrs(s, p + 1, end);
                if (next > p + 1) { p = next; continue; }
                break;
            }
            size_t q = p + 1;
            bool ok = false;
            while (q < end) {
                if (s[q] == 'G') { ok = true; q++; break; }
                if (s[q] == '_') { q++; continue; }
                int cnt = 0;
                ptrdiff_t next = parseTypeListItem(s, q, end, depth + 1, &cnt);
                if (next < 0) break;
                q = (size_t)next;
            }
            if (ok) { p = q; continue; }
            break;
        }
        if (s[p] >= '0' && s[p] <= '9') {
            ptrdiff_t id = skipIdent(s, p, end);
            if (id >= 0 && (size_t)id + 1 < end && s[id] == 'Q' && (s[id + 1] == 'z' || s[id + 1] == 'a')) {
                p = (size_t)id + 2;
                continue;
            }
        }
        break;
    }
    return (ptrdiff_t)p;
}

static bool parseParamType(const char *s, size_t i, size_t end) {
    if (i >= end) return false;
    if (i + 1 == end && s[i] == 'y') return true;
    if (parseType(s, i, end, 0) == (ptrdiff_t)end) return true;
    if (s[end - 1] == 't') {
        ptrdiff_t first = parseType(s, i, end - 1, 0);
        if (first < 0 || (size_t)first >= end - 1 || s[first] != '_') return false;
        size_t p = (size_t)first + 1;
        while (p < end - 1) {
            int cnt = 0;
            ptrdiff_t next = parseTypeListItem(s, p, end - 1, 1, &cnt);
            if (next < 0) return false;
            p = (size_t)next;
        }
        return p == end - 1;
    }
    return false;
}

static bool endsWith(const char *s, size_t n, const char *suffix) {
    size_t m = strlen(suffix);
    return n >= m && !memcmp(s + n - m, suffix, m);
}

static uintptr_t emptyCollectionSingleton(char kind) {
    if (kind == 'h') return (uintptr_t)encoreEmptySetSingleton;
    if (kind == 'a') return (uintptr_t)encoreEmptyArrayStorage;
    if (kind == 'D') return (uintptr_t)encoreEmptyDictionarySingleton;
    return 0;
}

// Returns the empty immortal singleton for missing Swift getters/functions whose direct return type
// is non-optional Swift.Set, Swift.Array, or Swift.Dictionary, or 0 otherwise.
static uintptr_t fallbackResult(const char *name) {
    size_t n = strlen(name);
    if (n <= 4 || strncmp(name, "_$s", 3)) return 0;
    if (endsWith(name, n, "Ma")) return (uintptr_t)(encoreEmptyTupleMetadata + sizeof(void *));
    if (strstr(name, "YaF") || strstr(name, "YaK") || strstr(name, "YaA")) return 0;

    enum { kNone, kGetter, kFunc } mode = kNone;
    size_t sigEnd = n;
    static const char *const getterSuffixes[] = {"vgZTj", "vgTj", "vgZ", "vg"};
    for (size_t i = 0; i < sizeof getterSuffixes / sizeof *getterSuffixes; i++) {
        if (endsWith(name, n, getterSuffixes[i])) {
            mode = kGetter;
            sigEnd = n - strlen(getterSuffixes[i]);
            break;
        }
    }
    if (mode == kNone) {
        static const char *const subSuffixes[] = {"igZTj", "igTj", "igZ", "ig"};
        for (size_t i = 0; i < sizeof subSuffixes / sizeof *subSuffixes; i++) {
            if (endsWith(name, n, subSuffixes[i])) {
                mode = kFunc;
                sigEnd = n - strlen(subSuffixes[i]);
                if (sigEnd > 3 && name[sigEnd - 1] == 'c') sigEnd--;
                break;
            }
        }
    }
    if (mode == kNone) {
        static const char *const excluded[] = {"cfC", "cfc", "fC", "fc", "fD", "fd", "FWC", "FTW", "FTq", "FZTq", "FZTjTq"};
        for (size_t i = 0; i < sizeof excluded / sizeof *excluded; i++)
            if (endsWith(name, n, excluded[i])) return 0;
        static const char *const funcSuffixes[] = {"FZTj", "FTj", "FZ", "F"};
        for (size_t i = 0; i < sizeof funcSuffixes / sizeof *funcSuffixes; i++) {
            if (endsWith(name, n, funcSuffixes[i])) {
                mode = kFunc;
                sigEnd = n - strlen(funcSuffixes[i]);
                break;
            }
        }
    }
    if (mode == kNone || sigEnd <= 5) return 0;
    if (mode == kFunc) {
        if (sigEnd >= 2 && name[sigEnd - 2] == 'Y' && name[sigEnd - 1] == 'K') return 0;
        if (name[sigEnd - 1] == 'K') sigEnd--;
    }

    enum { kPrevOther, kPrevIdent, kPrevY, kPrevUnder } prev = kPrevOther;
    for (size_t i = 3; i < sigEnd; ) {
        char c = name[i];
        if (c >= '0' && c <= '9') {
            ptrdiff_t next = skipIdent(name, i, sigEnd);
            if (next > (ptrdiff_t)i) {
                prev = kPrevIdent;
                i = (size_t)next;
                continue;
            }
            prev = kPrevOther;
            i++;
        } else if (c == 'A') {
            ptrdiff_t next = skipSubstitution(name, i, sigEnd);
            prev = kPrevOther;
            i = (next > (ptrdiff_t)i) ? (size_t)next : i + 1;
        } else if (c == 'S' && i + 2 < sigEnd && (name[i + 1] == 'a' || name[i + 1] == 'h' || name[i + 1] == 'D') && name[i + 2] == 'y') {
            bool validPrev = (mode == kGetter) ? (prev == kPrevIdent) : (prev == kPrevIdent || prev == kPrevY || prev == kPrevUnder);
            if (validPrev) {
                ptrdiff_t after = parseCollectionOnly(name, i, sigEnd, 0);
                if (after >= 0) {
                    if (mode == kGetter && (size_t)after == sigEnd)
                        return emptyCollectionSingleton(name[i + 1]);
                    if (mode == kFunc && (size_t)after < sigEnd && parseParamType(name, (size_t)after, sigEnd))
                        return emptyCollectionSingleton(name[i + 1]);
                }
            }
            prev = kPrevOther;
            i += 3;
        } else if (c == 'S' && i + 1 < sigEnd) {
            prev = kPrevOther;
            i += 2;
        } else {
            prev = (c == 'y') ? kPrevY : (c == '_' ? kPrevUnder : kPrevOther);
            i++;
        }
    }
    return 0;
}

// Returns the value for x0. A type's metadata accessor (`..Ma`) answers with the empty
// tuple's metadata, so code that builds on the missing type sees a zero-size, complete type.
// Missing getters/functions returning a non-optional Swift Set, Array, or Dictionary answer with
// the stdlib's immortal empty collection singleton so callers reading count/storage do not dereference NULL.
uintptr_t encoreMissingCalled(unsigned index) {
    static int logging = -1;
    if (index >= kThunkCount) return 0;
    const char *name = gNames[index];
    if (gSeen[index]) return gResults[index];
    const uintptr_t result = gResults[index] = fallbackResult(name);
    __atomic_store_n(&gSeen[index], 1, __ATOMIC_RELEASE);
    if (logging < 0) logging = access("/private/var/tmp/encore-log-missing", F_OK) == 0;
    if (!logging) return result;
    int fd = open("/private/var/tmp/encore-missing-calls.txt", O_WRONLY | O_CREAT | O_APPEND, 0644);
    if (fd < 0) return result;
    dprintf(fd, "%d %s %s\n", getpid(), gImages[index], gNames[index]);
    close(fd);
    return result;
}

typedef struct {
    const struct section_64 *got, *lazy, *stubs;
    const struct segment_command_64 *linkedit;
    const struct linkedit_data_command *fixups;
    unsigned compatOrdinal;
} ImageInfo;

static void scanCommands(const struct mach_header_64 *mh, ImageInfo *info) {
    unsigned ordinal = 0;
    const struct load_command *lc = (const void *)(mh + 1);
    for (uint32_t i = 0; i < mh->ncmds; i++, lc = (const void *)((const char *)lc + lc->cmdsize)) {
        if (lc->cmd == LC_SEGMENT_64) {
            const struct segment_command_64 *seg = (const void *)lc;
            if (!strcmp(seg->segname, SEG_LINKEDIT)) info->linkedit = seg;
            const struct section_64 *sect = (const void *)(seg + 1);
            for (uint32_t s = 0; s < seg->nsects; s++)
                if (!strcmp(sect[s].sectname, "__got")) info->got = &sect[s];
                else if (!strcmp(sect[s].sectname, "__la_symbol_ptr")) info->lazy = &sect[s];
                else if (!strcmp(sect[s].sectname, "__stubs")) info->stubs = &sect[s];
        } else if (lc->cmd == LC_DYLD_CHAINED_FIXUPS) {
            info->fixups = (const void *)lc;
        } else if (lc->cmd == LC_LOAD_DYLIB || lc->cmd == LC_LOAD_WEAK_DYLIB || lc->cmd == LC_REEXPORT_DYLIB ||
                   lc->cmd == LC_LOAD_UPWARD_DYLIB || lc->cmd == LC_LAZY_LOAD_DYLIB) {
            ordinal++;
            const struct dylib_command *dl = (const void *)lc;
            if (encoreIsCompatLibrary((const char *)lc + dl->dylib.name.offset)) info->compatOrdinal = ordinal;
        }
    }
}

// Mirrors scripts/rewrite_app.py (plain_function_name, STAND_IN_MODULES): an app rewritten by
// an earlier version may carry bindings that no longer qualify.
static bool eligible(const char *name, bool relinked) {
    size_t n = strlen(name);
    if (relinked && strncmp(name, "_$s", 3)) return strncmp(name, "_OBJC_", 6) != 0;   // C functions
    if (strncmp(name, "_$s", 3)) return false;
    if (strstr(name, "YaF") || strstr(name, "YaK") || strstr(name, "YaA")) return false;
    static const char *const nonFunction[] = {"Mn", "Mp", "Mc", "MV", "VN", "ON", "CN", "WP", "Wl", "Tl", "Tq",
                                              "Tn", "QOMQ", "Mo", "MF", "Ml", "TL", "Tb", "Tu", "vM", "vr"};
    for (size_t i = 0; i < sizeof nonFunction / sizeof *nonFunction; i++) {
        size_t m = strlen(nonFunction[i]);
        if (n >= m && !strcmp(name + n - m, nonFunction[i])) return false;
    }
    static const char *const modules[] = {"SwiftUI", "SwiftUICore", "UIKit", "Foundation", "CoreGraphics", "Combine",
                                          "Swift", "Observation", "StoreKit"};
    const char *p = name + 3;
    if (relinked) return true;                  // Apple frameworks relinked from iOS 27 (EncoreModern)
    if (*p == 's' || *p == 'S') return true;  // standard library
    char *end;
    unsigned long length = strtoul(p, &end, 10);
    if (end == p) return false;
    for (size_t i = 0; i < sizeof modules / sizeof *modules; i++)
        if (strlen(modules[i]) == length && !strncmp(end, modules[i], length)) return true;
    return false;
}

// GOT slot (unslid vmaddr) an `adrp x16; ldr x16, [x16, #off]; br x16` stub loads.
static uint64_t stubSlot(uint64_t stubAddr, const uint32_t *code) {
    uint32_t adrp = code[0], ldr = code[1];
    if ((adrp & 0x9f00001f) != 0x90000010 || (ldr & 0xffc003ff) != 0xf9400210) return 0;
    int64_t imm = ((int64_t)((adrp >> 5) & 0x7ffff) << 2 | ((adrp >> 29) & 3)) << 12;
    if (imm & (1LL << 32)) imm -= 1LL << 33;
    return ((stubAddr & ~0xfffULL) + imm) + ((ldr >> 10) & 0xfff) * 8;
}

static void fillTable(const struct mach_header_64 *mh, intptr_t slide, const ImageInfo *info, const struct section_64 *table,
                      const struct dyld_chained_fixups_header *fh, const char *path, bool all);

static void fillMissingFunctions(const struct mach_header *header, intptr_t slide) {
    if (header->magic != MH_MAGIC_64) return;
    const struct mach_header_64 *mh = (const void *)header;
    ImageInfo info = {0};
    scanCommands(mh, &info);
    if (!info.compatOrdinal || !info.got || !info.linkedit || !info.fixups) return;

    const char *base = (const char *)(info.linkedit->vmaddr + slide - info.linkedit->fileoff);
    const struct dyld_chained_fixups_header *fh = (const void *)(base + info.fixups->dataoff);
    if (!chainedImportSize(fh)) return;

    // Diagnostic: with /private/var/tmp/encore-log-missing-all present, every weak function
    // import that is called through a stub and still NULL gets a thunk (so the first call of
    // each is logged), whatever its module. Only for finding which function an app needs.
    static int all = -1;
    if (all < 0) all = access("/private/var/tmp/encore-log-missing-all", F_OK) == 0;

    // Cheap first pass: does any weak import point at this library at all?
    bool any = all;
    for (uint32_t i = 0; i < fh->imports_count && !any; i++) {
        ChainedImport imp = chainedImport(fh, i);
        any = imp.weak_import && imp.lib_ordinal == info.compatOrdinal;
    }
    if (!any) return;

    Dl_info dl;
    if (!dladdr(header, &dl) || !dl.dli_fname) return;
    fillTable(mh, slide, &info, info.got, fh, dl.dli_fname, all);
    // Older linkers have a second table, for functions (tweak/patcher/fixups.cpp).
    if (info.lazy) fillTable(mh, slide, &info, info.lazy, fh, dl.dli_fname, all);
}

static void fillTable(const struct mach_header_64 *mh, intptr_t slide, const ImageInfo *info, const struct section_64 *table,
                      const struct dyld_chained_fixups_header *fh, const char *path, bool all) {
    const char *symbols = (const char *)fh + fh->symbols_offset;
    unsigned long selfixSize = 0;
    bool relinked = getsectiondata(mh, "__DATA_DIRTY", "__encore_selfix", &selfixSize) != NULL;
    uint64_t count = table->size / 8;
    uint64_t *original = calloc(count, 8);
    if (!original) return;
    int fd = open(path, O_RDONLY);
    bool ok = fd >= 0 && pread(fd, original, count * 8, table->offset) == (ssize_t)(count * 8);
    if (fd >= 0) close(fd);
    if (ok) {
        const char *image = strrchr(path, '/');
        image = image ? image + 1 : path;
        uint64_t *got = (uint64_t *)(table->addr + slide);
        bool *called = all && info->stubs ? calloc(count, 1) : NULL;
        if (called) {
            const uint32_t *code = (const uint32_t *)(info->stubs->addr + slide);
            for (uint64_t off = 0; off + 12 <= info->stubs->size; off += 12) {
                uint64_t slot = stubSlot(info->stubs->addr + off, code + off / 4);
                if (slot >= table->addr && slot < table->addr + table->size)
                    called[(slot - table->addr) / 8] = true;
            }
        }
        for (uint64_t i = 0; i < count; i++) {
            uint64_t raw = original[i];
            if (!(raw >> 63) || got[i]) continue;
            uint32_t ordinal = raw & 0xffffff;
            if (ordinal >= fh->imports_count) continue;
            ChainedImport imp = chainedImport(fh, ordinal);
            if (gUsed >= kThunkCount || !imp.weak_import) continue;
#ifndef ENCORE_MODERN
            // WeakAvailability supplies this initializer and its matching
            // metadata together. A generic thunk would hide the missing slot.
            if (!strcmp(symbols + imp.name_offset, LEGACY_SECTION SECTION_CREATE)) continue;
#endif
            bool diag = called && called[i] && strncmp(symbols + imp.name_offset, "_OBJC_", 6);
            if (!diag && (imp.lib_ordinal != info->compatOrdinal || !eligible(symbols + imp.name_offset, relinked))) continue;
            if (diag && strlen(symbols + imp.name_offset) > 3 && !strncmp(symbols + imp.name_offset, "_$s", 3)) {
                const char *n = symbols + imp.name_offset; size_t l = strlen(n);
                const char *t = n + l - 2;
                if (!strcmp(t, "Mn") || !strcmp(t, "Tu")) continue;
            }
            gNames[gUsed] = symbols + imp.name_offset;
            gImages[gUsed] = image;
            vm_protect(mach_task_self(), (vm_address_t)&got[i], 8, false, VM_PROT_READ | VM_PROT_WRITE);
            got[i] = (uint64_t)(uintptr_t)(encoreMissingThunks + 8 * gUsed);
            gUsed++;
        }
        free(called);
    }
    free(original);
}

__attribute__((constructor))
static void installMissingFunctions(void) {
    _dyld_register_func_for_add_image(fillMissingFunctions);
}

// Swift 6 coroutine accessors (`_read`/`_modify` in the yield-once-2 convention) allocate their
// frame through this runtime function. iOS 16's runtime has no such entry point. The frame is freed
// with the ordinary heap deallocator, so plain malloc is a faithful implementation.
__attribute__((visibility("default")))
void *swift_coroFrameAlloc(size_t size, uint32_t allocatorId) {
    (void)allocatorId;
    return malloc(size ? size : 1);
}
