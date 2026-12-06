(module
  (memory (export "memory") 1)
  (data (i32.const 0) "0123456789")
  (global $calls (mut i32) (i32.const 0))
  (func (export "alloc") (param i32) (result i32) (i32.const 1024))
  (func (export "invoke") (param i32 i32) (result i64)
    global.get $calls i32.const 1 i32.add i32.const 10 i32.rem_u global.set $calls
    global.get $calls i64.extend_i32_u i64.const 32 i64.shl i64.const 1 i64.or))
