default: test

build:
    zig build -Doptimize=ReleaseSafe

test:
    zig build test --summary all

benchmark direct shim iterations="200":
    zig build -Doptimize=ReleaseFast bench -- {{ direct }} {{ shim }} {{ iterations }} --version
