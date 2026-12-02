# Linux links the Swift runtime and Foundation into the binaries. Loading them as shared libraries costs about 4 ms
# at every start, most of `headroom statusline`'s 5 ms budget, and the hooks start a process on every tool call.
ifeq ($(shell uname -s),Linux)
SWIFT_BUILD_FLAGS := --static-swift-stdlib
endif

build:
	swift build -c release $(SWIFT_BUILD_FLAGS)

test:
	swift test

install: build
	.build/release/headroom install

bench:
	swift build -c release $(SWIFT_BUILD_FLAGS) && HEADROOM_BENCH=1 swift test --filter 'readerSpeed|samplingPassBudget|statuslineSpeed|releaseBinaryHookIsFast|pretoolIsFast|deadlineStopsStatsCalls'

.PHONY: build test bench install
