(module (import "livefire" "call" (func $call (param i32 i32 i32 i32 i32 i32) (result i32)))
      (memory (export "memory") 1) (data (i32.const 0) "\73\74\61\74\65\2e\77\72\69\74\65\7b\22\6b\65\79\22\3a\22\73\63\6f\72\65\22\2c\22\76\65\72\73\69\6f\6e\22\3a\30\2c\22\76\61\6c\75\65\22\3a\37\7d")
      (func (export "alloc") (param i32) (result i32) i32.const 8192)
      (func (export "invoke") (param i32 i32) (result i64)
        i64.const 4398046511104 i32.const 0 i32.const 11 i32.const 11 i32.const 37
        i32.const 1024 i32.const 2048 call $call i64.extend_i32_u i64.or))
