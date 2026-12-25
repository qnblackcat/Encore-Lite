#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

// Provide stub symbols for host unit testing before including MissingFunctions.c directly.
const char encoreMissingThunks[8] __asm__("_encoreMissingThunks") = {0};
const char encoreEmptyTupleMetadata[16] __asm__("_$sytN") = {0};
const char encoreEmptyArrayStorage[32] __asm__("__swiftEmptyArrayStorage") = {0};
const char encoreEmptySetSingleton[32] __asm__("__swiftEmptySetSingleton") = {0};
const char encoreEmptyDictionarySingleton[32] __asm__("__swiftEmptyDictionarySingleton") = {0};

#include "../../shims/mobile/MissingFunctions.c"

typedef struct {
    const char *symbol;
    uintptr_t expected;
    const char *label;
} Case;

static const char *kindName(uintptr_t val) {
    if (val == 0) return "None";
    if (val == (uintptr_t)(encoreEmptyTupleMetadata + sizeof(void *))) return "Metadata";
    if (val == (uintptr_t)encoreEmptySetSingleton) return "Set";
    if (val == (uintptr_t)encoreEmptyArrayStorage) return "Array";
    if (val == (uintptr_t)encoreEmptyDictionarySingleton) return "Dict";
    return "Unknown";
}

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "--stdin")) {
        char buf[4096];
        while (fgets(buf, sizeof buf, stdin)) {
            buf[strcspn(buf, "\r\n")] = 0;
            uintptr_t r = fallbackResult(buf);
            printf("%s\t%s\n", buf, kindName(r));
        }
        return 0;
    }

    const uintptr_t kZero = 0;
    const uintptr_t kMeta = (uintptr_t)(encoreEmptyTupleMetadata + sizeof(void *));
    const uintptr_t kSet = (uintptr_t)encoreEmptySetSingleton;
    const uintptr_t kArr = (uintptr_t)encoreEmptyArrayStorage;
    const uintptr_t kDict = (uintptr_t)encoreEmptyDictionarySingleton;

    const Case cases[] = {
        // Real crash and Claude stand-in positive cases
        {"_$sSo22LADomainStateCompanionC19LocalAuthenticationE09availableC5TypesShySo15LACompanionTypeVGvg", kSet, "availableCompanionTypes Set getter"},
        {"_$sSo6UIViewC5UIKitE15reservedRegions4kind7optionsSayAbCE14ReservedRegionVGAH4KindV_AH12QueryOptionsVtF", kArr, "UIView.reservedRegions Array method"},

        // Property getters (vg, vgZ, vgTj, vgZTj)
        {"_$s1M6SampleC7propSetShySiGvg", kSet, "Set<Int> getter"},
        {"_$s1M6SampleC7propArrSaySSGvg", kArr, "[String] getter"},
        {"_$s1M6SampleC8propDictSDySSSiGvg", kDict, "[String: Int] getter"},
        {"_$s1M6SampleC9staticSetShySo8NSObjectCGvgZ", kSet, "static Set<NSObject> getter"},
        {"_$s1M6SampleC8classArrSaySo8NSObjectCGvgZ", kArr, "class [NSObject] getter"},
        {"_$s6TipKit0A0P7optionsSayAA0A6Option_pGvgTj", kArr, "protocol existential Array getter thunk"},
        {"_$s10AppIntents0aB7PackageP16includedPackagesSayAaB_pXpGvgZTj", kArr, "static existential metatype Array getter thunk"},
        {"_$s10Foundation13TermOfAddressV8pronounsSayAA10MorphologyVAAE7PronounVGvg", kArr, "extension nested type Array getter"},

        // Nested collections must select the OUTERMOST container
        {"_$s1M6SampleC12propArrOfSetSayShySiGGvg", kArr, "[Set<Int>] -> Array"},
        {"_$s1M6SampleC12propSetOfArrShySaySiGGvg", kSet, "Set<[Int]> -> Set"},
        {"_$s1M6SampleC13propDictOfArrSDySSSaySiGGvg", kDict, "[String: [Int]] -> Dict"},
        {"_$s10Foundation6LocaleV10components14fromIdentifierSDyS2SGSS_tFZ", kDict, "repeated stdlib type [String: String]"},

        // Functions, static methods, throws, subscripts
        {"_$s1M6SampleC13fnNoArgRetSetShySiGyF", kSet, "no-arg func -> Set<Int>"},
        {"_$s1M6SampleC14fnOneArgRetArrySaySiGSiF", kArr, "1-arg func -> [Int]"},
        {"_$s1M6SampleC20fnOneLabelArgRetDict3keySDySSypGSS_tF", kDict, "labeled 1-arg func -> [String: Any]"},
        {"_$s1M6SampleC14fnThrowsRetArrySaySSGSiKF", kArr, "throws func -> [String]"},
        {"_$s1M6SampleC14staticFnRetSetyShySiGSiFZ", kSet, "static func -> Set<Int>"},
        {"_$s1M6SampleCySaySSGSicig", kArr, "subscript(Int) -> [String]"},
        {"_$s1M6SampleCyShySiGSS_Sitcig", kSet, "subscript(String, Int) -> Set<Int>"},

        // Existing metadata accessor behavior must be preserved
        {"_$s7SwiftUI5GlassVMa", kMeta, "metadata accessor Glass"},
        {"_$sSo6UIViewC5UIKitE14ReservedRegionVMa", kMeta, "metadata accessor ReservedRegion"},

        // Negative cases: Optional collections
        {"_$s1M6SampleC10propOptSetShySiGSgvg", kZero, "Optional<Set<Int>> getter"},
        {"_$s1M6SampleC10propOptArrSaySiGSgvg", kZero, "Optional<[Int]> getter"},
        {"_$s1M6SampleC11propOptDictSDySSSiGSgvg", kZero, "Optional<[String: Int]> getter"},
        {"_$s1M6SampleC11fnRetOptSetShySiGSgyF", kZero, "func -> Set<Int>?"},
        {"_$s1M6SampleC015fnTakeArrRetOptD0ySaySiGSgAEF", kZero, "func([Int]) -> [Int]?"},
        {"_$s10Foundation13URLComponentsV10queryItemsSayAA12URLQueryItemVGSgvg", kZero, "URLComponents.queryItems Optional Array"},
        {"_$s7SwiftUI20TabViewCustomizationV9sectionIDSaySSGSgSS_tcig", kZero, "subscript -> [String]?"},

        // Negative cases: Collection only in parameters
        {"_$s1M6SampleC16fnTakeSetRetBoolySbShySiGF", kZero, "func(Set<Int>) -> Bool"},
        {"_$s1M6SampleC16fnTakeSetRetVoidyyShySiGF", kZero, "func(Set<Int>) -> Void"},
        {"_$s10Foundation11FormatStyleP7SwiftUIAD06SystembC0O10DateOffsetVRszrlE6offset2to13allowedFields13maxFieldCount4signAhA0G0V_ShyAO010ComponentsbC0V0N0VGSiAA06NumberbC13ConfigurationO19SignDisplayStrategyVtFZ", kZero, "multi-arg tuple with Set as 2nd param"},
        {"_$s10Foundation3URLV12bookmarkData7options30includingResourceValuesForKeys10relativeToAA0D0VSo28NSURLBookmarkCreationOptionsV_ShySo16NSURLResourceKeyaGSgACSgtKF", kZero, "multi-arg throws with Optional Set param"},

        // Negative cases: Wrapped inside custom generic, tuple, or closure
        {"_$s1M6SampleC10propBoxSetAA0C0VyShySiGGvg", kZero, "Box<Set<Int>> getter"},
        {"_$s1M6SampleC15fnTakeSetRetBoxyAA0F0VyShySiGGAGF", kZero, "func(Set<Int>) -> Box<Set<Int>>"},
        {"_$s1M6SampleC12propTupleSetShySiG_Sitvg", kZero, "(Set<Int>, Int) getter"},
        {"_$s1M6SampleC10fnRetTupleShySiG_SityF", kZero, "func -> (Set<Int>, Int)"},
        {"_$s1M6SampleC17propClosureRetSetShySiGycvg", kZero, "() -> Set<Int> closure getter"},
        {"_$s1M6SampleC18propClosureTakeSetyyShySiGcvg", kZero, "(Set<Int>) -> () closure getter"},
        {"_$s1M6SampleC12fnRetClosureShySiGycyF", kZero, "func -> () -> Set<Int>"},

        // Negative cases: Substitution ending in 'G', tricky identifiers, non-getters/non-functions
        {"_$sSo6UIViewC5UIKitE14ReservedRegionV12QueryOptionsV15includeInactiveAGvgZ", kZero, "substitution AG before vgZ"},
        {"_$s1M6SampleC4FooSaySiGvg", kZero, "typealias FooS<Int> (not Swift.Array)"},
        {"_$s1M6SampleC11ShySiGTitleSSvg", kZero, "identifier containing ShySiG returning String"},
        {"_$s1M6SampleC7propSetShySiGvs", kZero, "Set setter (vs)"},
        {"_$s1M6SampleC7propSetShySiGvM", kZero, "Set modify coroutine (vM)"},
        {"_$s1M6SampleC7propSetShySiGvgTq", kZero, "method descriptor (Tq)"},
        {"_$s1M6SampleC7propSetShySiGvp", kZero, "property descriptor (vp)"},
        {"_$s1M6SampleC7propSetShySiGyYaF", kZero, "async func returning Set (YaF)"},
        {"_$s1M6SampleC7propSetShySiGSiYKFTj", kZero, "typed throws func returning Set (YK)"},
        {"_$s1M6SampleCyShySiGcfC", kZero, "constructor (cfC)"},
        {"_$s1M6SampleC7propSetShySiGFWC", kZero, "enum case (FWC)"},
        {"_$s1M6SampleC7propSetShySiGFTW", kZero, "protocol witness (FTW)"},
        {"_swift_coroFrameAlloc", kZero, "C symbol"},
        {"_OBJC_CLASS_$_NSObject", kZero, "ObjC symbol"},
        {"", kZero, "empty string"},
        {"_$s", kZero, "prefix only"},
        {"_$sShyGvg", kZero, "malformed empty generic args"},
        {"_$sSDySiGvg", kZero, "malformed 1-arg Dictionary"},
        {"_$s999999999999999999999abcShySiGvg", kZero, "overflow length identifier"},
    };

    int failed = 0;
    size_t count = sizeof cases / sizeof *cases;
    for (size_t i = 0; i < count; i++) {
        uintptr_t got = fallbackResult(cases[i].symbol);
        if (got != cases[i].expected) {
            fprintf(stderr, "FAIL [%zu] %s:\n  symbol:   %s\n  expected: %s\n  got:      %s\n",
                    i, cases[i].label, cases[i].symbol, kindName(cases[i].expected), kindName(got));
            failed++;
        }
    }

    // End-to-end check through encoreMissingCalled() including repeated-call path (gSeen) and bounds check.
    gNames[0] = "_$sSo22LADomainStateCompanionC19LocalAuthenticationE09availableC5TypesShySo15LACompanionTypeVGvg";
    gNames[1] = "_$s7SwiftUI5GlassVMa";
    gNames[2] = "_$s1M6SampleC10propOptSetShySiGSgvg";
    gImages[0] = gImages[1] = gImages[2] = "UnitTest";
    assert(encoreMissingCalled(0) == kSet);
    assert(encoreMissingCalled(0) == kSet);
    assert(encoreMissingCalled(1) == kMeta);
    assert(encoreMissingCalled(2) == kZero);
    assert(encoreMissingCalled(kThunkCount) == kZero);

    if (failed) {
        fprintf(stderr, "%d/%zu cases failed\n", failed, count);
        return 1;
    }
    printf("PASS: %zu/%zu cases + encoreMissingCalled end-to-end checks passed\n", count, count);
    return 0;
}
