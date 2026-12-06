(module (import "livefire" "call" (func $call (param i32 i32 i32 i32 i32 i32) (result i32)))
      (memory (export "memory") 1) (data (i32.const 0) "\73\74\61\74\65\2e\72\65\61\64\7b\22\6b\65\79\22\3a\22\73\63\6f\72\65\22\7d")
      (func (export "alloc") (param i32) (result i32) i32.const 8192)
      (func (export "invoke") (param i32 i32) (result i64)
        i64.const 4398046511104 i32.const 0 i32.const 10 i32.const 10 i32.const 15
        i32.const 1024 i32.const 2048 call $call i64.extend_i32_u i64.or))
