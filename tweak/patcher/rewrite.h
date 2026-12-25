#pragma once
#include <cstdint>
#include <functional>
#include <map>
#include <memory>
#include <set>
#include <string>
#include <unordered_map>
#include <unordered_set>
#include <vector>

// What iOS 16's libraries export. Paths are install names.
struct ExportSource {
    virtual ~ExportSource() = default;
    // Whether this library's exports are known at all.
    virtual bool listed(const std::string &path) = 0;
    // Whether a load of this library provides the symbol, itself or through a library it re-exports.
    virtual bool has(const std::string &path, const std::string &symbol) = 0;
    // Install names of the Swift overlays (/usr/lib/swift/libswift*.dylib), sorted.
    virtual const std::vector<std::string> &overlays() = 0;
    // Whether the library is part of iOS 16 (only asked for frameworks).
    virtual bool ships(const std::string &path) = 0;
};
// From the running system's shared cache (on the phone) or a folder of .tbd files (tests on a Mac).
std::unique_ptr<ExportSource> encore_cache_exports();
std::unique_ptr<ExportSource> encore_tbd_exports(const std::string &folder);

struct Import {
    std::string name, library;       // library: install name, empty for special ordinals
    uint64_t nameOffset, entryOffset;
    uint32_t ordinal;
    int format;
    bool weak;
};
struct ImportTable { std::vector<std::string> libraries; std::vector<Import> entries; };

struct Findings {                    // what the probe learned about symbols of libraries, by leaf name
    std::map<std::string, std::unordered_set<std::string>> missing, overlay;
    std::set<std::string> unavailable;
};

struct RewriteSettings {
    std::string compatPath;                                  // install name to load
    std::unordered_set<std::string> compatExports, forced, splitOverlaySymbols;
    std::vector<std::string> reexportedLibraries;            // by the compat library
    std::vector<std::string> companions;                     // files it re-exports from its own folder: their exports are in compatExports
    std::unordered_set<std::string> catalog;                 // "leaf\tsymbol"
    // The compat library's descriptors of protocol requirements -> the names of the protocol each one lies in.
    std::map<std::string, std::vector<std::string>> requirementOwners;
};

// Whether this is iOS 17 or later. The compat library was made for iOS 16 and has its own copy of nearly everything iOS 17 added; there
// the system's own is used instead, and the compat library only for what the system lacks.
bool encore_system_is_newer(ExportSource &exports);

struct RewriteReport { int redirected = 0, weakened = 0, standIns = 0; bool addedLibrary = false; };

using Bytes = std::vector<uint8_t>;

std::string encore_library_leaf(const std::string &path);
bool encore_is_macho(const Bytes &data);
bool encore_is_executable(const Bytes &data);
bool encore_has_rpath(const Bytes &data, const std::string &rpath);
// How long the header is once the libraries in `paths` are loaded from there, and how long it can be.
uint64_t encore_header_size(const Bytes &data, const std::map<std::string, std::string> &paths);
uint64_t encore_header_room(const Bytes &data);
bool encore_is_encrypted(const Bytes &data);
ImportTable encore_parse_imports(const Bytes &data);         // throws std::runtime_error when there are no chained fixups
// Whether the image has the older lists of rebases and binds, and the same image with chained fixups (chained.cpp). The second throws
// std::runtime_error when that is not possible. `optionalCalls`: what is only looked up when it is called may be missing.
bool encore_has_classic_fixups(const Bytes &data);
void encore_classic_imports(const Bytes &data, const std::function<void(const std::string &name, int ordinal, bool weak)> &body);
Bytes encore_chain_fixups(const Bytes &original, bool optionalCalls = false);
// Throws std::runtime_error when the image cannot be rewritten; it is then used as it is.
// These three take the image over: give it with std::move, a large app has programs of 200 MB.
Bytes encore_rewrite_macho(Bytes original, const RewriteSettings &settings, const Findings &found, ExportSource &exports,
                           bool widget, RewriteReport &report);
// Whether the image has a strong import iOS 16 lacks, so it genuinely has to be rewritten. Reads only the import tables, which
// are never in the encrypted range, so it answers for an image that is still encrypted. One without imports answers false.
bool encore_needs_rewrite(const Bytes &original, const RewriteSettings &settings, const Findings &found, ExportSource &exports);
// Point the image's loads of the libraries in `paths` (install name -> path to load instead) there. The order of the libraries, and
// so every import, stays the same. Adds what it moved to `moved`. Throws std::runtime_error when the header has no room.
Bytes encore_move_libraries(Bytes original, const std::map<std::string, std::string> &paths, std::set<std::string> &moved);
// Where this system has a library it does not have at the path apps name, or that path itself.
std::string encore_present_path(const std::string &path, ExportSource &exports);
// The image with those paths in its load commands. `changed`: it names such a library.
Bytes encore_present_libraries(Bytes original, ExportSource &exports, bool &changed);
// Whether the image cannot start without one of these libraries.
bool encore_requires(const Bytes &original, const std::map<std::string, std::string> &paths);
// Exported names and re-exported libraries of a Mach-O file (the compat library).
void encore_read_library(const Bytes &data, std::unordered_set<std::string> &exports, std::vector<std::string> &reexports);
// Adds the library's descriptors of protocol requirements to RewriteSettings::requirementOwners.
void encore_read_requirements(const Bytes &data, std::map<std::string, std::vector<std::string>> &owners);
