// Type lookup by mangled name for what the iOS 16 runtime cannot decode: parameter packs (`QP`, `Qp`), integer
// generic arguments (`$`), typed throws, @isolated(any), `sending` and nonisolated(nonsending) function types, and
// names resolved against a pack-generic context (iOS 16 ignores the pack shape words and reads the wrong slot).
//
// shims/runtime/compat.c hooks libswiftCore's swift_getTypeByMangledName, the funnel of the C entry points,
// associated type witnesses, key paths and reflection, and offers every name to encore_resolve_type_name. Only the
// names above are taken; all others (and any this resolver fails on) continue to the system runtime. A name the system
// runtime then fails on is offered again (systemFailed): iOS 16 rejects a generic type with a Swift 6 requirement such as
// ~Copyable, so it finds no `Mutex<State>` although the type exists.
//
// Decoding uses the Swift 6.4.2 demangler and TypeDecoder.h; the builder and the substitution and requirement
// code are ports of swift-6.4.2 stdlib/public/runtime/MetadataLookup.cpp and ProtocolConformance.cpp that
// construct metadata through public runtime entry points (packs.cpp makes swift_getGenericMetadata pack-aware).
// build_proto.py links this with a private copy of the demangler and keeps only encore_resolve_type_name global.
#include "../../../../shims/common/ElleKit.h"
#include "Private.h"   // MetadataPackOrValue, TypeReferenceOwnership
#include "swift/ABI/Metadata.h"
#include "swift/Demangling/Demangler.h"
#include "swift/Demangling/TypeDecoder.h"
#include "swift/Runtime/Casting.h"
#include "swift/Runtime/Metadata.h"
#include <atomic>
#include <cstdarg>
#include <cstdio>
#include <cstdlib>
#include <cstring>
#include <dlfcn.h>
#include <functional>
#include <mach/mach.h>
#include <objc/runtime.h>
#include <os/log.h>
#include <pthread.h>
#include <string>
#include <vector>

using namespace swift;
using namespace swift::Demangle;

extern "C" const char *encore_opaque_argument(const void *descriptor, unsigned index, size_t *length);
struct TypeNameParts { const char *text; uintptr_t length; };
extern "C" SWIFT_CC(swift) TypeNameParts swift_getTypeName(const Metadata *, bool qualified);
extern "C" SWIFT_CC(swift) const Metadata *swift_getTypeByMangledNameInContext(const char *, size_t, const void *,
                                                                               const void *const *);
extern "C" SWIFT_CC(swift) MetadataResponse swift_getOpaqueTypeMetadata(MetadataRequest, const void *const *,
                                                                        const void *, unsigned);

// Internal to libswiftCore, referenced by the ABI headers and the demangler.
void swift::fatalError(uint32_t, const char *format, ...) {
  char message[512];
  va_list args;
  va_start(args, format);
  vsnprintf(message, sizeof message, format, args);
  va_end(args);
  os_log_fault(OS_LOG_DEFAULT, "encore: %{public}s", message);
  abort();
}

const GenericParamDescriptor swift::ImplicitGenericParamDescriptors[MaxNumImplicitGenericParamDescriptors] = {
#define D GenericParamDescriptor::implicit()
#define D8 D, D, D, D, D, D, D, D
  D8, D8, D8, D8, D8, D8, D8, D8
#undef D8
#undef D
};

extern "C" bool encore_fast_conformance(const void *type, const void *protocol, const void **answer);      // conformances.cpp
#ifdef ENCORE_CHECK_CONFORMANCES
extern "C" void encore_conformance_mismatch(const void *type, const void *protocol, const void *ours, const void *real);
#endif

namespace {

// ------------------------------------------------------------------------------------------- substitutions

struct Substitution {
  virtual MetadataPackOrValue get(unsigned depth, unsigned index) const = 0;
};

// The caller's (iOS 16 runtime) substitution callback. Correct for contexts without packs.
struct CallerSubstitution : Substitution {
  const std::function<const Metadata *(unsigned, unsigned)> *callback;
  MetadataPackOrValue get(unsigned depth, unsigned index) const override {
    if (!callback || !*callback) return MetadataPackOrValue();
    return MetadataPackOrValue((*callback)(depth, index));
  }
};

// SubstGenericParametersFromMetadata for a pack-generic context: [shape counts][key arguments][witness tables].
struct PackContextSubstitution : Substitution {
  struct Level {
    llvm::ArrayRef<GenericParamDescriptor> params;
    unsigned keyBefore;
  };
  std::vector<Level> levels;
  decltype(static_cast<const ContextDescriptor *>(nullptr)->getGenericContext()) generics = nullptr;
  const void *const *args = nullptr;
  unsigned numShapeClasses = 0;

  unsigned build(const ContextDescriptor *context) {
    if (!context) return 0;
    const ContextDescriptor *parent = context->Parent.get();
    unsigned keyBefore = build(parent);
    if (!context->isGeneric()) return keyBefore;
    unsigned parentCount = parent ? parent->getNumGenericParams() : 0;
    unsigned count = context->getNumGenericParams();
    if (count <= parentCount) return keyBefore;
    auto params = context->getGenericContext()->getGenericParams().slice(parentCount, count - parentCount);
    unsigned here = 0;
    for (const auto &p : params) here += p.hasKeyArgument();
    levels.push_back({params, keyBefore});
    return keyBefore + here;
  }

  void setup(const ContextDescriptor *context, const void *const *arguments) {
    args = arguments;
    generics = context->getGenericContext();
    numShapeClasses = generics->getGenericPackShapeHeader().NumShapeClasses;
    build(context);
  }

  MetadataPackOrValue get(unsigned depth, unsigned index) const override {
    if (depth >= levels.size()) return MetadataPackOrValue();
    const Level &level = levels[depth];
    if (index >= level.params.size() || !level.params[index].hasKeyArgument()) return MetadataPackOrValue();
    unsigned flat = numShapeClasses + level.keyBefore;
    for (unsigned i = 0; i < index; i++) flat += level.params[i].hasKeyArgument();
    const void *value = args[flat];
    if (level.params[index].getKind() == GenericParamKind::TypePack) {
      for (const auto &pack : generics->getGenericPackShapeDescriptors()) {
        if (pack.Index != flat || pack.Kind != GenericPackKind::Metadata) continue;
        size_t count = reinterpret_cast<size_t>(args[pack.ShapeClass]);
        if (!((uintptr_t)value & 1))   // a caller's on-stack pack (opaque type arguments)
          value = (const void *)((uintptr_t)swift_allocateMetadataPack((const Metadata *const *)value, count));
        break;
      }
    }
    return MetadataPackOrValue(value);
  }
};

// Generic arguments "as written", used while checking a type's requirements.
struct WrittenSubstitution : Substitution {
  const std::vector<MetadataPackOrValue> *args;
  const std::vector<unsigned> *counts;
  MetadataPackOrValue get(unsigned depth, unsigned index) const override {
    if (depth >= counts->size()) return MetadataPackOrValue();
    unsigned flat = index + (depth ? (*counts)[depth - 1] : 0);
    if (flat >= (*counts)[depth] || flat >= args->size()) return MetadataPackOrValue();
    return (*args)[flat];
  }
};

// ------------------------------------------------------------------------------------------------ demangling

NodePointer demangleRef(Demangler &dem, StringRef name) {
  return dem.demangleType(name, [&dem](SymbolicReferenceKind kind, Directness direct, int32_t offset,
                                       const void *base) -> NodePointer {
    uintptr_t ptr = (uintptr_t)base + offset;
    if (direct == Directness::Indirect) ptr = *(const uintptr_t *)ptr;
    if (!ptr) return nullptr;
    Node::Kind nodeKind;
    switch (kind) {
    case SymbolicReferenceKind::Context: {
      auto descriptor = (const ContextDescriptor *)ptr;
      if (descriptor->getKind() == ContextDescriptorKind::Protocol)
        nodeKind = Node::Kind::ProtocolSymbolicReference;
      else if (descriptor->getKind() == ContextDescriptorKind::OpaqueType)
        nodeKind = Node::Kind::OpaqueTypeDescriptorSymbolicReference;
      else if (isa<TypeContextDescriptor>(descriptor)) {
        auto type = dem.createNode(Node::Kind::Type);
        type->addChild(dem.createNode(Node::Kind::TypeSymbolicReference, ptr), dem);
        return type;
      } else
        return nullptr;
      break;
    }
    case SymbolicReferenceKind::UniqueExtendedExistentialTypeShape:
      nodeKind = Node::Kind::UniqueExtendedExistentialTypeShapeSymbolicReference;
      break;
    case SymbolicReferenceKind::NonUniqueExtendedExistentialTypeShape:
      nodeKind = Node::Kind::NonUniqueExtendedExistentialTypeShapeSymbolicReference;
      break;
    case SymbolicReferenceKind::ObjectiveCProtocol:
      nodeKind = Node::Kind::ObjectiveCProtocolSymbolicReference;
      break;
    default:
      return nullptr;   // accessor functions are whole names and never need this resolver
    }
    return dem.createNode(nodeKind, ptr);
  });
}

enum : unsigned { NeedsResolver = 1, HasGenericParam = 2 };

unsigned features(NodePointer node, unsigned depth = 0) {
  if (!node || depth > 512) return 0;
  unsigned found = 0;
  switch (node->getKind()) {
  case Node::Kind::Pack:
  case Node::Kind::PackExpansion:
  case Node::Kind::Integer:
  case Node::Kind::NegativeInteger:
  case Node::Kind::TypedThrowsAnnotation:
  case Node::Kind::IsolatedAnyFunctionType:
  case Node::Kind::SendingResultFunctionType:
  case Node::Kind::Sending:
  case Node::Kind::NonIsolatedCallerFunctionType:
    found = NeedsResolver;
    break;
  case Node::Kind::DependentGenericParamType:
    found = HasGenericParam;
    break;
  default:
    break;
  }
  for (NodePointer child : *node) found |= features(child, depth + 1);
  return found;
}

// Cheap pre-filter before demangling: an operator iOS 16 does not know, outside symbolic reference payloads.
bool mayNeedResolver(const char *name, size_t len) {
  for (size_t i = 0; i < len;) {
    unsigned char c = (unsigned char)name[i];
    if (c >= 0x01 && c <= 0x17) { i += 5; continue; }
    if (c >= 0x18 && c <= 0x1f) { i += 9; continue; }
    if (c == '$') return true;
    if (i + 1 < len) {
      char n = name[i + 1];
      if (c == 'Q' && (n == 'P' || n == 'p')) return true;
      if (c == 'Y' && (n == 'K' || n == 'A' || n == 'T' || n == 'u' || n == 'C')) return true;
    }
    i++;
  }
  return false;
}

// --------------------------------------------------------------------------------------------------- lookup

const void *systemSymbol(const std::string &name) { return dlsym(RTLD_DEFAULT, name.c_str()); }

std::string remangle(NodePointer node, Demangler &dem) {
  auto mangling = mangleNode(node, Mangle::ManglingFlavor::Default);
  return mangling.isSuccess() ? mangling.result() : std::string();
}

// The exported descriptor of a context named textually (other modules' types are referenced this way).
const ContextDescriptor *findDescriptor(NodePointer node, Demangler &dem) {
  if (!node) return nullptr;
  if (node->getKind() == Node::Kind::Type) node = node->getChild(0);
  switch (node->getKind()) {
  case Node::Kind::TypeSymbolicReference:
  case Node::Kind::ProtocolSymbolicReference:
    return (const ContextDescriptor *)node->getIndex();
  default:
    break;
  }
  bool protocol = node->getKind() == Node::Kind::Protocol;
  std::string mangled = remangle(node, dem);
  if (mangled.empty()) return nullptr;
  if (protocol && mangled.size() > 2 && mangled.back() == 'P') mangled.pop_back();
  return (const ContextDescriptor *)systemSymbol("$s" + mangled + (protocol ? "Mp" : "Mn"));
}

const ContextDescriptor *extendedContext(const ContextDescriptor *context, Demangler &dem) {
  auto extension = dyn_cast<ExtensionContextDescriptor>(context);
  if (!extension) return context;
  NodePointer node = demangleRef(dem, Demangle::makeSymbolicMangledNameStringRef(extension->ExtendedContext.get()));
  if (node && node->getKind() == Node::Kind::Type) node = node->getChild(0);
  if (node && (node->getKind() == Node::Kind::BoundGenericStructure ||
               node->getKind() == Node::Kind::BoundGenericClass || node->getKind() == Node::Kind::BoundGenericEnum))
    node = node->getChild(0);
  auto found = findDescriptor(node, dem);
  return found ? found : context;
}

void gatherCounts(const ContextDescriptor *context, std::vector<unsigned> &counts, Demangler &dem) {
  context = extendedContext(context, dem);
  if (!context->isGeneric()) return;
  const ContextDescriptor *parent = context->Parent.get();
  gatherCounts(parent, counts, dem);
  if (context->getNumGenericParams() > parent->getNumGenericParams())
    counts.push_back(context->getNumGenericParams());
}

TypeLookupErrorOr<MetadataPackOrValue> decodeName(StringRef name, const Substitution &subst,
                                                  const void *const *arguments);

// ---------------------------------------------------------------------------------------------------- builder

// Set while the system's runtime is asked for a type it alone can know, so that its question about a name it lacks does not
// come back here.
thread_local bool askingSystem = false;

// Without this a step that finds nothing is reported as "unknown error" (the TypeLookupErrorOr of a null value).
TypeLookupErrorOr<MetadataPackOrValue> found(const Metadata *type, const char *what, const ContextDescriptor *context,
                                             const Metadata *subject = nullptr) {
  if (type) return MetadataPackOrValue(type);
  Dl_info image = {};
  const char *file = context && dladdr(context, &image) && image.dli_fname ? strrchr(image.dli_fname, '/') : nullptr;
  TypeNameParts name = subject ? swift_getTypeName(subject, true) : TypeNameParts{"", 0};
  os_log_error(OS_LOG_DEFAULT, "encore: %{public}s %{public}s+0x%lx %{public}.*s", what, file ? file + 1 : "?",
               context ? (unsigned long)((const char *)context - (const char *)image.dli_fbase) : 0, (int)name.length, name.text);
  return TypeLookupError(what);
}

class Builder {
  Demangler &dem;
  const Substitution &subst;
  std::vector<std::pair<MetadataPackPointer, size_t>> expansions;
  TypeReferenceOwnership ownership;

public:
  using BuiltType = MetadataPackOrValue;
  struct BuiltTypeDecl {
    const ContextDescriptor *descriptor = nullptr;
    NodePointer node = nullptr;
    explicit operator bool() const { return descriptor || node; }
  };
  using BuiltProtocolDecl = ProtocolDescriptorRef;
  struct BuiltLayoutConstraint {
    bool operator==(BuiltLayoutConstraint) const { return true; }
    operator bool() const { return true; }
  };
  using BuiltGenericSignature = const Metadata *;
  using BuiltSubstitution = std::pair<BuiltType, BuiltType>;
  using BuiltSubstitutionMap = llvm::ArrayRef<BuiltSubstitution>;
  using BuiltGenericTypeParam = const Metadata *;
  struct BuiltRequirement {
    BuiltRequirement(RequirementKind, BuiltType, BuiltType) {}
    BuiltRequirement(RequirementKind, BuiltType, BuiltLayoutConstraint) {}
  };
  struct BuiltInverseRequirement {};
  struct BuiltSILBoxField {
    BuiltSILBoxField(BuiltType, bool) {}
  };

  Builder(Demangler &dem, const Substitution &subst) : dem(dem), subst(subst) {}
  TypeReferenceOwnership referenceOwnership() const { return ownership; }

  Mangle::ManglingFlavor getManglingFlavor() { return Mangle::ManglingFlavor::Default; }
  NodeFactory &getNodeFactory() { return dem; }
  BuiltType decodeMangledType(NodePointer node, bool forRequirement = true) {
    return Demangle::decodeMangledType(*this, node, forRequirement).getType();
  }

  BuiltTypeDecl createTypeDecl(NodePointer node, bool &typeAlias) const {
    return BuiltTypeDecl{findDescriptor(node, dem), node};
  }

  BuiltProtocolDecl createProtocolDecl(NodePointer node) const {
    if (node->getKind() == Node::Kind::ObjectiveCProtocolSymbolicReference) {
      auto ref = (const RelativeDirectPointer<Protocol *, false> *)node->getIndex();
      return ProtocolDescriptorRef::forObjC(*ref->get());
    }
    if (auto descriptor = dyn_cast_or_null<ProtocolDescriptor>(findDescriptor(node, dem)))
      return ProtocolDescriptorRef::forSwift(descriptor);
    auto mangling = mangleNodeAsObjcCString(node, dem);
    if (mangling.isSuccess())
      if (auto protocol = objc_getProtocol(mangling.result())) return ProtocolDescriptorRef::forObjC(protocol);
    return ProtocolDescriptorRef();
  }

  BuiltProtocolDecl createObjCProtocolDecl(const std::string &name) const {
    return ProtocolDescriptorRef::forObjC(objc_getProtocol(name.c_str()));
  }

  TypeLookupErrorOr<BuiltType> createObjCClassType(const std::string &name) const {
    auto cls = objc_getClass(name.c_str());
    if (!cls) return TypeLookupError("no Objective-C class");
    return BuiltType(swift_getObjCClassMetadata((const ClassMetadata *)cls));
  }
  TypeLookupErrorOr<BuiltType> createBoundGenericObjCClassType(const std::string &name,
                                                               llvm::ArrayRef<BuiltType>) const {
    return createObjCClassType(name);
  }

  // _gatherWrittenGenericParameters, without the same-type reconstruction (no iOS 27 pack type needs it).
  static bool writtenArguments(const Metadata *parent, std::vector<BuiltType> &out) {
    auto description = parent->getTypeContextDescriptor();
    if (!description || !description->getGenericContext()) return true;
    auto generics = description->getGenericContext();
    auto keys = reinterpret_cast<const void *const *>(parent->getGenericArgs()) +
                generics->getGenericPackShapeHeader().NumShapeClasses;
    for (const auto &param : generics->getGenericParams()) {
      if (!param.hasKeyArgument()) return false;
      out.push_back(BuiltType(*keys++));
    }
    return true;
  }

  // _gatherGenericParameters + _checkGenericRequirements: the key arguments of `context` for the written `args`.
  TypeLookupErrorOr<BuiltType> keyArguments(const ContextDescriptor *context, llvm::ArrayRef<BuiltType> args,
                                            const Metadata *parent, std::vector<const void *> &keys) const {
    std::vector<unsigned> counts;
    gatherCounts(context, counts, dem);
    if (counts.empty()) return BuiltType(intptr_t(1));
    auto generics = context->getGenericContext();
    if (!generics) return TypeLookupError("context has no generic signature");

    std::vector<BuiltType> written;
    if (parent && args.size() < counts.back() && !writtenArguments(parent, written))
      return TypeLookupError("parent has non-key generic parameters");
    written.insert(written.end(), args.begin(), args.end());

    auto params = generics->getGenericParams();
    if (written.size() != params.size()) return TypeLookupError("generic argument count mismatch");

    keys.resize(generics->getGenericPackShapeHeader().NumShapeClasses);
    auto shapes = generics->getGenericPackShapeDescriptors();
    unsigned pack = 0;
    for (unsigned i = 0; i < params.size(); i++) {
      if (!params[i].hasKeyArgument()) continue;
      BuiltType arg = written[i];
      if (params[i].getKind() == GenericParamKind::TypePack) {
        if (!arg.isMetadataPack()) return TypeLookupError("expected a metadata pack argument");
        auto value = arg.getMetadataPack();
        keys[shapes[pack].ShapeClass] = reinterpret_cast<const void *>(value.getNumElements());
        keys.push_back(value.getPointer());
        pack++;
      } else {
        if (params[i].getKind() == GenericParamKind::Type && !arg.isMetadata())
          return TypeLookupError("expected a type argument");
        keys.push_back(arg.Ptr);
      }
    }

    WrittenSubstitution substitution;
    substitution.args = &written;
    substitution.counts = &counts;
    for (const auto &req : generics->getGenericRequirements()) {
      // Only conformance requirements add key arguments; the rest were checked by the compiler.
      if (req.getFlags().getKind() != GenericRequirementKind::Protocol || !req.getFlags().hasKeyArgument())
        continue;
      auto protocol = req.getProtocol().getSwiftProtocol();
      auto subject = decodeName(req.getParam(), substitution, keys.data());
      if (subject.isError()) return *subject.getError();
      BuiltType type = subject.getType();
      if (req.getFlags().isPackRequirement()) {
        if (!type.isMetadataPack()) return TypeLookupError("pack requirement on a non-pack");
        auto elements = type.getMetadataPack();
        std::vector<const WitnessTable *> tables;
        for (size_t i = 0; i < elements.getNumElements(); i++) {
          auto table = swift_conformsToProtocol(elements.getElements()[i], protocol);
          if (!table) return TypeLookupError("a pack element lacks a required conformance");
          tables.push_back(table);
        }
        keys.push_back(swift_allocateWitnessTablePack(tables.data(), tables.size()));
      } else {
        if (!type.isMetadata()) return TypeLookupError("requirement on a pack");
        auto table = swift_conformsToProtocol(type.getMetadata(), protocol);
        if (!table) {
          TypeNameParts name = swift_getTypeName(type.getMetadata(), true);
          os_log_error(OS_LOG_DEFAULT, "encore: %{public}.*s does not conform to %{public}s", (int)name.length, name.text,
                       protocol->Name.get());
          return TypeLookupError("missing required conformance");
        }
        keys.push_back(table);
      }
    }
    if (generics->getGenericContextHeader().getNumArguments() != keys.size())
      return TypeLookupError("key argument count mismatch");
    return BuiltType(intptr_t(1));
  }

  TypeLookupErrorOr<BuiltType> createBoundGenericType(BuiltTypeDecl decl, llvm::ArrayRef<BuiltType> args,
                                                      BuiltType parent) const {
    if (!decl.descriptor) {
      // Imported C types have no exported descriptor; the system runtime finds them by name.
      if (args.empty() && !parent) {
        std::string name = remangle(decl.node, dem);
        askingSystem = true;
        auto type = swift_getTypeByMangledNameInContext(name.data(), name.size(), nullptr, nullptr);
        askingSystem = false;
        if (type) return BuiltType(type);
        os_log_error(OS_LOG_DEFAULT, "encore: iOS 16 has no imported type %{public}s", name.c_str());
      }
      return TypeLookupError("unknown nominal type");
    }
    if (auto protocol = dyn_cast<ProtocolDescriptor>(decl.descriptor)) {
      auto ref = ProtocolDescriptorRef::forSwift(protocol);
      return BuiltType(swift_getExistentialTypeMetadata(protocol->getProtocolContextDescriptorFlags().getClassConstraint(),
                                                        nullptr, 1, &ref));
    }
    auto type = dyn_cast<TypeContextDescriptor>(decl.descriptor);
    if (!type || !parent.isMetadataOrNull()) return TypeLookupError("unsupported nominal type");
    std::vector<const void *> keys;
    auto gathered = keyArguments(type, args, parent.getMetadataOrNull(), keys);
    if (gathered.isError()) return *gathered.getError();
    auto accessor = type->getAccessFunction();
    if (!accessor) return TypeLookupError("type has no accessor");
    return found(accessor(MetadataState::Abstract, llvm::ArrayRef<const void *>(keys.data(), keys.size())).Value,
                 "no metadata for the type", type);
  }

  TypeLookupErrorOr<BuiltType> createNominalType(BuiltTypeDecl decl, BuiltType parent) const {
    return createBoundGenericType(decl, {}, parent);
  }
  TypeLookupErrorOr<BuiltType> createTypeAliasType(BuiltTypeDecl decl, BuiltType parent) const {
    return createNominalType(decl, parent);
  }
  std::optional<bool> isValueGenericParameter(BuiltTypeDecl decl, unsigned index) const {
    auto type = dyn_cast_or_null<TypeContextDescriptor>(decl.descriptor);
    if (!type || !type->isGeneric()) return std::nullopt;
    auto parent = type->Parent.get();
    auto params = type->getGenericContext()->getGenericParams().slice(parent ? parent->getNumGenericParams() : 0);
    if (index >= params.size()) return std::nullopt;
    return params[index].getKind() == GenericParamKind::Value;
  }

  TypeLookupErrorOr<BuiltType> resolveOpaqueType(NodePointer node,
                                                 llvm::ArrayRef<llvm::ArrayRef<BuiltType>> genericArgs,
                                                 unsigned ordinal) {
    if (node->getKind() != Node::Kind::OpaqueTypeDescriptorSymbolicReference) {
      os_log_error(OS_LOG_DEFAULT, "encore: opaque type named in text: %{public}s", remangle(node, dem).c_str());
      return TypeLookupError("an opaque type is named in text");
    }
    auto descriptor = (const ContextDescriptor *)node->getIndex();
    std::vector<BuiltType> args;
    for (auto level : genericArgs) args.insert(args.end(), level.begin(), level.end());
    std::vector<const void *> keys;
    auto gathered = keyArguments(descriptor->Parent.get(), args, nullptr, keys);
    if (gathered.isError()) return *gathered.getError();
    size_t length;
    const char *name = encore_opaque_argument(descriptor, ordinal, &length);
    return found(name ? swift_getTypeByMangledNameInContext(name, length, descriptor, keys.data())
                      : swift_getOpaqueTypeMetadata(MetadataState::Complete, keys.data(), descriptor, ordinal).Value,
                 "no metadata for the opaque type", descriptor);
  }

  TypeLookupErrorOr<BuiltType> createSymbolicExtendedExistentialType(NodePointer shapeNode,
                                                                     llvm::ArrayRef<BuiltType> genArgs) const {
    const ExtendedExistentialTypeShape *shape;
    if (shapeNode->getKind() == Node::Kind::UniqueExtendedExistentialTypeShapeSymbolicReference)
      shape = reinterpret_cast<const ExtendedExistentialTypeShape *>(shapeNode->getIndex());
    else
      shape = swift_getExtendedExistentialTypeShape(
          reinterpret_cast<const NonUniqueExtendedExistentialTypeShape *>(shapeNode->getIndex()));
    auto signature = shape->getGeneralizationSignature();
    if (genArgs.size() != signature.getParams().size()) return TypeLookupError("existential argument count");
    std::vector<const void *> keys;
    for (auto arg : genArgs) {
      if (!arg.isMetadata()) return TypeLookupError("pack argument to an existential");
      keys.push_back(arg.getMetadata());
    }
    for (const auto &req : signature.getRequirements()) {
      if (req.getFlags().getKind() == GenericRequirementKind::Protocol && req.getFlags().hasKeyArgument())
        return TypeLookupError("existential with conformance arguments");
    }
    return BuiltType(swift_getExtendedExistentialTypeMetadata_unique(shape, keys.data()));
  }

  TypeLookupErrorOr<BuiltType> createBuiltinType(StringRef, StringRef mangledName) const {
    // `$s<name>N` is the full metadata (value witness pointer first).
    auto full = (const void *const *)systemSymbol("$s" + mangledName.str() + "N");
    if (!full) return TypeLookupError("unknown builtin type");
    return BuiltType((const void *)(full + 1));
  }

  TypeLookupErrorOr<BuiltType> createMetatypeType(
      BuiltType instance, std::optional<ImplMetatypeRepresentation> = std::nullopt) const {
    if (!instance.isMetadata()) return TypeLookupError("metatype of a pack");
    return BuiltType(swift_getMetatypeMetadata(instance.getMetadata()));
  }
  TypeLookupErrorOr<BuiltType> createExistentialMetatypeType(
      BuiltType instance, std::optional<ImplMetatypeRepresentation> = std::nullopt) const {
    if (!instance.isMetadata()) return TypeLookupError("existential metatype of a pack");
    return BuiltType(swift_getExistentialMetatypeMetadata(instance.getMetadata()));
  }

  TypeLookupErrorOr<BuiltType> createProtocolCompositionType(llvm::ArrayRef<BuiltProtocolDecl> protocols,
                                                             BuiltType superclass, bool isClassBound,
                                                             bool forRequirement = true) const {
    ProtocolClassConstraint constraint = ProtocolClassConstraint::Any;
    if (isClassBound || superclass) constraint = ProtocolClassConstraint::Class;
    for (auto protocol : protocols) {
      if (!protocol) return TypeLookupError("unknown protocol");
      if (protocol.getClassConstraint() == ProtocolClassConstraint::Class)
        constraint = ProtocolClassConstraint::Class;
    }
    if (!superclass.isMetadataOrNull()) return TypeLookupError("pack superclass");
    return BuiltType(swift_getExistentialTypeMetadata(constraint, superclass.getMetadataOrNull(), protocols.size(),
                                                      protocols.data()));
  }

  TypeLookupErrorOr<BuiltType> createConstrainedExistentialType(BuiltType, llvm::ArrayRef<BuiltRequirement>,
                                                                llvm::ArrayRef<BuiltInverseRequirement>) const {
    return BuiltType();
  }
  TypeLookupErrorOr<BuiltType> createDynamicSelfType(BuiltType) const { return BuiltType(); }
  void pushGenericParams(llvm::ArrayRef<std::pair<unsigned, unsigned>>) {}
  void popGenericParams() {}

  BuiltType createGenericTypeParameterType(unsigned depth, unsigned index) const {
    BuiltType type = subst.get(depth, index);
    if (!expansions.empty() && type.isMetadataPack()) {
      auto pack = type.getMetadataPack();
      size_t element = expansions.back().second;
      if (element >= pack.getNumElements()) return BuiltType();
      return BuiltType(pack.getElements()[element]);
    }
    return type;
  }

  TypeLookupErrorOr<BuiltType> createFunctionType(llvm::ArrayRef<FunctionParam<BuiltType>> params, BuiltType result,
                                                  FunctionTypeFlags flags, ExtendedFunctionTypeFlags extFlags,
                                                  FunctionMetadataDifferentiabilityKind diffKind,
                                                  BuiltType globalActor, BuiltType thrownError) const {
    if (!result.isMetadata()) return TypeLookupError("pack result");
    std::vector<const Metadata *> types;
    std::vector<uint32_t> paramFlags;
    for (const auto &param : params) {
      if (!param.getType().isMetadata()) return TypeLookupError("pack parameter");
      types.push_back(param.getType().getMetadata());
      if (flags.hasParameterFlags()) paramFlags.push_back(param.getFlags().getIntValue());
    }
    if (globalActor) flags = flags.withGlobalActor(true);
    // The same mapping compiled code gets on this OS (compat.c's swift_getExtendedFunctionTypeMetadata: typed
    // errors and other extended flags are dropped), so a name and a compiler-built type give the same metadata.
    const uint32_t *flagWords = flags.hasParameterFlags() ? paramFlags.data() : nullptr;
    if (globalActor)
      return BuiltType(swift_getFunctionTypeMetadataGlobalActor(flags, diffKind, types.data(), flagWords,
                                                                result.getMetadata(), globalActor.getMetadata()));
    if (diffKind.isDifferentiable())
      return BuiltType(swift_getFunctionTypeMetadataDifferentiable(flags, diffKind, types.data(), flagWords,
                                                                   result.getMetadata()));
    return BuiltType(swift_getFunctionTypeMetadata(flags, types.data(), flagWords, result.getMetadata()));
  }

  TypeLookupErrorOr<BuiltType> createImplFunctionType(
      ImplParameterConvention, ImplCoroutineKind, llvm::ArrayRef<ImplFunctionParam<BuiltType>>,
      llvm::ArrayRef<ImplFunctionYield<BuiltType>>, llvm::ArrayRef<ImplFunctionResult<BuiltType>>,
      std::optional<ImplFunctionResult<BuiltType>>, ImplFunctionTypeFlags) {
    return BuiltType();
  }

  TypeLookupErrorOr<BuiltType> createTupleType(llvm::ArrayRef<BuiltType> elements,
                                               llvm::ArrayRef<StringRef> labels) const {
    if (elements.size() == 1 && labels[0].empty()) return elements[0];
    std::vector<const Metadata *> types;
    for (auto element : elements) {
      if (!element.isMetadata()) return TypeLookupError("pack tuple element");
      types.push_back(element.getMetadata());
    }
    std::string joined;
    for (size_t i = 0; i < labels.size(); i++) {
      if (labels[i].empty()) {
        if (!joined.empty()) joined += ' ';
        continue;
      }
      if (joined.empty()) joined.append(i, ' ');
      joined += labels[i].str();
      joined += ' ';
    }
    auto flags = TupleTypeFlags().withNumElements(types.size());
    if (!joined.empty()) flags = flags.withNonConstantLabels(true);
    return BuiltType(swift_getTupleTypeMetadata(MetadataState::Abstract, flags, types.data(),
                                                joined.empty() ? nullptr : joined.c_str(), nullptr)
                         .Value);
  }

  TypeLookupErrorOr<BuiltType> createPackType(llvm::ArrayRef<BuiltType> elements) const {
    std::vector<const Metadata *> types;
    for (auto element : elements) {
      if (!element.isMetadata()) return TypeLookupError("nested metadata pack");
      types.push_back(element.getMetadata());
    }
    return BuiltType(MetadataPackPointer(swift_allocateMetadataPack(types.data(), types.size())));
  }
  TypeLookupErrorOr<BuiltType> createSILPackType(llvm::ArrayRef<BuiltType>, bool) const { return BuiltType(); }

  size_t beginPackExpansion(BuiltType count) {
    // A count that is not a pack cannot be expanded; zero elements is the only safe answer.
    MetadataPackPointer pack = count.isMetadataPack() ? count.getMetadataPack() : MetadataPackPointer();
    expansions.emplace_back(pack, 0);
    return count.isMetadataPack() ? pack.getNumElements() : 0;
  }
  void advancePackExpansion(size_t index) { expansions.back().second = index; }
  BuiltType createExpandedPackElement(BuiltType pattern) { return pattern; }
  void endPackExpansion() { expansions.pop_back(); }

  TypeLookupErrorOr<BuiltType> createDependentMemberType(StringRef, BuiltType) const {
    return TypeLookupError("dependent member type without a protocol");
  }
  TypeLookupErrorOr<BuiltType> createDependentMemberType(StringRef name, BuiltType base,
                                                         BuiltProtocolDecl protocolRef) const {
    if (!protocolRef || protocolRef.isObjC()) return TypeLookupError("member of an unknown protocol");
    auto protocol = protocolRef.getSwiftProtocol();
    const char *names = protocol->AssociatedTypeNames.get();
    if (!names) return TypeLookupError("protocol has no associated types");
    unsigned wanted = 0;
    for (StringRef rest(names);; wanted++) {
      size_t space = rest.find(' ');
      if (rest.substr(0, space) == name) break;
      if (space == StringRef::npos) return TypeLookupError("no such associated type");
      rest = rest.substr(space + 1);
    }
    const ProtocolRequirement *requirement = nullptr;
    for (const auto &req : protocol->getRequirements())
      if (req.Flags.getKind() == ProtocolRequirementFlags::Kind::AssociatedTypeAccessFunction && !wanted--) {
        requirement = &req;
        break;
      }
    if (!requirement) return TypeLookupError("associated type requirement missing");

    auto project = [&](const Metadata *type) -> const Metadata * {
      auto table = swift_conformsToProtocol(type, protocol);
      if (!table) return nullptr;
      return swift_getAssociatedTypeWitness(MetadataState::Abstract, const_cast<WitnessTable *>(table), type,
                                            protocol->getRequirementBaseDescriptor(), requirement)
          .Value;
    };
    if (base.isMetadata())
      return found(project(base.getMetadata()), "a type lacks the conformance its member needs", protocol, base.getMetadata());
    if (!base.isMetadataPack()) return TypeLookupError("member of a NULL type");
    auto pack = base.getMetadataPack();
    std::vector<const Metadata *> types;
    for (size_t i = 0; i < pack.getNumElements(); i++) {
      auto type = project(pack.getElements()[i]);
      if (!type) return TypeLookupError("a pack element lacks the conformance");
      types.push_back(type);
    }
    return BuiltType(MetadataPackPointer(swift_allocateMetadataPack(types.data(), types.size())));
  }

#define REF_STORAGE(Name, ...)                                                                                        \
  TypeLookupErrorOr<BuiltType> create##Name##StorageType(BuiltType base) {                                            \
    ownership.set##Name();                                                                                            \
    return base;                                                                                                      \
  }
#include "swift/AST/ReferenceStorage.def"

  TypeLookupErrorOr<BuiltType> createSILBoxType(BuiltType) const { return BuiltType(); }
  BuiltLayoutConstraint getLayoutConstraint(LayoutConstraintKind) { return {}; }
  BuiltLayoutConstraint getLayoutConstraintWithSizeAlign(LayoutConstraintKind, unsigned, unsigned) { return {}; }
  BuiltInverseRequirement createInverseRequirement(BuiltType, InvertibleProtocolKind) { return {}; }
  TypeLookupErrorOr<BuiltType> createSILBoxTypeWithLayout(llvm::ArrayRef<BuiltSILBoxField>,
                                                          llvm::ArrayRef<BuiltSubstitution>,
                                                          llvm::ArrayRef<BuiltRequirement>,
                                                          llvm::ArrayRef<BuiltInverseRequirement>) const {
    return BuiltType();
  }
  bool isExistential(BuiltType) { return true; }
  TypeLookupErrorOr<BuiltType> createOptionalType(BuiltType) { return BuiltType(); }
  TypeLookupErrorOr<BuiltType> createArrayType(BuiltType) { return BuiltType(); }
  TypeLookupErrorOr<BuiltType> createInlineArrayType(BuiltType, BuiltType) { return BuiltType(); }
  TypeLookupErrorOr<BuiltType> createDictionaryType(BuiltType, BuiltType) { return BuiltType(); }
  TypeLookupErrorOr<BuiltType> createIntegerType(intptr_t value) {
    return TypeLookupErrorOr<BuiltType>(BuiltType(value), /*ignoreValueCheck*/ true);
  }
  TypeLookupErrorOr<BuiltType> createNegativeIntegerType(intptr_t value) { return BuiltType(value); }
  TypeLookupErrorOr<BuiltType> createBuiltinFixedArrayType(BuiltType, BuiltType) { return BuiltType(); }
  TypeLookupErrorOr<BuiltType> createBuiltinBorrowType(BuiltType) { return BuiltType(); }
};

// A mangled name from a generic requirement: a type, or a pack.
TypeLookupErrorOr<MetadataPackOrValue> decodeName(StringRef name, const Substitution &subst,
                                                  const void *const *) {
  Demangler dem;
  NodePointer node = demangleRef(dem, name);
  if (!node) return TypeLookupError("cannot demangle a requirement subject");
  Builder builder(dem, subst);
  return Demangle::decodeMangledType(builder, node, /*forRequirement*/ false);
}

// -------------------------------------------------------------------------------------- the caller's context

bool readable(const void *address, void *out, size_t size) {
  vm_size_t got = 0;
  return vm_read_overwrite(mach_task_self(), (vm_address_t)address, size, (vm_address_t)out, &got) == KERN_SUCCESS &&
         got == size;
}

// The std::function's lambda captures a pointer to the runtime's SubstGenericParametersFromMetadata
// {uint32 kind, context descriptor, generic arguments}. That is what both ordinary lookups and the requirement check
// of a conditional conformance pass (the latter with an unrelated argument vector). Other captures fail these tests.
// Returns the arguments if the context is pack-generic.
const ContextDescriptor *packContext(const void *callback, const void *const *&args) {
  if (!callback) return nullptr;
  auto function = *(const char *const *)((const char *)callback + 0x18);   // std::function::__f_
  if (!function) return nullptr;
  auto capture = *(const void *const *)(function + 8);
  struct Source { uint32_t kind, pad; const ContextDescriptor *context; const void *const *args; } source;
  // The runtime's substitution objects are locals; anything else is not one (and needs no syscall to rule out).
  auto top = (uintptr_t)pthread_get_stackaddr_np(pthread_self());
  auto address = (uintptr_t)capture;
  if ((address & 7) || address < top - pthread_get_stacksize_np(pthread_self()) || address > top - sizeof source)
    return nullptr;
  memcpy(&source, capture, sizeof source);
  if (source.kind != 0 || !source.context || ((uintptr_t)source.context & 3) || !source.args) return nullptr;
  // Reading safely takes the kernel, on every lookup; the same few hundred contexts come again and again.
  static std::atomic<uintptr_t> seen[2048];         // a context without packs
  auto &slot = seen[((uintptr_t)source.context >> 2 ^ (uintptr_t)source.context >> 13) % 2048];
  if (slot.load(std::memory_order_relaxed) == (uintptr_t)source.context) return nullptr;
  uint32_t flags = 0;
  if (!readable(source.context, &flags, 4)) return nullptr;
  auto kind = (ContextDescriptorKind)(flags & 0x1f);
  bool packs = (flags & 0x80) /* isGeneric */ &&
               (kind == ContextDescriptorKind::Class || kind == ContextDescriptorKind::Struct ||
                kind == ContextDescriptorKind::Enum || kind == ContextDescriptorKind::OpaqueType);
  if (packs) {
    auto generics = source.context->getGenericContext();
    packs = generics && generics->getGenericContextHeader().Flags.hasTypePacks();
  }
  if (!packs) {
    slot.store((uintptr_t)source.context, std::memory_order_relaxed);
    return nullptr;
  }
  args = source.args;
  return source.context;
}

// ------------------------------------------------------------------------------------- pack conditional conformance

// iOS 16 checks `repeat each T: P` as if it were `T: P`: it resolves the requirement's subject (here, to the pack
// pointer, whose low bit is set; metadata is always aligned) and asks for its conformance. Answer with the witness
// table pack the conditional conformance expects.
const WitnessTable *(*originalConformsToProtocol)(const Metadata *, const void *);

const WitnessTable *conformsToProtocol(const Metadata *type, const void *protocol) {
  if (!((uintptr_t)type & 1)) {
    const void *answer;
    if (encore_fast_conformance(type, protocol, &answer)) {
#ifdef ENCORE_CHECK_CONFORMANCES      // for tests: every answer against the runtime's own
      auto real = originalConformsToProtocol(type, protocol);
      if (real != answer) encore_conformance_mismatch(type, protocol, answer, real);
#endif
      return (const WitnessTable *)answer;
    }
    return originalConformsToProtocol(type, protocol);
  }
  auto pack = MetadataPackPointer(reinterpret_cast<const Metadata *const *>((uintptr_t)type & ~(uintptr_t)1));
  std::vector<const WitnessTable *> tables;
  for (size_t i = 0, e = reinterpret_cast<const size_t *>(pack.getElements())[-1]; i < e; ++i) {
    auto table = swift_conformsToProtocol(pack.getElements()[i], protocol);
    if (!table) return nullptr;
    tables.push_back(table);
  }
  return reinterpret_cast<const WitnessTable *>(swift_allocateWitnessTablePack(tables.data(), tables.size()));
}

__attribute__((constructor)) void installConformanceHook() {
  void *core = dlopen("/usr/lib/swift/libswiftCore.dylib", RTLD_LAZY | RTLD_NOLOAD);
  void *target = core ? dlsym(core, "swift_conformsToProtocol") : nullptr;
  auto hook = encoreHookFunction();
  if (target && hook) hook(target, (void *)conformsToProtocol, (void **)&originalConformsToProtocol);
}

} // namespace

// The name of an opaque type's underlying type or conformance, if iOS 16 cannot find it: a generic signature with packs, values or
// conditional ~Copyable has more parts than iOS 16 knows, and it reads the name from the middle of them. swift_getOpaqueTypeMetadata
// answered nothing then (Kiwi.com: a modifier that is generic over a pack). Otherwise null.
extern "C" __attribute__((visibility("default"))) const char *
encore_opaque_argument(const void *descriptor, unsigned index, size_t *length) {
  auto opaque = dyn_cast_or_null<OpaqueTypeDescriptor>((const ContextDescriptor *)descriptor);
  if (!opaque || !opaque->isGeneric() || index >= opaque->getNumUnderlyingTypeArguments()) return nullptr;
  auto flags = opaque->getGenericContextHeader().Flags;
  if (!flags.hasTypePacks() && !flags.hasConditionalInvertedProtocols() && !flags.hasValues()) return nullptr;
  auto name = opaque->getUnderlyingTypeArgument(index);
  *length = name.size();
  return name.data();
}

struct encore_type_lookup {   // TypeLookupErrorOr<TypeInfo> as iOS 16 returns it
  const Metadata *metadata;
  size_t state;
  uint64_t ownership;         // TypeReferenceOwnership (one byte)
  uint64_t tag;               // 0 = TypeInfo, 1 = TypeLookupError
};

extern "C" __attribute__((visibility("default"))) int
encore_resolve_type_name(size_t request, const char *name, size_t len, const void *const *args,
                         const void *substitution, int systemFailed, encore_type_lookup *result) {
  if (!name || !len || askingSystem) return 0;
  const void *const *contextArguments = nullptr;
  const ContextDescriptor *packs = packContext(substitution, contextArguments);
  if (!packs && !systemFailed && !mayNeedResolver(name, len)) return 0;

  Demangler dem;
  NodePointer node = demangleRef(dem, StringRef(name, len));
  unsigned found = features(node);
  if (systemFailed ? !node : !(found & NeedsResolver) && !(packs && (found & HasGenericParam))) return 0;

  CallerSubstitution caller;
  caller.callback = (const std::function<const Metadata *(unsigned, unsigned)> *)substitution;
  PackContextSubstitution context;
  if (packs) context.setup(packs, contextArguments);
  const Substitution *substitutions = &caller;
  if (packs) substitutions = &context;
  Builder builder(dem, *substitutions);
  auto type = Demangle::decodeMangledType(builder, node, /*forRequirement*/ false, /*allowValue*/ false);

  // A requirement check of a conditional conformance asks for the pack itself (see conformsToProtocol above).
  bool isPack = !type.isError() && packs && !(found & NeedsResolver) && type.getType().isMetadataPack();
  if (isPack) {
    *result = {reinterpret_cast<const Metadata *>(type.getType().Ptr), 0, 0, 0};
    return 1;
  }
  if (type.isError() || !type.getType() || !type.getType().isMetadata()) {
    char *reason = type.isError() ? type.getError()->copyErrorString() : nullptr;
    Dl_info image = {};
    const char *file = dladdr(name, &image) && image.dli_fname ? strrchr(image.dli_fname, '/') : nullptr;
    os_log_error(OS_LOG_DEFAULT, "encore: cannot resolve type name %{public}s+0x%lx (len %zu): %{public}s", file ? file + 1 : "?",
                 (unsigned long)(name - (const char *)image.dli_fbase), len, reason ? reason : "no type");
    if (reason) type.getError()->freeErrorString(reason);
    return 0;   // the system runtime reports it its usual way
  }
  MetadataResponse response = swift_checkMetadataState(MetadataRequest(request), type.getType().getMetadata());
  result->metadata = response.Value;
  result->state = (size_t)response.State;
  result->ownership = 0;
  TypeReferenceOwnership ownership = builder.referenceOwnership();
  memcpy(&result->ownership, &ownership, sizeof ownership);
  result->tag = 0;
  return 1;
}
