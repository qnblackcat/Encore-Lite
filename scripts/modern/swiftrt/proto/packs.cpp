// Variadic and value generics (Swift 5.9 / 6.2) on the iOS 16 Swift runtime.
//
// The iOS 16 runtime predates parameter packs and integer generic parameters. For a type whose generic
// context has type packs (`struct Predicate<each Input>`) or values (`struct InlineArray<let count: Int, E>`):
//  * its metadata cache key covers one word per *parameter*, while such types also pass pack shapes and
//    values as key arguments, so distinct instantiations collide;
//  * pack arguments are not uniqued, so a caller's on-stack pack would be stored in the metadata;
//  * checkTransitiveCompleteness / findAnyTransitiveMetadata read every key argument as type metadata
//    (a pack count of 1 is dereferenced as a metadata pointer).
//
// So swift_getGenericMetadata is hooked (ellekit, as shims/runtime/compat.c does for type-by-name lookup) and
// such types are instantiated here: packs are uniqued (swift_allocateMetadataPack semantics of the 5.9+
// runtime), the type's own instantiation and completion functions build the metadata, and the result is
// marked as canonical statically-specialized metadata. performOnMetadataCache in the iOS 16 runtime treats
// such metadata as complete without looking at its arguments, which keeps every iOS 16 walk (state checks,
// transitive completeness of e.g. Optional<Predicate<String>>) away from pack and value arguments.
//
// Also here: swift_allocateMetadataPack / swift_allocateWitnessTablePack (absent from iOS 16), and
// swift_cvw_allocateGenericValueMetadataWithLayoutString, which must allocate the Swift 5.9+ metadata header
// (layout string + value witnesses): iOS 16's swift_allocateGenericValueMetadata has no layout-string slot, so
// the layout string stored by swift_cvw_initStructMetadataWithLayoutString would land before the allocation.
#include "../../../../shims/common/ElleKit.h"
#include "swift/ABI/Metadata.h"
#include "swift/Runtime/Metadata.h"
#include <dlfcn.h>
#include <mach-o/getsect.h>
#include <mach/mach.h>
#include <pthread.h>
#include <sched.h>
#include <unistd.h>
#include <cstdlib>
#include <cstring>

using namespace swift;

// Zeroed, permanent metadata memory.
static void *encoreAllocMetadata(size_t size, size_t align) {
  void *p = nullptr;
  if (align < sizeof(void *)) align = sizeof(void *);
  if (posix_memalign(&p, align, size ? size : 1) != 0) __builtin_trap();
  memset(p, 0, size);
  return p;
}

// ----------------------------------------------------------------------------------------------- packs

namespace {
struct PackNode {
  PackNode *next;
  size_t hash;
  size_t count;          // read by TargetPackPointer::getNumElements at elements[-1]
  const void *elements[];
};
constexpr size_t kPackBuckets = 1024;
PackNode *packTable[2][kPackBuckets];
pthread_mutex_t packLock = PTHREAD_MUTEX_INITIALIZER;

size_t hashWords(const void *const *words, size_t count, size_t seed) {
  size_t h = seed ^ (count * 0x9e3779b97f4a7c15ULL);
  for (size_t i = 0; i < count; i++) h = (h ^ (size_t)words[i]) * 0x100000001b3ULL;
  return h;
}

const void *uniquePack(const void *const *ptr, size_t count, int kind) {
  if ((uintptr_t)ptr & 1) return ptr;   // already on the heap (uniqued)
  size_t h = hashWords(ptr, count, (size_t)kind);
  pthread_mutex_lock(&packLock);
  PackNode **bucket = &packTable[kind][h % kPackBuckets];
  for (PackNode *n = *bucket; n; n = n->next)
    if (n->hash == h && n->count == count && !memcmp(n->elements, ptr, count * sizeof(void *))) {
      pthread_mutex_unlock(&packLock);
      return (const void *)((uintptr_t)n->elements | 1);
    }
  auto *n = (PackNode *)encoreAllocMetadata(sizeof(PackNode) + count * sizeof(void *), alignof(void *));
  n->hash = h;
  n->count = count;
  memcpy(n->elements, ptr, count * sizeof(void *));
  n->next = *bucket;
  *bucket = n;
  pthread_mutex_unlock(&packLock);
  return (const void *)((uintptr_t)n->elements | 1);
}
} // namespace

SWIFT_RUNTIME_EXPORT SWIFT_CC(swift)
const Metadata *const *swift::swift_allocateMetadataPack(const Metadata *const *ptr, size_t count) {
  return (const Metadata *const *)uniquePack((const void *const *)ptr, count, 0);
}

SWIFT_RUNTIME_EXPORT SWIFT_CC(swift)
const WitnessTable *const *swift::swift_allocateWitnessTablePack(const WitnessTable *const *ptr, size_t count) {
  return (const WitnessTable *const *)uniquePack((const void *const *)ptr, count, 1);
}

// Copy key arguments into dst, heap-allocating (uniquing) metadata and witness-table packs.
static void installKeyArguments(const TypeContextDescriptor *description, const void **dst,
                                const void *const *src) {
  const auto &context = *description->getGenericContext();
  const auto &header = context.getGenericContextHeader();
  memcpy(dst, src, header.NumKeyArguments * sizeof(void *));
  if (!header.Flags.hasTypePacks()) return;
  auto shapes = context.getGenericPackShapeDescriptors();
  for (const auto &pack : shapes) {
    size_t count = reinterpret_cast<size_t>(dst[pack.ShapeClass]);
    dst[pack.Index] = uniquePack(reinterpret_cast<const void *const *>(dst[pack.Index]), count,
                                 pack.Kind == GenericPackKind::Metadata ? 0 : 1);
  }
}

// ------------------------------------------------------------------- value metadata with layout string

extern "C" SWIFT_RUNTIME_EXPORT_ATTRIBUTE
ValueMetadata *swift_cvw_allocateGenericValueMetadataWithLayoutString(
    const ValueTypeDescriptor *description, const void *arguments,
    const GenericValueMetadataPattern *pattern, size_t extraDataSize) {
  // FullMetadata<ValueMetadata> of the 5.9+ ABI: layout string, value witnesses, kind, description.
  size_t totalSize = sizeof(FullMetadata<ValueMetadata>) + extraDataSize;
  auto bytes = (char *)encoreAllocMetadata(totalSize, alignof(void *));
  auto metadata = reinterpret_cast<ValueMetadata *>(bytes + sizeof(ValueMetadata::HeaderType));
  auto fullMetadata = asFullMetadata(metadata);
  if (pattern->hasExtraDataPattern()) {
    void **extraData = reinterpret_cast<void **>(reinterpret_cast<char *>(metadata) + sizeof(ValueMetadata));
    auto extraPattern = pattern->getExtraDataPattern();
    memset(extraData, 0, size_t(extraPattern->OffsetInWords) * sizeof(void *));
    memcpy(extraData + extraPattern->OffsetInWords, extraPattern->Pattern.get(),
           size_t(extraPattern->SizeInWords) * sizeof(void *));
  }
  fullMetadata->setValueWitnesses(pattern->getValueWitnessesPattern());
  metadata->setKind(pattern->getMetadataKind());
  metadata->Description = description;
  installKeyArguments(description,
                      reinterpret_cast<const void **>(metadata) + description->getGenericArgumentOffset(),
                      reinterpret_cast<const void *const *>(arguments));
  return metadata;
}

// -------------------------------------------------------------- pack / value generic instantiation

namespace {
using GetGenericMetadataFn = SWIFT_CC(swift) MetadataResponse (*)(MetadataRequest, const void *const *,
                                                                    const TypeContextDescriptor *);
GetGenericMetadataFn originalGetGenericMetadata;

using InstantiateFn = SWIFT_CC(swift) Metadata *(*)(const TypeContextDescriptor *, const void *,
                                                    const GenericMetadataPattern *);
using CompleteFn = SWIFT_CC(swift) MetadataDependency (*)(const Metadata *, MetadataCompletionContext *,
                                                          const GenericMetadataPattern *);

struct Entry {
  Entry *next;
  const TypeContextDescriptor *description;
  size_t hash;
  unsigned numKeys;
  Metadata *metadata;
  volatile int complete;
  pthread_t builder;
  const void *key[];
};
constexpr size_t kBuckets = 512;
Entry *table[kBuckets];
pthread_mutex_t tableLock = PTHREAD_RECURSIVE_MUTEX_INITIALIZER;

bool needsOwnInstantiation(const TypeContextDescriptor *description) {
  if (!description->isGeneric()) return false;
  auto flags = description->getGenericContext()->getGenericContextHeader().Flags;
  return flags.hasTypePacks() || flags.hasValues();
}

const TypeGenericContextDescriptorHeader &typeHeader(const TypeContextDescriptor *description) {
  return description->getFullGenericContextHeader();
}

pthread_mutex_t pageLock = PTHREAD_MUTEX_INITIALIZER;

// The other threads of the process, paused. Between the two calls nothing may be called that takes a lock one of them can hold:
// kernel calls only, through pointers that are bound already.
class OtherThreads {
  thread_act_array_t threads = nullptr;
  mach_msg_type_number_t count = 0;
  thread_t self = mach_thread_self();

public:
  void pause(decltype(&thread_suspend) suspend) {
    if (task_threads(mach_task_self(), &threads, &count) != KERN_SUCCESS) { threads = nullptr; count = 0; }
    for (mach_msg_type_number_t i = 0; i < count; i++)
      if (threads[i] != self && suspend(threads[i]) != KERN_SUCCESS) threads[i] = self;     // it has ended: do not resume it
  }
  void resume(decltype(&thread_resume) resume) {
    for (mach_msg_type_number_t i = 0; i < count; i++) if (threads[i] != self) resume(threads[i]);
    for (mach_msg_type_number_t i = 0; i < count; i++) mach_port_deallocate(mach_task_self(), threads[i]);
    if (threads) vm_deallocate(mach_task_self(), (vm_address_t)threads, count * sizeof *threads);
    mach_port_deallocate(mach_task_self(), self);
    threads = nullptr; count = 0;
  }
};

// Write over read-only image memory, often on a __TEXT page that also holds code. Call with pageLock held.
// The page is changed in place. Mapping another one over it is refused on A12 and later, where signed code may not be replaced,
// and the kernel takes every permission from the page when it refuses: Claude crashed that way on an M1 iPad, and the retry that
// was here before read the dead page. VM_PROT_COPY is the way the kernel allows. The page loses its execute permission for a
// moment, so the other threads wait.
void writeImage(const void *where, const void *bytes, size_t length) {
  static decltype(&vm_protect) volatile protectPage = vm_protect;
  static decltype(&thread_suspend) volatile suspendThread = thread_suspend;
  static decltype(&thread_resume) volatile resumeThread = thread_resume;
  while (length) {
    vm_address_t at = (vm_address_t)where, page = at & ~(vm_address_t)(vm_page_size - 1), region = page;
    size_t part = page + vm_page_size - at < length ? page + vm_page_size - at : length;
    vm_size_t regionSize = 0;
    vm_region_basic_info_data_64_t info;
    mach_msg_type_number_t count = VM_REGION_BASIC_INFO_COUNT_64;
    mach_port_t object = MACH_PORT_NULL;
    if (vm_region_64(mach_task_self(), &region, &regionSize, VM_REGION_BASIC_INFO_64, (vm_region_info_t)&info, &count,
                     &object) != KERN_SUCCESS)
      __builtin_trap();
    auto protect = protectPage;
    kern_return_t opened = KERN_FAILURE, closed = KERN_SUCCESS;
    for (int attempt = 0; attempt < 64 && opened != KERN_SUCCESS; attempt++) {      // a failure leaves the page as it was
      if (attempt) usleep(1000);
      OtherThreads others;
      if (info.protection & VM_PROT_EXECUTE) others.pause(suspendThread);
      opened = protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ | VM_PROT_WRITE | VM_PROT_COPY);
      if (opened == KERN_SUCCESS) {
        for (size_t i = 0; i < part; i++) ((volatile char *)at)[i] = ((const char *)bytes)[i];
        closed = protect(mach_task_self(), page, vm_page_size, false, info.protection);
        if (closed != KERN_SUCCESS) closed = protect(mach_task_self(), page, vm_page_size, false, VM_PROT_READ);
      }
      others.resume(resumeThread);
    }
    if (opened != KERN_SUCCESS || closed != KERN_SUCCESS) __builtin_trap();
    where = (const char *)where + part;
    bytes = (const char *)bytes + part;
    length -= part;
  }
}

// Change the flags word of a descriptor or pattern, once: `change` returns false if there is nothing to do.
template <typename Flags, typename Change>
void changeFlags(const Flags *flags, Change change) {
  static_assert(sizeof(Flags) == 4, "one word");
  pthread_mutex_lock(&pageLock);
  Flags changed = *flags;
  if (change(changed)) writeImage(flags, &changed, sizeof changed);
  pthread_mutex_unlock(&pageLock);
}

// In a conformance that depends on a pack (`extension Tuple: View where repeat each T: View`) descriptions of the packs'
// shapes come before the resilient witnesses and the table's pattern. iOS 16 does not know them and reads the pattern from
// the wrong place. Move what follows over them; everything there is a count or a relative pointer.
// The shapes are kept here: hookedGetWitnessTable needs them.
struct PackConformance {
  PackConformance *next;
  const int32_t *descriptor;
  size_t count;
  GenericPackShapeDescriptor shapes[1];
};
PackConformance *packConformances[64];

PackConformance *&packBucket(const void *descriptor) { return packConformances[((uintptr_t)descriptor >> 4) % 64]; }

void straightenConformance(const int32_t *descriptor) {
  uint32_t flags = (uint32_t)descriptor[3], packs = flags >> 24;
  if (!packs) return;
  auto *kept = (PackConformance *)encoreAllocMetadata(sizeof(PackConformance) + packs * sizeof(GenericPackShapeDescriptor), 8);
  const int32_t *to = descriptor + 4 + (flags >> 6 & 1) + 3 * (flags >> 8 & 0xff), *from = to + 2 * packs;
  size_t witnesses = flags >> 16 & 1 ? 1 + 2 * (size_t)from[0] : 0, pattern = flags >> 17 & 1 ? 3 : 0;
  size_t actor = flags >> 19 & 1 ? 2 : 0, count = witnesses + pattern + actor;
  if (count > 4096) return;
  kept->descriptor = descriptor;
  kept->count = packs;
  memcpy(kept->shapes, to, packs * sizeof(GenericPackShapeDescriptor));
  kept->next = packBucket(descriptor);
  __atomic_store_n(&packBucket(descriptor), kept, __ATOMIC_RELEASE);
  int32_t *moved = (int32_t *)malloc((count + 1) * sizeof(int32_t)), shift = (int32_t)(2 * packs * sizeof(int32_t));
  for (size_t i = 0; i < count; i++) {
    bool number = (witnesses && i == 0) || (pattern && i == witnesses);
    moved[i] = number || !from[i] ? from[i] : from[i] + shift;
  }
  if (count) writeImage(to, moved, count * sizeof(int32_t));
  free(moved);
  flags &= 0x00ffffff;
  writeImage(descriptor + 3, &flags, sizeof flags);
}

// Every such conformance of the image a variadic type is in, when the first of its types is made.
void straightenConformances(const TypeContextDescriptor *description) {
  static const void *done[256];
  static size_t count;
  Dl_info image;
  if (!dladdr(description, &image)) return;
  pthread_mutex_lock(&pageLock);
  size_t i = 0;
  while (i < count && done[i] != image.dli_fbase) i++;
  if (i == count && count < 256) {
    done[count++] = image.dli_fbase;
    unsigned long size = 0;
    auto *records = (const int32_t *)getsectiondata((const mach_header_64 *)image.dli_fbase, "__TEXT", "__swift5_proto", &size);
    for (size_t r = 0; records && r < size / sizeof(int32_t); r++)
      if (records[r]) straightenConformance((const int32_t *)((const char *)&records[r] + records[r]));
  }
  pthread_mutex_unlock(&pageLock);
}

void enableTrailingFlags(const GenericMetadataPattern *pattern) {
  changeFlags(&pattern->PatternFlags, [](GenericMetadataPatternFlags &flags) {
    if (flags.hasTrailingFlags()) return false;
    flags.setHasTrailingFlags(true);
    return true;
  });
}

// A class descriptor's method tables follow its generic parameters. iOS 16 does not know the pack shapes that come in
// between and would read them as the tables ("resilient vtable contains out-of-bounds method descriptor"). So the
// tables are located here, the flags that announce them are cleared, and installMethods does the runtime's part.
struct MethodTables {
  MethodTables *next;
  const ClassDescriptor *description;
  const ClassDescriptor::VTableDescriptorHeader *vtable;
  llvm::ArrayRef<MethodDescriptor> methods;
  llvm::ArrayRef<TargetMethodOverrideDescriptor<InProcess>> overrides;
};

const MethodTables *takeMethodTables(const ClassDescriptor *description) {
  static MethodTables *all;
  static pthread_mutex_t lock = PTHREAD_MUTEX_INITIALIZER;
  pthread_mutex_lock(&lock);
  MethodTables *tables = all;
  while (tables && tables->description != description) tables = tables->next;
  if (!tables) {
    tables = (MethodTables *)encoreAllocMetadata(sizeof(MethodTables), alignof(MethodTables));
    tables->description = description;
    tables->vtable = description->getVTableDescriptor();
    tables->methods = description->getMethodDescriptors();
    tables->overrides = description->getMethodOverrideDescriptors();
    tables->next = all;
    all = tables;
    changeFlags(&description->Flags, [](ContextDescriptorFlags &flags) {
      uint16_t kindSpecific = flags.getKindSpecificFlags();
      TypeContextDescriptorFlags typeFlags(kindSpecific);
      typeFlags.class_setHasVTable(false);
      typeFlags.class_setHasOverrideTable(false);
      if (typeFlags.getOpaqueValue() == kindSpecific) return false;
      flags = flags.withKindSpecificFlags(typeFlags.getOpaqueValue());
      return true;
    });
  }
  pthread_mutex_unlock(&lock);
  return tables;
}

// initClassVTable (Metadata.cpp, swift-6.4.2), without default overrides, which no such class has had so far.
void installMethods(ClassMetadata *metadata, const MethodTables *tables) {
  auto *words = reinterpret_cast<void **>(metadata);
  if (tables->vtable) {
    auto offset = tables->vtable->getVTableOffset(tables->description);
    for (size_t i = 0; i < tables->methods.size(); i++) words[offset + i] = tables->methods[i].getImpl();
  }
  for (auto &entry : tables->overrides) {
    auto *base = cast_or_null<ClassDescriptor>(entry.Class.get());
    const MethodDescriptor *method = entry.Method.get();
    if (!base || !method) continue;                     // weakly linked and not there
    auto *vtable = base->getVTableDescriptor();
    auto methods = base->getMethodDescriptors();
    if (needsOwnInstantiation(base)) {
      auto *own = takeMethodTables(base);
      vtable = own->vtable;
      methods = own->methods;
    }
    if (!vtable || method < methods.begin() || method >= methods.end()) __builtin_trap();
    words[vtable->getVTableOffset(base) + (method - methods.data())] = entry.getImpl();
  }
}

size_t trailingFlagsWord(const Metadata *metadata) {
  if (auto *s = dyn_cast<StructMetadata>(metadata)) {
    auto *d = s->getDescription();
    return d->FieldOffsetVectorOffset + (d->NumFields * sizeof(uint32_t) + sizeof(void *) - 1) / sizeof(void *);
  }
  auto *e = cast<EnumMetadata>(metadata);
  return EnumMetadata::getGenericArgumentOffset() +
         e->getDescription()->getFullGenericContextHeader().Base.getNumArguments() + (e->hasPayloadSize() ? 1 : 0);
}

// Value metadata: move it into an allocation with room for trailing flags and set
// IsStaticSpecialization | IsCanonicalStaticSpecialization. Class metadata: set the class flags.
Metadata *markCanonical(Metadata *metadata, const TypeContextDescriptor *description,
                        const GenericMetadataPattern *pattern) {
  if (auto *cls = dyn_cast<ClassMetadata>(metadata)) {
    cls->Flags = ClassFlags(uint32_t(cls->Flags) | uint32_t(ClassFlags::IsStaticSpecialization) |
                            uint32_t(ClassFlags::IsCanonicalStaticSpecialization));
    return metadata;
  }
  if (!isa<StructMetadata>(metadata) && !isa<EnumMetadata>(metadata)) return metadata;
  size_t flagsWord = trailingFlagsWord(metadata);
  const size_t prefix = 2;   // layout string (5.9+ header) + value witnesses
  auto bytes = (void **)encoreAllocMetadata((prefix + flagsWord + 1) * sizeof(void *), alignof(void *));
  auto *moved = reinterpret_cast<Metadata *>(bytes + prefix);
  const void *const *old = reinterpret_cast<const void *const *>(metadata);
  memcpy(moved, old, flagsWord * sizeof(void *));
  bytes[1] = (void *)old[-1];                                   // value witnesses
  if (description->hasLayoutString()) bytes[0] = (void *)old[-2];
  enableTrailingFlags(pattern);
  reinterpret_cast<uint64_t *>(moved)[flagsWord] =
      (1ULL << MetadataTrailingFlags::IsStaticSpecialization) |
      (1ULL << MetadataTrailingFlags::IsCanonicalStaticSpecialization);
  return moved;
}

// The flags of a generic context (type packs 1, values 4) are in the field that iOS 16 knows as the number of extra
// arguments. When it allocates such a type it therefore copies that many words too many from behind the key arguments.
size_t extraArgumentsOnIOS16(const TypeContextDescriptor *description) {
  static_assert(sizeof(GenericContextDescriptorFlags) == 2, "a former count");
  uint16_t count;
  memcpy(&count, &description->getGenericContext()->getGenericContextHeader().Flags, sizeof count);
  return count;
}

// In a class without fields and methods of its own these words are the start of the Objective-C metaclass, whose isa
// was lost that way (Claude's QueryPackCursor crashed in objc_readClassPair). Write back what belongs there.
void restoreAfterArguments(ClassMetadata *metadata, const TypeContextDescriptor *description,
                           const GenericMetadataPattern *anyPattern) {
  auto *pattern = static_cast<const GenericClassMetadataPattern *>(anyPattern);
  auto *words = reinterpret_cast<uintptr_t *>(metadata);
  size_t first = description->getGenericArgumentOffset() +
                 description->getGenericContext()->getGenericContextHeader().NumKeyArguments;
  size_t members = (metadata->getClassSize() - metadata->getClassAddressPoint()) / sizeof(void *);
  for (size_t i = first; i < first + extraArgumentsOnIOS16(description); i++) {
    uintptr_t value = 0;                                // a field offset or method: filled in later, expected to be zero
    if (i >= members && pattern->hasExtraDataPattern()) {
      auto *extra = pattern->getExtraDataPattern();
      size_t at = i - members;
      if (at == size_t(pattern->MetaclassObjectOffset) + 4)       // the metaclass's data: not in the pattern
        value = reinterpret_cast<uintptr_t>(words + members + pattern->MetaclassRODataOffset);
      else if (at >= extra->OffsetInWords && at < size_t(extra->OffsetInWords) + extra->SizeInWords)
        value = reinterpret_cast<const uintptr_t *>(extra->Pattern.get())[at - extra->OffsetInWords];
    }
    words[i] = value;
  }
}

// In a struct or enum they are the field offsets. A type whose layout the compiler knew has them in its pattern and no completion
// function that would write them again: every field was at 0, and SwiftUI read a modifier's @State from the wrong place (Kiwi.com).
void restoreAfterArguments(ValueMetadata *metadata, const TypeContextDescriptor *description,
                           const GenericMetadataPattern *anyPattern) {
  auto *pattern = static_cast<const GenericValueMetadataPattern *>(anyPattern);
  if (!pattern->hasExtraDataPattern()) return;
  auto *extra = pattern->getExtraDataPattern();
  const size_t header = sizeof(ValueMetadata) / sizeof(void *);
  size_t first = description->getGenericArgumentOffset() +
                 description->getGenericContext()->getGenericContextHeader().NumKeyArguments;
  for (size_t i = first; i < first + extraArgumentsOnIOS16(description); i++) {
    size_t at = i - header;
    if (at >= extra->OffsetInWords && at < size_t(extra->OffsetInWords) + extra->SizeInWords)
      reinterpret_cast<uintptr_t *>(metadata)[i] =
          reinterpret_cast<const uintptr_t *>(extra->Pattern.get())[at - extra->OffsetInWords];
  }
}

MetadataResponse instantiate(MetadataRequest request, const void *const *arguments,
                             const TypeContextDescriptor *description) {
  const auto &header = typeHeader(description);
  unsigned numKeys = header.Base.NumKeyArguments;
  const void *key[numKeys ? numKeys : 1];
  installKeyArguments(description, key, arguments);
  size_t h = hashWords(key, numKeys, (size_t)description);

  pthread_mutex_lock(&tableLock);
  Entry **bucket = &table[h % kBuckets];
  for (Entry *e = *bucket; e; e = e->next) {
    if (e->hash != h || e->description != description || memcmp(e->key, key, numKeys * sizeof(void *))) continue;
    if (e->complete || pthread_equal(e->builder, pthread_self())) {
      // Recursive request from the type's own completion: hand out what exists (abstract at worst).
      Metadata *m = e->metadata;
      int done = e->complete;
      pthread_mutex_unlock(&tableLock);
      if (m) return MetadataResponse{m, done ? MetadataState::Complete : MetadataState::LayoutComplete};
      return MetadataResponse{nullptr, MetadataState::Abstract};
    }
    pthread_mutex_unlock(&tableLock);
    while (!e->complete) sched_yield();    // another thread is building it
    return MetadataResponse{e->metadata, MetadataState::Complete};
  }
  auto *e = (Entry *)encoreAllocMetadata(
      sizeof(Entry) + (numKeys + extraArgumentsOnIOS16(description)) * sizeof(void *), alignof(void *));
  e->description = description;
  e->hash = h;
  e->numKeys = numKeys;
  e->builder = pthread_self();
  memcpy(e->key, key, numKeys * sizeof(void *));
  e->next = *bucket;
  *bucket = e;
  pthread_mutex_unlock(&tableLock);

  straightenConformances(description);
  auto *pattern = header.DefaultInstantiationPattern.get();
  auto instantiateFn = reinterpret_cast<InstantiateFn>(pattern->InstantiationFunction.get());
  Metadata *metadata = instantiateFn(description, e->key, pattern);
  if (auto *cls = dyn_cast<ClassMetadata>(metadata)) restoreAfterArguments(cls, description, pattern);
  else restoreAfterArguments(static_cast<ValueMetadata *>(metadata), description, pattern);
  metadata = markCanonical(metadata, description, pattern);
  auto *classDescription = dyn_cast<ClassDescriptor>(description);
  const MethodTables *tables = classDescription ? takeMethodTables(classDescription) : nullptr;
  e->metadata = metadata;

  if (pattern->CompletionFunction) {
    auto completeFn = reinterpret_cast<CompleteFn>(pattern->CompletionFunction.get());
    MetadataCompletionContext context = {};
    for (int attempt = 0; attempt < 64; attempt++) {
      MetadataDependency dependency = completeFn(metadata, &context, pattern);
      if (!dependency) break;
      if (dependency.Value == metadata) break;
      // Wait for the dependency (blocking request), then retry the completion.
      swift_checkMetadataState(MetadataRequest(dependency.Requirement, /*non-blocking*/ false), dependency.Value);
    }
  }
  if (tables) installMethods(static_cast<ClassMetadata *>(metadata), tables);   // the parent's methods are in place now
  __atomic_store_n(&e->complete, 1, __ATOMIC_RELEASE);
  return MetadataResponse{metadata, MetadataState::Complete};
}

SWIFT_CC(swift) MetadataResponse hookedGetGenericMetadata(MetadataRequest request, const void *const *arguments,
                                                          const TypeContextDescriptor *description) {
  if (needsOwnInstantiation(description)) return instantiate(request, arguments, description);
  return originalGetGenericMetadata(request, arguments, description);
}

// A witness table of a conformance that depends on packs keeps the lists of witness tables it is made with. Callers have
// them on the stack; Swift 5.9's runtime copies them, iOS 16's stores the pointer as it is.
const WitnessTable *(*originalGetWitnessTable)(const ProtocolConformanceDescriptor *, const Metadata *, const void *const *);

const WitnessTable *hookedGetWitnessTable(const ProtocolConformanceDescriptor *conformance, const Metadata *type,
                                          const void *const *arguments) {
  if (arguments && conformance->getConditionalRequirements().size()) {
    const PackConformance *kept = __atomic_load_n(&packBucket(conformance), __ATOMIC_ACQUIRE);
    while (kept && kept->descriptor != (const int32_t *)conformance) kept = kept->next;
    const size_t count = conformance->getConditionalRequirements().size();
    if (kept && type) {
      const void *copy[256];
      memcpy(copy, arguments, count * sizeof(void *));
      auto *generic = reinterpret_cast<const void *const *>(type->getGenericArgs());
      for (size_t i = 0; generic && i < kept->count; i++) {
        const auto &shape = kept->shapes[i];
        if (shape.Kind != GenericPackKind::WitnessTable || shape.Index >= count) continue;
        copy[shape.Index] = swift_allocateWitnessTablePack((const WitnessTable *const *)copy[shape.Index],
                                                           (size_t)generic[shape.ShapeClass]);
      }
      return originalGetWitnessTable(conformance, type, copy);
    }
  }
  return originalGetWitnessTable(conformance, type, arguments);
}

// On iOS 16 the exported swift_getGenericMetadata is a single `b _swift_getGenericMetadata`: too short for an
// inline patch (ellekit then falls back to a brk hook, which an app process cannot service). Hook the branch
// target instead; it has the same signature, and libswiftCore's internal callers use it directly as well.
void *followTailBranches(void *fn) {
  for (int i = 0; i < 3 && fn; i++) {
    uint32_t insn = *(const uint32_t *)fn;
    if ((insn & 0xfc000000) != 0x14000000) break;       // B imm26
    int64_t imm = insn & 0x03ffffff;
    if (imm & 0x02000000) imm -= 0x04000000;
    fn = (char *)fn + imm * 4;
  }
  return fn;
}

__attribute__((constructor)) void installGenericMetadataHook() {
  void *core = dlopen("/usr/lib/swift/libswiftCore.dylib", RTLD_LAZY | RTLD_NOLOAD);
  void *target = core ? followTailBranches(dlsym(core, "swift_getGenericMetadata")) : nullptr;
  auto hook = encoreHookFunction();
  if (target && hook)
    hook(target, (void *)hookedGetGenericMetadata, (void **)&originalGetGenericMetadata);
  void *tables = core ? followTailBranches(dlsym(core, "swift_getWitnessTable")) : nullptr;
  if (tables && hook) hook(tables, (void *)hookedGetWitnessTable, (void **)&originalGetWitnessTable);
}
} // namespace
