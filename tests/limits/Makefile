all: release

release:
	@haxe compile.hxml --times

debug:
	@haxe compile.hxml --times -debug -D FIBERUS_DEBUG

test: release
	@./limits_test.sh

clean:
	@rm -rf bin

.PHONY: all release debug test clean
