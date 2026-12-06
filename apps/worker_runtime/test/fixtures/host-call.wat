(module (import "livefire" "call" (func $call (param i32 i32 i32 i32 i32 i32) (result i32)))
  (memory (export "memory") 1) (data (i32.const 0) "sample{}")
  (func (export "alloc") (param i32) (result i32) i32.const 8192)
  (func (export "invoke") (param i32 i32) (result i64)
    i64.const 4398046511104 i32.const 0 i32.const 6 i32.const 6 i32.const 2
    i32.const 1024 i32.const 2048 call $call i64.extend_i32_u i64.or))
