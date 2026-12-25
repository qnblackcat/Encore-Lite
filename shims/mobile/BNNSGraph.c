// Accelerate's BNNSGraph (iOS 18), which runs compiled machine-learning models. It cannot be had on iOS 16, so nothing compiles here:
// the functions fail the way Apple documents, and an app goes on without the model. Shazam called address 0 when a song was
// to be recognized. It has a signature of its own to send without the model.
#include <stddef.h>
#include <stdint.h>

typedef struct { void *data; size_t size; } Handle;
#define EXPORT __attribute__((visibility("default")))
#define NOTHING(name) EXPORT Handle name(void) { return (Handle){0}; }
#define FAILS(name) EXPORT int name(void) { return -1; }
#define UNKNOWN(name) EXPORT size_t name(void) { return SIZE_MAX; }
#define ZERO(name) EXPORT size_t name(void) { return 0; }

// The SDK gives some of these a second version under the same name.
NOTHING(BNNSGraphCompileOptionsMakeDefault) NOTHING(BNNSGraphCompileFromFile) NOTHING(BNNSGraphCompileFromFile_v2)
NOTHING(BNNSGraphContextMake) NOTHING(BNNSGraphContextMakeStreaming) NOTHING(BNNSGraphContextMakeStreaming_v2)

FAILS(BNNSGraphGetInputNames) FAILS(BNNSGraphGetOutputNames) FAILS(BNNSGraphGetArgumentNames) FAILS(BNNSGraphGetFunctionNames)
FAILS(BNNSGraphGetArgumentIntents) FAILS(BNNSGraphGetArgumentInterleaveFactors) FAILS(BNNSGraphTensorFillStrides)
FAILS(BNNSGraphContextSetDynamicShapes) FAILS(BNNSGraphContextSetDynamicShapes_v2) FAILS(BNNSGraphContextSetBatchSize)
FAILS(BNNSGraphContextSetBatchSize_v2) FAILS(BNNSGraphContextSetArgumentType) FAILS(BNNSGraphContextSetStreamingAdvanceCount)
FAILS(BNNSGraphContextExecute) FAILS(BNNSGraphContextExecute_v2) FAILS(BNNSGraphContextGetTensor) FAILS(BNNSGraphContextGetTensor_v2)
FAILS(BNNSGraphContextSetWorkspaceAllocationCallback) FAILS(BNNSGraphContextSetOutputAllocationCallback)
FAILS(BNNSGraphContextSetMessageLogCallback) FAILS(BNNSGraphContextSetMessageLogMask) FAILS(BNNSGraphCompileOptionsGetOutputFD)

UNKNOWN(BNNSGraphGetArgumentPosition) UNKNOWN(BNNSGraphContextGetWorkspaceSize) UNKNOWN(BNNSGraphContextGetWorkspaceSize_v2)

ZERO(BNNSGraphGetInputCount) ZERO(BNNSGraphGetOutputCount) ZERO(BNNSGraphGetArgumentCount) ZERO(BNNSGraphGetFunctionCount)
ZERO(BNNSGraphCompileOptionsGetTargetSingleThread) ZERO(BNNSGraphCompileOptionsGetGenerateDebugInfo)
ZERO(BNNSGraphCompileOptionsGetOptimizationPreference) ZERO(BNNSGraphCompileOptionsGetOutputPath)
ZERO(BNNSGraphCompileOptionsDestroy) ZERO(BNNSGraphCompileOptionsSetTargetSingleThread) ZERO(BNNSGraphCompileOptionsSetGenerateDebugInfo)
ZERO(BNNSGraphCompileOptionsSetOptimizationPreference) ZERO(BNNSGraphCompileOptionsSetMessageLogCallback)
ZERO(BNNSGraphCompileOptionsSetMessageLogMask) ZERO(BNNSGraphCompileOptionsSetOutputPath) ZERO(BNNSGraphCompileOptionsSetOutputFD)
ZERO(BNNSGraphContextDestroy) ZERO(BNNSGraphContextDestroy_v2) ZERO(BNNSGraphContextEnableNanAndInfChecks)

// AppleMediaServicesKitSupport, a private framework of iOS 18 that AppleMediaServicesKit in some of Apple's apps calls. -1 leads it to its error path,
// where 0 would mean success with nothing behind it (issue 15).
#define REFUSES(name) EXPORT int name(void) { return -1; }
REFUSES(_18DC780584EB482DBB696D701E18AE90) REFUSES(_18E4AC15347E450B8D7DCCC229DFFEF9) REFUSES(_237323730AC848879BC4820CC36F19E0)
REFUSES(_3A2EAE12463744809A5C888A3E69E257) REFUSES(_3A67DF6D4CAD4BF1A229BCC21BCFD746) REFUSES(_3B62BAF26E0C4346885CCC43B04D8E9E)
REFUSES(_40F7B8D58A944AA4A3FA81EB27BAF4EE) REFUSES(_50E0E3D19CB34739A6BAAD2D737C52D9) REFUSES(_8AECCFC504A048FFAF227EC45186426F)
REFUSES(_B1D483405EBC425BA8B9E5EC33B618A8)
